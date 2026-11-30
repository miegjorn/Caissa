# Gardian OpenBao token store and scoped OpenBao token

Tracking: Caissa#77. Follow-up for the rest of the cluster: Caissa#86.

Two changes ship together behind one flag, `gardian.tokenStore.enabled` (**off by default**):

1. **Persistent, revocable Gardian tokens.** `GARDIAN_TOKEN_STORE=openbao` keeps RootTokens and AgentTokens
   in OpenBao KV v2 instead of process memory: they survive a Gardian restart and can be revoked with
   `DELETE /tokens/:id`. Gardian needs this for single-use ID tokens to be effective. Only the SHA-256 of
   each token is stored, never the value.
2. **Gardian stops using the OpenBao root token.** Today Gardian's `BAO_TOKEN` is the root token from the
   `openbao` Secret. With the flag on, it is a **scoped, orphan, periodic token** that can only (a) use the
   token-store path and (b) read the secrets Gardian resolves.

## What this does NOT do (read this)

- **Other consumers still hold the root token.** `scripts/init-openbao.sh` copies it into the `openbao`
  Secret in `occitan-system` **and `agents`**, and Guilhem's, the component agents' and the dispatched Jobs'
  `fetch-tokens` initContainers (and the Farga minter) use it. Any of them can still read or forge records
  under `_gardian/tokens`. So #77's task "agents and provisioners have no access to `secret/*/_gardian/tokens`"
  is **not** met by this change; it is tracked in **Caissa#86**.
- **No Kubernetes-auth login.** Gardian only supports a static `BAO_TOKEN` (`X-Vault-Token`). Kubernetes auth
  for Gardian needs a Gardian change. A periodic token plus a renewal job is the approach that works today.
- **Not verified against a real OpenBao.** The setup script's plumbing is tested with stubs
  (`scripts/test-setup-gardian-token-store.sh`), and the chart renders. Policy semantics, token creation flags
  and the renewal were never exercised. The first run is the real test; its built-in self-check will stop it if
  the token is not scoped as intended.

## What the policies grant

