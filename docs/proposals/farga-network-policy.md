# Proposal: NetworkPolicy for Farga (Caissa#152)

Status: proposal only. Nothing here is implemented, and it must not be enforced before a CNI that enforces `NetworkPolicy` is
in place (Caissa#76: the default kind CNI, kindnet, accepts the objects and enforces nothing). Companion to the Gardian policy
(`gardian.networkPolicy`, `docs/runbooks/gardian-network-policy.md`).

## Why
Farga is the project-memory substrate: documents, the graph and the signal log, REST plus MCP on port 7500, with write
authentication (`FARGA_AUTH_MODE`) moving from `off` to `enforce`. The write token narrows who may write, but any pod in the
cluster can still reach the port, read everything, and probe the auth endpoints. A policy that admits only the known callers
removes that without relying on the application layer.

## Who calls Farga (ingress inventory)
All calls are HTTP to `farga.occitan-system.svc.cluster.local:7500` (REST and `/mcp`). Pod labels are read from the charts in this
repo and, for nervi, confirmed by nervi from its chart and the live pods (Caissa#152 comments).

| Caller | Namespace | Pod selector | What it does |
|---|---|---|---|
| Guilhem (and its sre-watchdog / github-sync containers) | agents | `app.kubernetes.io/name=guilhem` | context reads, signals, graph, the dream/ack work |
| Component agents, one Deployment each | agents | `app.kubernetes.io/name=<component>-agent` (eight names) | context reads, signals, dispatch acks |
| Component CronJobs: ingest, scan, issue-sync | agents | `app.kubernetes.io/name=<component>-ingest`, `-scan`, `-issue-sync` | ingest writes context nodes; scan and issue-sync write signals |
| Dispatcher | agents | `app=dispatcher` | MCP calls; **the Jobs it spawns also call Farga** (see open questions) |
| Charradissa | occitan-system | `app.kubernetes.io/name=charradissa` | context and signals for its responder |
| Tick poller | occitan-system | `app.kubernetes.io/name=tick-poller` | periodic wake signals |
| Fondament | occitan-system | `app=fondament` | reads Farga (`FARGA_URL`) |
| nervi `sre-watcher` | occitan-system | `app.kubernetes.io/name=sre-watcher`, `app.kubernetes.io/instance=nervi` | `POST /signals`, one per published alert (write only) |
| nervi `nervi-stream-provision` hook Job | occitan-system | `job-name=nervi-stream-provision` | one `POST /signals` when it finishes; exists only during an install or upgrade |

Not callers (nervi checked the source): `nervi-mcp`, the `nervi-nats` pod, the `nervi-issue-sync` CronJob. The Farga write-token
minter talks to Gardian and the Kubernetes API, not to Farga. Probes from the kubelet are node-originated and are normally not
blocked by NetworkPolicy; verify that on the chosen CNI.

Farga's own egress (Gardian for the optimizer identity, the GitHub API for the optimizer, and DNS) is out of scope here; an
egress policy for Farga is a separate, later step.

## Proposed shape
Mirror the Gardian policy, so one mental model covers both:

```yaml
farga:
  networkPolicy:
    enabled: false          # default OFF: the default render stays byte-identical
    allowFrom:              # each entry: a name, a namespace, and pod labels (never a whole namespace)
      - name: guilhem
        namespace: agents
        podLabels: {app.kubernetes.io/name: guilhem}
      # ... one entry per row of the table above
```

- One `NetworkPolicy` in `occitan-system` selecting Farga's pods, `policyTypes: [Ingress]`, one `from` entry per caller with a
  `namespaceSelector` (by the `kubernetes.io/metadata.name` label) AND a `podSelector`, on TCP 7500 only. An empty list denies all
  ingress, as with Gardian.
- Never admit a whole namespace: `agents` also holds throwaway agent pods that have no business reading Farga.
- NetworkPolicy is L3/L4 and cannot allow `POST /signals` while denying `GET /graphs`; every admitted caller can reach every
  Farga endpoint. The write token still decides who may write. Keep the list minimal.
- `helm-check` guards: off by default and byte-identical; when on, one policy, port 7500 only, every entry has both selectors.
- Each caller's labels live in a chart, so the list can go stale when a chart renames a label. The policy needs a verification
  script like `scripts/verify-gardian-networkpolicy.sh` (a probe from an allowed pod succeeds, one from a denied pod times out),
  run by Occitan.

## Rollout (when the CNI enforces policy)
1. Confirm enforcement first with a throwaway pod that should be denied (the Gardian runbook has the pattern).
2. Enable with the full list on a quiet cluster, then watch Farga's `/auth/status` counters and the callers' logs for new
   connection errors. A missing caller shows up as timeouts, not 403s.
3. Roll back by setting `farga.networkPolicy.enabled: false` (the object is removed; nothing else changes).

## Open questions
1. **Jobs spawned by the dispatcher.** They write to Farga (`FARGA_AUTH_TOKEN` from the write-token Secret). Their pod labels are
   set by the dispatcher code, not by a chart in this repo. They need a stable label (for example `app.kubernetes.io/name=dispatched-agent`)
   to select them; today I could not name one. Needs the dispatcher owner.
2. nervi can add `app.kubernetes.io/name: nervi-stream-provision` to the hook Job's pod template (one-line PR) so the policy does not
   rely on the controller-added `job-name` label.
3. Do any consumers outside the cluster (port-forwards, an Ingress) need Farga? A port-forward goes through the kubelet and is not
   subject to this policy, but an Ingress controller pod would be.
4. Ordering with Caissa#76: both policies should be enabled in one calm window, and after the write-token enforcement is proven.
