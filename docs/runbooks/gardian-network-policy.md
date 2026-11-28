# Gardian NetworkPolicy (ingress allow-list)

Tracking: Caissa#76 (task 1 only: the NetworkPolicy). TLS/ingress and the `https://` issuer/OpenBao addresses
(tasks 2 and 3) are **not** part of this change.

`gardian.networkPolicy.enabled` (**off by default**) renders a `NetworkPolicy` named `gardian-ingress` in
`occitan-system` that restricts ingress to Gardian's port (7400) to an explicit allow-list. Gardian returns
RootToken/AgentToken values and resolved secrets in response bodies, so who can open a connection to it matters.

## Read this before enabling

1. **It only works on a CNI that enforces NetworkPolicy** (Calico, Cilium, ...). On one that does not, the object
   is accepted and **silently ignored**: you would believe Gardian is protected when it is not. Whether kind's
   default CNI enforces it depends on its version; do not assume either way. **Run the verification script**
   (below): its first step is a canary that proves enforcement, and it refuses to give a verdict without it.
2. **The caller inventory is incomplete.** The allow-list defaults to the two callers I could find evidence for:
   - the SRE watchdog (a container in the **Guilhem pod**, `GET /health`, `watch.rs`), and
   - the Farga write-token **minter** (`caissa mint-token`, when `fargaWriteToken.enabled`).
   I found **no** other in-repo or sibling-repo reference to `gardian:7400` (Charradissa, the dispatcher, nervi, Farga,
   Corrier, Amassada, Fondament, Cor). If something else calls Gardian at runtime (for example an OIDC client of
   `/authorize`, or a component that builds the URL some other way), **enabling the policy will cut it off**. Add it to
   `gardian.networkPolicy.allowFrom` first. An empty list denies all ingress.
3. **It cannot separate endpoints.** NetworkPolicy is L3/L4: it cannot let the watchdog reach `/health` but not
   `/authorize`. An allowed peer can reach every Gardian endpoint, so the Guilhem pod (including its `claude` process)
   can. What the policy does guarantee: **agent pods are not on the list** (component agents, dispatched Jobs), so they
   cannot reach Gardian at all, and `/authorize` is unreachable from them. If you need the watchdog without that
   exposure, the clean fix is to probe a path that does not need the Gardian port, which is out of scope here.
4. **What it does not cover:** egress from Gardian (OpenBao, Authentik, DNS are unchanged), kubelet health probes
   (node-local traffic is allowed), and anything else: TLS, mesh, and Authentik/OpenBao over `https://`.

## What gets rendered

One `ingress` rule on TCP `gardian.port`, with one `from` entry per `allowFrom` item, each pairing a
`namespaceSelector` (`kubernetes.io/metadata.name: <ns>`) **and** a `podSelector` (the entry's `podLabels`) in the same
item, which Kubernetes treats as AND. An entry without both `namespace` and `podLabels` makes the chart refuse to render
(a whole-namespace allow would let agent pods in, since `agents` holds Guilhem, the dispatcher, the component agents
and dispatched Jobs). The Farga minter's pods now carry `app.kubernetes.io/name: farga-token-minter` so they can be selected.

`scripts/helm-check.sh` (CI) asserts: no NetworkPolicy by default; every allowed peer is pod-scoped; a whole-namespace
entry is refused; an empty list renders `ingress: []` (deny all) and never a bare `from:` (which would allow everyone).

## Verify on a live cluster

```bash
scripts/verify-gardian-networkpolicy.sh --dry-run      # prints the plan, touches nothing
scripts/verify-gardian-networkpolicy.sh                # run after the policy is applied
```

1. **Canary:** in a throwaway namespace, a server and a client under a deny-all policy; the client must be **blocked**.
   If it is not, the script stops with exit 2: this CNI does not enforce NetworkPolicy and nothing below it can be trusted.
2. **Gardian**, using short-lived busybox pods that call `GET /health` (they carry a failing readiness probe so they never
   become Service endpoints; the stand-in for Guilhem shares the real Guilhem Service's label):

   | From | Expected |
   |---|---|
   | `agents`, labelled like the Guilhem pod | ALLOWED |
   | `occitan-system`, labelled like the minter | ALLOWED |
   | `agents`, any other pod (stand-in for agent pods) | BLOCKED |
   | another namespace, labelled like the Guilhem pod | BLOCKED (the namespace must match too) |

Exit 0 = all met, 1 = a Gardian expectation failed, 2 = the CNI does not enforce / setup problem. Everything it creates is
removed on exit. The script needs a pullable `busybox:1.36` (override with `--image`).

To exercise a CNI that enforces on kind, create the cluster with the default CNI disabled
(`networking.disableDefaultCNI: true` in the kind config) and install Calico, then re-run the script.

## Roll-out

1. Confirm the CNI enforces: run `scripts/verify-gardian-networkpolicy.sh` once the policy exists (step 3); the canary decides.
2. Review `gardian.networkPolicy.allowFrom` against what actually calls Gardian in your cluster; add missing callers.
3. Set `gardian.networkPolicy.enabled: true` and sync.
4. Run the verification script; then confirm the SRE watchdog still reports Gardian healthy and (if enabled) the next
   `farga-token-minter` run succeeds.

**Rollback:** set `gardian.networkPolicy.enabled: false` and sync, or `kubectl delete networkpolicy gardian-ingress -n occitan-system`.

## What was and was not tested

- Chart rendering, the safety invariants above, and the script's decision logic (stubbed `kubectl`, including: a CNI that
  does not enforce is refused, an allow-all policy is caught) run offline in CI.
- **Never run against a real cluster or CNI.** Whether the policy actually blocks traffic, and whether kind's CNI enforces it,
  is exactly what the verification script is for.
