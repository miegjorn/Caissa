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
is granted explicitly. The 8 component agents still share one `agents` token (per-component tokens are a follow-up).

## What this does NOT do
- It is not verified against a real OpenBao by CI. Tests use stubs; the script's built-in checks are the real test.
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
agent only its own:
1. `scripts/setup-openbao-consumer-tokens.sh --per-component` (or `--only agent-<component>`): one token per component, policy
   `consumer-agent-<component>-read` (gitlab, github-app-* and ONLY `matrix/<component>-password`), Secret `openbao-token-agent-<component>`
   in `agents`. The sibling checks deny every other component's password.
2. Set `openbaoTokenPerComponent: true` in the component-agents chart (the Deployments' `fetch-tokens` then read their own Secret; the
   issue-sync/ingest CronJobs keep `openbaoJobsTokenSecret: openbao-token-jobs`), and list the components in
   `openbaoTokens.renew.components` of the occitan chart so each token is renewed weekly.
3. Restart the agents, then retire the shared `agents` token and the root Secret (the `agents` group stays in the script for a
   transition; remove its Secret once nothing reads it).
