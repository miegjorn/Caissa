# Farga write token: deploy-time minting (Option C)

**Status:** implemented across several PRs, not yet deployed or verified on a cluster. Tracking issue: Caissa#80.
Related: miegjorn/Farga#19 (authentication), Farga#24 (`FARGA_WRITE_TOKEN_PREVIOUS`), Gardian#30/#31/#32,
miegjorn/nervi#20 and #9 (the consumers that triggered this), Caissa#77 and #76.

## Decision

Farga authenticates writes with a **static shared bearer secret**. Caissa mints it **at deploy time**:
a small minter walks Gardian's credential chain once and puts *only the resolved secret* into a k8s
Secret in each consumer namespace. Consumers read it with a plain `secretKeyRef` and send
`Authorization: Bearer`. Farga compares it locally against its own `FARGA_WRITE_TOKEN` (same secret,
same source). **No Gardian agent token ever reaches a consumer**, so Gardian restarts and token expiry
(1 h TTL, in-memory store) cannot affect writers.

Rejected alternatives: (A) callers send a Gardian agent token and Farga validates it through Gardian
(makes every write depend on a token that dies on any Gardian restart); (B) callers fetch the secret from
Gardian themselves (every caller needs Gardian client logic and credentials).

## Flow

```
OpenBao  secret/occitan/org/occitan/farga-writer/farga_api_token     (the shared secret, seeded by a human)
   │  read on every resolve by Gardian
   ▼
Gardian  capability farga_write, identity occitan/farga-writer (may resolve ONLY farga_write)
   ▲
   │ 1 POST /auth {api_key}                                 -> RootToken
   │ 2 POST /tokens {root_token, address}   (root bearer)   -> AgentToken
   │ 3 POST /credentials/resolve {agent_token, farga_write} -> the secret   (require status == "resolved")
   │ 4 write ONLY that secret to Secret farga-write-token/{token[,previous]} in each namespace
   │ 5 DELETE /tokens/<root token_id> (root bearer)         -> ALWAYS, also on every failure path
Caissa minter (CronJob farga-token-minter, caissa mint-token)  ── the only holder of GARDIAN_ROOT_TOKEN + GARDIAN_API_KEY
   │
   ├─► Secret farga-write-token in `agents`          -> Guilhem, component agents, dispatcher, dispatched Jobs
   ├─► Secret farga-write-token in `occitan-system`  -> Farga (FARGA_WRITE_TOKEN[_PREVIOUS]), tick-poller, Charradissa
   └─► Secret farga-write-token in `nervi`           -> nervi stream-provision Job (nervi#20b), SRE sensor (nervi#9)
```

## Contract

