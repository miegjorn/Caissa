# Scoped OpenBao tokens for Guilhem, component agents and the minter

Tracking: Caissa#86 (follow-up to #77). Flag: `openbaoTokens.enabled` (**off by default**).

## Why
Guilhem, the component agents, the dispatched Jobs and the Farga minter all read OpenBao with the
**root token** copied into the `openbao` Secret. Any of them can read or forge records under
`_gardian/tokens`. This replaces it with one scoped, orphan, periodic, read-only token per group.

| Group | Secret (namespace) | May read (exact paths, `read` only) |
|---|---|---|
| `guilhem` | `openbao-token-guilhem` (agents) | gitlab, synapse-admin-token, github-app-*, matrix/guilhem-password |
| `agents` | `openbao-token-agents` (agents) | gitlab, github-app-*, matrix/<component>-password (8 components) |
| `minter` | `openbao-token-minter` (occitan-system) | gardian-root-token, gardian-api-key |

No wildcards, no `_gardian`, no `sys`, no list/delete.

## What this does NOT do
- It is not verified against a real OpenBao by CI. Tests use stubs; the script's built-in checks are the real test.
- Gardian's own token is separate (see gardian-token-store.md).
- Removing the root-token `openbao` Secret from `agents` is a separate, later step (below).

## Rollout
1. Run, from a trusted shell with a root/admin `BAO_TOKEN` available to `kubectl exec` (the script passes it on stdin, never argv):
   `scripts/setup-openbao-consumer-tokens.sh --dry-run`, then without `--dry-run`.
   Use `--only guilhem|agents|minter` to do one group. The script aborts if a token has capabilities outside its list,
   and reports "inconclusive" for paths that are not seeded yet (seed them, then re-run).
2. Set `openbaoTokens.enabled: true` for the `occitan` app (minter), and set `openbaoTokenSecret: openbao-token-guilhem`
   (guilhem chart) / `openbao-token-agents` (component-agents chart, and dispatcher so dispatched Jobs use it).
3. Restart the consumers (env from a Secret is read at pod start).
4. Renewal: `openbaoTokens.renew.enabled` (default true) runs a weekly CronJob per group (`bao token renew`);
   tokens have a 768h period.
5. Negative test: with a consumer token, reading `_gardian/tokens/...` must return 403.
6. Only after steps 1-5 are verified: stop copying the root token into `agents` with
   `scripts/init-openbao.sh --no-agents` for new installs, and delete the existing `openbao` Secret in `agents`.

## Rollback
Set `openbaoTokens.enabled: false` and the `openbaoTokenSecret` values back to `openbao` (the defaults); restart.
Revoke tokens with `bao token revoke -accessor <accessor>`; delete the `openbao-token-*` Secrets.