Rendered from `deploy/openbao/policies/*.hcl.tmpl` (the token-store policy mirrors Gardian's
`docs/openbao-token-store-policy.hcl`, as narrowed in Gardian#35; Caissa#100):

| Policy | Paths | Capabilities |
|---|---|---|
| `gardian-token-store` | `secret/data/_gardian/tokens/*` | create, read, **update** (no delete) |
| | `secret/metadata/_gardian/tokens/*` | read, list, delete (hard delete, startup health check) |
| `gardian-read` | `secret/data/occitan/*` | read |
| | `secret/metadata/occitan/*` | read, list |

Two details that look like omissions but are not:
- **`update` on the data path is required** even though records are created, not edited. The single-use ID-token check is a
  create-only (check-and-set) write; when two requests race on one key, the loser's write targets an existing key. Without
  `update`, OpenBao answers 403 instead of the CAS conflict, so a replay race becomes a store error (503) instead of a clean 401.
- **`delete` on the data path is deliberately not granted:** the store only hard-deletes through the metadata path. An earlier
  version of this policy granted it (too wide); the setup script's self-check now fails if the new token can delete on the data path.

Plus OpenBao's `default` policy (which allows the token to renew itself). **Not** granted: `sys/*`, any other
mount, any path outside `occitan/` and the token-store prefix. If you keep secrets Gardian resolves outside
`secret/occitan/`, add them to `gardian-read` or resolution will fail with a backend error.

## Roll-out order

Do these in order; the flag must be flipped **after** the Secret exists, or Gardian's pod cannot start
(`CreateContainerConfigError: secret "gardian-bao-token" not found`).

1. **Prerequisites.** OpenBao is unsealed, reachable, and has a KV v2 engine at `secret/` (`scripts/init-openbao.sh`
   enables it). Gardian's image supports `GARDIAN_TOKEN_STORE=openbao`.
2. **Review the plan** (touches nothing):
   ```bash
   scripts/setup-gardian-token-store.sh --dry-run
   ```
3. **Create the policies, the token and the Secret** (run with `kubectl` pointed at the cluster; the root token is
   read from the `openbao` Secret and only ever sent on stdin):
   ```bash
   scripts/setup-gardian-token-store.sh
   ```
   It self-checks the new token (write/read/hard-delete a probe under the token-store path succeeds;
   `bao policy list` is denied) and exits non-zero if the token is not scoped as intended. It prints the new
   token's **accessor**; keep it for rotation.
4. **Enable.** Set `gardian.tokenStore.enabled: true` in the values used by the `occitan` app and sync. Gardian
   restarts with `GARDIAN_TOKEN_STORE=openbao` and the scoped token. **Once, at this restart, every in-memory token
   is lost**: callers re-authenticate, and the Farga write-token minter must be re-run if it is enabled
   (`kubectl create job -n occitan-system --from=cronjob/farga-token-minter mint-now`).
5. **Verify** (these are #77's checks; Gardian refuses to start if the store is unusable):
   ```bash
   kubectl get pods -n occitan-system -l app.kubernetes.io/name=gardian          # 1/1 Running
   kubectl logs -n occitan-system deploy/gardian | grep -i "token store"          # no errors
   # a. issue a token (POST /auth with the API key, then POST /tokens with the root bearer) and note the token_id
   # b. restart: kubectl rollout restart -n occitan-system deploy/gardian
   # c. the token still resolves after the restart (it would 401 with the in-memory store)
   # d. revoke:  curl -X DELETE http://gardian:7400/tokens/<token_id> -H "Authorization: Bearer $GARDIAN_ROOT_TOKEN"
   # e. the same token now returns 401
   ```
   The minter (`caissa mint-token`) exercises steps a and d on every run, so a green minter run after the flip is
   a good end-to-end signal.
6. **Check renewal.** The weekly CronJob `gardian-bao-token-renew` renews the periodic token (period 768h):
   ```bash
   kubectl create job -n occitan-system --from=cronjob/gardian-bao-token-renew renew-now
   kubectl logs -n occitan-system job/renew-now      # shows the token's lease duration
   ```

## Applying a corrected policy to a cluster that already ran the setup script

Policies are referenced by name, so rewriting them updates the **existing** token immediately. You do not need a new token, a new
Secret or a Gardian restart:

```bash
scripts/setup-gardian-token-store.sh --dry-run            # review the rendered policies first
scripts/setup-gardian-token-store.sh --policies-only      # rewrite gardian-token-store and gardian-read, nothing else
```

(Re-running the full script also works, but it creates a new token, replaces the Secret and rotates what Gardian uses.) The script
re-checks scoping only on a full run, because it needs a token; after `--policies-only`, verify that data-path delete is now
refused with the token Gardian uses, e.g. a probe `bao delete secret/data/_gardian/tokens/by-id/_probe` must return permission denied.

## Rollback

Set `gardian.tokenStore.enabled: false` and sync. Gardian goes back to the root token and the in-memory store
(tokens issued while the store was on stop being valid; the records left in OpenBao are inert). The Secret,
policies and the renewal CronJob can be left in place or removed.

## Rotating or recreating the scoped token

Re-run `scripts/setup-gardian-token-store.sh --restart`. It creates a new token, updates the Secret and restarts
Gardian. Revoke the previous one with its accessor: `bao token revoke -accessor <old accessor>` (inside the openbao
pod, with the root token). If the renewal job has been failing and the token lapsed, the same re-run recovers.

## Notes

- `GARDIAN_TOKEN_PREFIX` (`gardian.tokenStore.prefix`, default `_gardian/tokens`) and the KV mount (`BAO_MOUNT`,
  default `secret`) must match what the script renders into the policies; pass `--prefix`/`--mount`/`--org` to the
  script if you change them.
- When the flag is on, Gardian's `fetch-admin-secrets` initContainer (`docs/runbooks/gardian-admin-secrets.md`) also
  uses the scoped token; the gardian admin secrets live under `secret/occitan/`, which `gardian-read` covers.

## Verified on this cluster
The first real run (Occitan merged `gardian.tokenStore.enabled`, `427ff5b`) passed with **no changes needed to `scripts/setup-gardian-token-store.sh`**: one Gardian pod 1/1 with no restarts and the OpenBao store in its log; a token issued, Gardian restarted, the same token still resolved (200); `DELETE /tokens/<id>` returned 204 and the token then returned 401; `renew-now` completed with the policies intact; `mint-now` completed with `farga-write-token` unchanged; Secret `gardian-bao-token` present, and the scoped token is an orphan with period 768h and policies `default`, `gardian-read`, `gardian-token-store`. The "not verified against a real OpenBao" caveat above no longer applies to this script. The rest of the cluster still holds the root token (Caissa#86).