| Item | Value |
|---|---|
| Secret name / key | `farga-write-token` / `token`; `previous` during a rotation overlap |
| Env var in consumers | `FARGA_AUTH_TOKEN` (`secretKeyRef`, **`optional: true`**) |
| Farga's env | `FARGA_AUTH_MODE=off\|enforce`, `FARGA_WRITE_TOKEN`, `FARGA_WRITE_TOKEN_PREVIOUS` (Farga#24) |
| Header | `Authorization: Bearer <token>` on Farga write routes; `/mcp` only for `tools/call` of a non-read tool |
| Gardian identity | `occitan/farga-writer`, resolves only `farga_write` (Gardian#31) |

`optional: true` means a pod starts whether or not the Secret exists, so wiring consumers is safe before the
minter has ever run and while Farga is in `off` mode.

### How each consumer reads it

| Consumer | Where | How it sends the bearer |
|---|---|---|
| Caissa reporter, `listen` signal posts, dispatch ack, SRE watchdog bug signal, tick-poller KV, ingest | Rust, `caissa_core::farga_auth::authorize()` | reads `FARGA_AUTH_TOKEN`, `bearer_auth` (sensitive header, never logged); no env => no header |
| Agents' MCP configs (`farga` server) | `farga_auth::mcp_server()` and `sandbox/entrypoint.sh` | `headers.Authorization = "Bearer ${FARGA_AUTH_TOKEN}"`, expanded by Claude Code from the environment, so the value is never written to a config file; header added only when the variable is set |
| Scheduled-tick `curl -X PUT .../kv/schedule/...` (agent prompts) | prompt text | `-H "Authorization: Bearer $FARGA_AUTH_TOKEN"`, expanded by the agent's shell |
| `sandbox/entrypoint.sh` `POST /signals` | python | header from `FARGA_AUTH_TOKEN` |
| Dispatched agent Jobs | `dispatch.rs` | optional `secretKeyRef` farga-write-token/token in the Job spec |
| Charts (Guilhem incl. SRE watchdog, component agents incl. ingest, tick-poller, Charradissa, dispatcher) | `FARGA_AUTH_TOKEN` env next to every `FARGA_URL` | optional `secretKeyRef` |
| **nervi** stream-provision Job, SRE sensor | nervi repo | same Secret in the `nervi` namespace; **they must never be given the Gardian root bearer or api key** |

## Failure semantics (minter)

| Situation | Behaviour |
|---|---|
| `/auth` returns **500** (Gardian PR #32: issuance fails closed when the audit trail cannot be written) | retried with backoff (default 4 attempts), then a **hard failure**; never proceeds. No token exists, so nothing to revoke |
| `/auth` 401 | wrong `GARDIAN_API_KEY`; not retried |
| `/tokens` 401 | wrong `GARDIAN_ROOT_TOKEN` bearer or expired root token; root token is still revoked |
| `/credentials/resolve` 200 with `status: "degraded"` | **failure**: the capability is not allowed for the identity, or its secret is not seeded. Denial is not a 403 |
| resolve 503 | token store/OpenBao unreachable; fail closed, retried |
| Write fails in one namespace | reported by namespace only (errors never include values); other namespaces are still written; run exits non-zero |
| Revoke fails after a successful write | Secrets stay written; run exits non-zero so the CronJob surfaces it. 404 on revoke counts as already revoked |

Nothing in logs or errors ever contains the api key, root bearer, root token, agent token or the secret (asserted in tests).

## Roll-out order

Each step is independently reversible; stop and verify between steps.

1. **Gardian**: deploy the image that contains #31 (`farga_write` + `policies`) and #32. A build without #31 silently
   ignores `policies`, so the restriction would not be enforced.
2. **Admin secrets** (Caissa#79 / PR #78): seed `gardian-root-token` and `gardian-api-key` in OpenBao, then set
   `gardian.adminSecrets.enabled=true` (runbook: `docs/runbooks/gardian-admin-secrets.md`).
3. **Seed the shared secret** (long random, 32+ bytes):
   `openssl rand -hex 32 | tr -d '\n' | scripts/seed-secret.sh occitan/org/occitan/farga-writer/farga_api_token`
   (field must be `value`, the default).
4. **Callers** (PR #81): merge and deploy. With no `FARGA_AUTH_TOKEN` they send no header, so nothing changes.
5. **Minter + chart** (this PR and PR #82): set `fargaWriteToken.enabled=true`; trigger once:
   `kubectl create job -n occitan-system --from=cronjob/farga-token-minter mint-now`.
   Verify (no values printed): `kubectl get secret farga-write-token -n <ns> -o jsonpath='{.data}' | jq 'keys'` in
   `agents`, `occitan-system`, `nervi` shows `["token"]`.
6. **Restart consumers and Farga** so the env is resolved at pod start (Farga stays `off`, so it still accepts everything).
7. **Verify callers actually send the bearer** before enforcing. Once Farga#27 lands (it comes after Farga#24), Farga in
   `off` mode exposes `GET /auth/status`: the mode, `would_reject_total` and capped per-path counts (never the token), plus a
   rate-limited warning that logs only method and path. Watch `would_reject_total` stay at zero over a window that covers
   every writer (including the daily/scheduled ones), then enforce. Until #27 lands this step is not observable, so the first
   signal of a caller missing the header is a 401 after enforcing (rollback below).
8. **Enforce**: set `farga.authMode: enforce`, sync. Watch for 401s on writes.
   **Rollback:** set `farga.authMode: off`, sync. Nothing else needs to change.

## Rotation

Uses Farga's two-token overlap (Farga#24: `FARGA_WRITE_TOKEN_PREVIOUS`):

1. Seed the new value at the same OpenBao path (Gardian reads it on every resolve; nothing is cached).
2. Run the minter (`kubectl create job ... --from=cronjob/farga-token-minter`). Each namespace's Secret becomes
   `token=NEW, previous=OLD`; Farga's Secret is in `occitan-system`.
3. **Restart Farga first** so it accepts NEW and OLD. Then restart consumers to pick up NEW (rolling). Writers that have not
   restarted yet keep working because OLD is still accepted.
4. When every consumer has restarted and verified: set `fargaWriteToken.clearPrevious=true`, sync, run the job once,
   set it back to `false`. Restart Farga to stop accepting OLD.

Until Farga#24 lands there is no overlap: do step 1-2, then restart Farga and the consumers together; expect a short
window of 401s on writers that still hold the old value. Callers differ in how they handle a failed write (the dispatch ack is best-effort and only logs;
others return the error to their caller), so schedule the restart for a quiet moment.

Re-running the minter with an unchanged value rewrites nothing and keeps any existing `previous`, so the daily CronJob is a
harmless self-heal (for example if a Secret was deleted).

## Security notes and limits

- The minter is the high-value target: it fetches the Gardian root bearer and api key from OpenBao with the `openbao` root
  token (same pattern as Guilhem's `fetch-tokens`), holds them in a memory-backed volume for one short run, and its
  ServiceAccount can only `get`/`patch` the Secret `farga-write-token` and `create` Secrets in the listed namespaces.
  Kubernetes cannot restrict `create` by resource name, so that verb is namespace-wide for Secrets.
- **No NetworkPolicy yet (Caissa#76)**: any pod that can reach `gardian:7400` can use a root bearer it obtains. Restricting
  this is a prerequisite for treating the root bearer as protected.
- The minter's root token is revoked at the end of every run, so a run leaves no live Gardian token (revoking the root
  cascades to the agent token it minted). Gardian's in-memory token store (Caissa#77) is irrelevant to this design.
- The shared secret is static and long-lived by design; rotation is the control, not expiry.
- The `nervi` namespace is created by the nervi app, not this chart. `fargaWriteToken.namespaces` includes it by default, so
  that namespace must exist before the chart syncs the Role/RoleBinding there (or remove it from the list until it does).
- `fargaWriteToken.enabled` refuses to render unless `gardian.adminSecrets.enabled` is also set.

## Open items

- **Not verified on a real cluster or Gardian.** The minter is tested against a mock Gardian and an in-memory store; the real
  Kubernetes store (get + server-side apply) and the RBAC have not been exercised. First deploy: run the job once and inspect
  all three Secrets.
- **Farga fails closed on a missing token (confirmed by the Farga session).** With `FARGA_AUTH_MODE=enforce` and no
  `FARGA_WRITE_TOKEN` (or `_FILE`), an empty token, an unreadable file or an invalid mode, Farga aborts at startup, before it opens
  its database. So an absent optional Secret cannot silently leave writes open: the pod fails to start instead. Consequence for
  the roll-out: do not set `farga.authMode: enforce` before step 5 has populated the Secret, or Farga will crash-loop (rollback:
  set it back to `off`).
- **Pending: Farga#27 (`GET /auth/status`, the `off`-mode counter)** lands after Farga#24. Until then step 7 cannot be verified
  from Farga's side. The route name and fields above are as described by the Farga session, not yet verified against the
  implementation; re-check this section when #27 merges.
- Minter image tag is `latest` (matches the tick-poller convention); it must contain `caissa mint-token` (PR #82).
