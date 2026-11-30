# Scoped OpenBao tokens for Guilhem, component agents and the minter

Tracking: Caissa#86 (follow-up to #77). Flag: `openbaoTokens.enabled` (**off by default**).

## Why
Guilhem, the component agents, the dispatched Jobs and the Farga minter all read OpenBao with the
**root token** copied into the `openbao` Secret. Any of them can read or forge records under
`_gardian/tokens`. This replaces it with one scoped, orphan, periodic, read-only token per group.
**Until the root `openbao` Secret is removed from `agents` (last step), real exposure is unchanged.**

| Group | Secret (namespace) | May read (exact paths, `read` only) |
|---|---|---|
| `guilhem` | `openbao-token-guilhem` (agents) | gitlab, synapse-admin-token, github-app-*, matrix/guilhem-password |
| `agents` | `openbao-token-agents` (agents) | gitlab, github-app-*, matrix/<component>-password (8 components); used by the component agent Deployments |
| `jobs` | `openbao-token-jobs` (agents) | gitlab, github-app-* only (no Matrix passwords); used by dispatched Jobs and the issue-sync/ingest CronJobs |
| `minter` | `openbao-token-minter` (occitan-system) | gardian-root-token, gardian-api-key |

No wildcards, no `_gardian`, no `sys`, no list/delete. Tokens are created with `-no-default-policy`; `auth/token/renew-self`
is granted explicitly. By default the 8 component agents share one `agents` token; per-component tokens (below) replace it.

## What this does NOT do
- CI does not run it against a real OpenBao (the unit tests use stubs), and the first run on the real cluster (Caissa#86) stopped at its first write because
  `bao token capabilities -accessor` does not exist in OpenBao 2.3.1 (Caissa#183; the script now calls `sys/capabilities-accessor`). **Run
  `scripts/test-realbao.sh` before any real run of these scripts**: it starts a throwaway dev OpenBao (`openbao/openbao:2.3.1`, local image,
  `--rm`, 256m, 1 cpu, no network, random root token, nice/ionice) and runs the real scripts end to end through a `kubectl` shim: every group, the
  11 runbook probes with the created tokens, the rotation (the previous token found, verified as ours and revoked), `seed-secret.sh` and
  `setup-gardian-token-store.sh`. One harness at a time, never during a rollout. Not covered by it: the Kubernetes parts of `init-openbao.sh`
  (unseal-key file, Secrets), `refresh-ghcr-creds.sh` (namespaces, `ghcr-creds`) and `setup-openbao-kubernetes-auth.sh` (needs a cluster; it has
  already run for real). The script's built-in checks stay the last line of defence on the cluster.
- Gardian's own token is separate (see gardian-token-store.md).
- Removing the root-token `openbao` Secret from `agents` is a separate, later step (below).

## Rollout
1. Run `scripts/setup-openbao-consumer-tokens.sh --dry-run`, then without `--dry-run`. The script reads the root token
   from Secret `openbao` in `occitan-system` (nothing to export) and passes it to the pod on stdin, never argv.
   Use `--only guilhem|agents|jobs|minter` to do one group. It checks, as root, that each token reads exactly its paths and
   has nothing on the token store, `sys/`, other secrets or the **other groups' paths**; an empty answer counts as a failure.
   A token that fails is revoked and no Secret is written. The accessor is stored in the Secret (key `accessor`), so a re-run
   revokes the previous token. "inconclusive" means a path is not seeded yet (seed it, then re-run).
2. Set `openbaoTokens.enabled: true` for the `occitan` app (minter), `openbaoTokenSecret: openbao-token-guilhem` (guilhem chart),
   `openbaoTokenSecret: openbao-token-agents` and `openbaoJobsTokenSecret: openbao-token-jobs` (component-agents chart), and
   `openbaoTokenSecret: openbao-token-jobs` (dispatcher, so dispatched Jobs use it).
3. Restart the consumers (env from a Secret is read at pod start).
4. Renewal: `openbaoTokens.renew.enabled` (default true) runs a weekly CronJob per group listed in
   `openbaoTokens.renew.groups` (only enable groups whose Secret exists); tokens have a 768h period. The Secret reference is
   `optional`, so a missing Secret fails fast instead of wedging the CronJob.
5. Negative test: with a consumer token, reading `_gardian/tokens/...` must return 403.
6. Only after steps 1-5 are verified: stop copying the root token into `agents` with
   `scripts/init-openbao.sh --no-agents` for new installs, and delete the existing `openbao` Secret in `agents`.

## Rollback
Set `openbaoTokens.enabled: false` and the `openbaoTokenSecret` values back to `openbao` (the defaults); restart.
Revoke tokens with `bao token revoke -accessor <accessor>`; delete the `openbao-token-*` Secrets.

## Per-component agent tokens (Caissa#117)
The `agents` group gives every component agent Deployment the same token, which can read all eight Matrix passwords. To give each
agent only its own (do the main rollout above first, up to step 5):
1. `scripts/setup-openbao-consumer-tokens.sh --per-component` (or `--only agent-<component>`): one token per component, policy
   `consumer-agent-<component>-read` (gitlab, github-app-* and ONLY `matrix/<component>-password`), Secret `openbao-token-agent-<component>`
   in `agents`. The sibling checks deny every other component's password. `--per-component` creates **only** the `agent-*` tokens: it does not re-mint the shared `agents` token (so it can be retired) and does
   not touch `guilhem`, `jobs` or `minter` (re-minting them would revoke a token a running Guilhem or dispatcher still holds).
2. In the component-agents chart set `openbaoTokenPerComponent: true` **and** `openbaoJobsTokenSecret: openbao-token-jobs` (the render fails
   with the default `openbao`: the issue-sync/ingest CronJobs would otherwise keep the ROOT token). The Deployments' `fetch-tokens` then read their
   own Secret; a denied or missing own-path read now logs a clear error instead of silently yielding an empty Matrix password.
3. In the occitan chart list the components in `openbaoTokens.renew.components` (needs `openbaoTokens.enabled: true`, which also switches the
   Farga minter to `openbao-token-minter`; the render fails if components are listed with it off, because nothing would renew the tokens and
   they would lapse after 768h).
4. Restart the agents and verify each one (the main runbook's step 5: its own password readable, a sibling's 403).
5. Retire the shared token: set `openbaoTokens.renew.groups.agents: false`, revoke its accessor (`bao token revoke -accessor $(kubectl get secret
   openbao-token-agents -n agents -o jsonpath='{.data.accessor}' | base64 -d)`, from the OpenBao pod as root), delete the Secret
   `openbao-token-agents` and the policy `consumer-agents-read`.
6. Only then proceed to the main runbook's step 6 (stop copying the root token into `agents`).

### Rolling back per-component tokens
Set `openbaoTokenPerComponent: false` (and keep or revert `openbaoJobsTokenSecret`), clear `openbaoTokens.renew.components`, restart the agents,
then delete the `openbao-token-agent-*` Secrets, revoke their accessors and delete the `consumer-agent-*-read` policies. Re-create the shared
`agents` token first (`setup-openbao-consumer-tokens.sh --only agents`) if you retired it.

### Note on who can reach these Secrets
The `guilhem` ServiceAccount can patch Deployments in `agents` (pre-existing), so a compromised Guilhem can reach any token Secret in that
namespace by patching a Deployment to mount it. Per-component tokens limit what a single compromised *agent* can read; they do not
protect against that path.
