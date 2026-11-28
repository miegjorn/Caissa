# Farga write token: deploy-time minting (Option C)

**Status:** implemented across several PRs, not yet deployed or verified on a cluster. Re-checked against Farga's `/auth/status`
implementation and README (Farga#29) in Caissa#94. Tracking issue: Caissa#80.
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
| Header | `Authorization: Bearer <token>` on Farga write routes; `/mcp` only for `tools/call` of a non-read tool. A rejected `/mcp` write is a plain HTTP `401` (not a JSON-RPC error object), so MCP clients must be configured to send the header, which the agents' MCP configs do |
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
   Farga must come up with `FARGA_WRITE_TOKEN` set: that is what makes its `off`-mode counter check the token's validity and
   not only its presence (see step 7).
7. **Verify callers actually send a valid bearer** before enforcing, using Farga's `off`-mode counter (Farga#27, merged in
   Farga#29). In `off` mode Farga blocks nothing but counts the writes `enforce` *would* reject, and logs them at most once a
   minute per `METHOD route` (method and route template only, never token material). Read it from inside the cluster:
   ```bash
   kubectl exec -n <ns> <any pod with curl> -- curl -s http://farga.occitan-system.svc.cluster.local:7500/auth/status
   ```
   `GET /auth/status` is unauthenticated and read-only (`/health` is unchanged). Response:
   `{"mode":"off","check":"presence","would_reject_total":0,"mcp_uninspected_total":0,"by_route":{},"max_tracked_routes":64}`

   | Field | Meaning for the roll-out |
   |---|---|
   | `mode` | `off` or `enforce`. In `enforce`, `would_reject_total` stays 0 (real 401s happen instead) |
   | `check` | `"token"` when Farga also has a current `FARGA_WRITE_TOKEN[_FILE]`: validity is checked, so a caller with a **wrong or stale** token is counted. `"presence"` otherwise: only a missing/empty bearer is counted. **Require `"token"`** (step 6) |
   | `would_reject_total` | writes that `enforce` would have rejected (non-GET/HEAD/OPTIONS requests, plus `/mcp` `tools/call` of a non-read tool). Must stay **0** |
   | `by_route` | which `METHOD route` are affected, using route *templates* (e.g. `PUT /kv/*path`); capped at 64 keys, the rest sum under `other`. Says *what* is unauthenticated, not *which pod* |
   | `mcp_uninspected_total` | unauthenticated `/mcp` writes whose body was **not inspected** (no `Content-Length`, or over 2 MiB). They are passed through and are **not** in `would_reject_total`. A non-zero value means "not yet proven": do not enforce on it |
   | `max_tracked_routes` | the cap on `by_route` |

   **Exit condition for step 8:** `check` is `"token"`, and both `would_reject_total` and `mcp_uninspected_total` stay `0`
   over a window that covers every writer, including the slow ones: the scheduled `ingest` CronJobs, self-scheduled ticks (the
   `curl -X PUT .../kv/schedule/...` re-arms) and anything triggered by a human. (The minter itself does not write to Farga.) Because `by_route` only names a route, tie any non-zero route back to a caller with
   the call-site table above (for example `PUT /kv/*path` is an agent's scheduled-tick `curl`, `POST /signals` is a reporter
   or ack). The counter resets when Farga restarts, so do not restart it during the window.
8. **Enforce**: set `farga.authMode: enforce`, sync. Watch for 401s on writes.
   **Rollback:** set `farga.authMode: off`, sync. Nothing else needs to change.

## Rotation

Uses Farga's two-token overlap (Farga#24: `FARGA_WRITE_TOKEN_PREVIOUS`). Farga accepts the current and the previous token, ignores
`PREVIOUS` when it is blank or equal to the current one, never enables enforcement on it alone, and returns the same `401` whichever
token was presented, so nothing reveals which one matched. (Farga also supports `_FILE` variants of both variables; the chart uses
the env form, which is read at startup, hence the restarts below.)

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
- **Farga#27 is implemented (Farga#29); this doc was re-checked against its README (Caissa#94).** Limits that remain:
  the counter attributes by `METHOD route` only, not by pod; a non-zero `mcp_uninspected_total` blocks the "proven" claim until
  those bodies are understood; and the counts reset on a Farga restart. Farga's rollout order in its own README matches the
  one above.
- Minter image tag is `latest` (matches the tick-poller convention); it must contain `caissa mint-token` (PR #82).
