# Proposal: OpenBao / Gardian hardening

**Status:** proposal, nothing here is implemented or approved. Docs only; the Helm charts are unchanged.
**Origin:** Gardian's gap check, which found these gaps in this repo's charts. Findings below were re-verified against the charts on `main`; items needing a live cluster are marked **[cluster]**.

## Current state (verified in the repo)

- `deploy/charts/occitan/templates/openbao.yaml` initialises OpenBao itself (single unseal key, root token written to the PVC). `scripts/init-openbao.sh` copies that **root token** into the `openbao` k8s Secret in `occitan-system` and `agents`.
- Gardian (`templates/gardian.yaml:70`), the Guilhem `fetch-tokens` initContainer (`charts/guilhem/templates/guilhem.yaml:237`), the component-agents chart (`agents.yaml:83,222,393`) and dispatched agent Jobs (`dispatch.rs:521`) all take `BAO_TOKEN` from that same Secret key `openbao/token`. So every consumer holds the root token.
- No Kubernetes auth method, no OpenBao policy and no `NetworkPolicy` exists anywhere under `deploy/` (`grep` finds none).
- `authentik.postgresql.password` defaults to the literal `authentik` in `values.yaml:124` and is rendered into the postgres init ConfigMap as `CREATE USER authentik WITH PASSWORD 'authentik'` (`templates/postgresql.yaml:112`). `postgresql.auth.password` is likewise a plain value that is rendered into the `POSTGRES_PASSWORD` env var and the Synapse config.
- `helm lint` and `helm template` pass for the chart, with and without `authentik.enabled=true`.

## Proposals

### 1. Kubernetes auth method + `secret/occitan/*` read policy
Enable `auth/kubernetes` in OpenBao and add a read-only policy:

```hcl
path "secret/data/occitan/*" { capabilities = ["read"] }
```

Bind it to the service accounts that need to read secrets (Gardian, Guilhem, component agents) with one role per consumer, so a consumer can later be narrowed to fewer paths.
- Needs: OpenBao configured with the cluster's API address and a reviewer service account (`system:auth-delegator`).
- Extend `scripts/init-openbao.sh` (or a new `scripts/configure-openbao-auth.sh`) so it is repeatable.
- **[cluster]** Verify the cluster's service-account token issuer and audience before choosing role bindings.

### 2. Scoped (non-root) `BAO_TOKEN` for Gardian
Gardian only needs to read (and possibly write) under `secret/occitan/*`. Replace the root token with either:
- (a) a periodic token issued with the policy from (1) and stored in the `openbao` Secret; simple, keeps today's env var wiring; or
- (b) Kubernetes auth login at startup (needs a small Gardian change in the Gardian repo).

Recommendation: (a) first, (b) later. Keep the root token only for `init-openbao.sh` and break-glass use, not mounted into any pod.
- **[cluster]** Confirm which paths Gardian actually reads and writes (audit log or a trial run) before fixing the policy.
- Note that the Guilhem initContainer and dispatched Jobs also hold the root token today; they should move to the same scoped token (or their own role) in the same change.

### 3. NetworkPolicy for Gardian
Default-deny ingress to Gardian, allowing only the namespaces and pods that call it, and egress only to OpenBao, DNS, and the Authentik issuer when enabled. Also consider restricting OpenBao's port 8200 to Gardian and the initContainers that need it.
- Needs a CNI that enforces NetworkPolicy. **[cluster]** Check what the kind cluster uses (kind's default `kindnet` historically does not enforce policies, so a policy would be silently ineffective there).
- **[cluster]** Enumerate real callers of Gardian before writing the allow-list, or the policy will break dispatch.

### 4. Remove plaintext `authentik.postgresql.password` from values.yaml
- Stop rendering the password into a ConfigMap: create the DB user from an init Job or initContainer that reads the existing `authentik` Secret (`postgresql-password`), instead of `squote` of a Helm value in `templates/postgresql.yaml`.
- Remove the default from `values.yaml` (leave it required when `authentik.enabled=true`, via `required`) and document seeding via `scripts/seed-secret.sh`.
- Apply the same treatment to `postgresql.auth.password`.
- **Not cluster-dependent for the chart change**; **[cluster]** needed only to rotate the passwords already in the running database, because changing the Helm value does not change an existing `PGDATA` volume.

## Suggested order
1. (1) auth method + policy, since (2) depends on it.
2. (2) scoped Gardian token; then move Guilhem and Jobs.
3. (4) password removal (independent; can go first if preferred).
4. (3) NetworkPolicy last, once real traffic is enumerated.

## Out of scope
Auto-unseal via KMS/HSM and a multi-key unseal ceremony (already noted as the production path in `openbao.yaml`), and any change to the live `occitan` kind cluster or its `argocd` namespace.
