# Agent tier bring-up: scoped OpenBao tokens, then dispatcher + component agents, then Farga write enforcement

For Occitan to run, in this order. Everything below is a procedure to execute on `kind-occitan`; nothing here has been run by the author
(offline-tested scripts only), so each step lists what to check before moving on. Related: `docs/runbooks/openbao-consumer-tokens.md`
(the scripts and the per-component details), `docs/proposals/farga-write-token.md` (the write-auth rollout), `docs/runbooks/secrets-off-argv.md`.

**Order of the whole bring-up (agreed with the coordinator):** (a) the dispatcher first, on its default values (it holds no OpenBao token of its own;
only the Jobs it spawns use `openbaoTokenSecret`, and nothing spawns Jobs until agents or Guilhem ask), (b) the OpenBao wave (sections 1 and 2:
scoped tokens for guilhem, jobs, the minter and one per component; the shared `agents` token is intentionally NOT created, see section 1), (c) the component
agents one at a time (section 3), (d) the root Secret removal (section 4), (e) the Farga writer exercise (section 5). Section 3 describes (a) and (c).

Rule for every command: never print a token or password. Names and exit codes only.

## 0. Preconditions (read-only)
- **Gardian has a persistent token store (Caissa#77) BEFORE the OpenBao wave and the agent tier.** Gardian's default token store is in memory, so every Gardian
  restart or roll invalidates all agent tokens until callers re-authenticate (and the Farga write-token minter must be re-run). Do the rollout in
  `docs/runbooks/gardian-token-store.md` first (`scripts/setup-gardian-token-store.sh`, then `gardian.tokenStore.enabled: true`). Verify, as that runbook says:
  the Gardian log line says the store is openbao (not "in-memory; tokens are lost on restart"); issue a token, `kubectl -n occitan-system rollout restart deploy/gardian`,
  and the same token still resolves; `DELETE /tokens/:id` with the root token then gives 401. Until this holds, anything in sections 1 to 5 can break at the next Gardian roll.
- OpenBao is unsealed and Gardian answers; `kubectl -n occitan-system get deploy openbao gardian farga` are Available.
- The secrets the tokens will read exist in OpenBao. Check **presence only** (exit code, no value), from the OpenBao pod with the root token on stdin:
  ```bash
  OB=$(kubectl -n occitan-system get pod -l app.kubernetes.io/name=openbao -o name | head -1)
  ROOT=$(kubectl -n occitan-system get secret openbao -o jsonpath='{.data.token}' | base64 -d)
  present() { printf '%s\n' "$ROOT" | kubectl exec -i -n occitan-system "$OB" -- sh -c 'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao kv get "$1" >/dev/null 2>&1; echo "$?"' sh "secret/occitan/$1"; }
  for p in gitlab github-app-id github-app-installation-id github-app-private-key synapse-admin-token gardian-root-token gardian-api-key; do echo "$p: $(present $p)"; done
  ```
  `0` = present. **A present value can still be a placeholder** (`gitlab`, `github-app-*` were seeded as placeholders): see "What cannot work yet".
- The `anthropic` Secret exists in `agents` with the credential the agents will use (`api-key` and/or `oauth-token`; see Caissa#124 / `anthropic.credentialType`).
- `ghcr-creds` exists in `agents` (`scripts/refresh-ghcr-creds.sh`), and `farga-write-token` exists in `agents` (written by the minter).

## 1. Create the scoped tokens (no consumer changes yet)
Run from a checkout of `main`, with `kubectl` on `kind-occitan`. Each step prints names and "ok/error" lines only.
```bash
scripts/setup-openbao-consumer-tokens.sh --dry-run               # review the policies it will write (no cluster change)
scripts/setup-openbao-consumer-tokens.sh --only guilhem           # Guilhem's own token (+ its Synapse admin token)
scripts/setup-openbao-consumer-tokens.sh --only jobs              # dispatched Jobs, issue-sync and ingest CronJobs: gitlab + github-app only
scripts/setup-openbao-consumer-tokens.sh --only minter            # the Farga write-token minter
scripts/setup-openbao-consumer-tokens.sh --per-component          # the 8 agent-* tokens (creates ONLY these)
```
- **Do not** run the shared `agents` group: with per-component tokens nothing needs it (it can read all eight Matrix passwords).
- "inconclusive" for a path means it is not seeded yet: seed it, then re-run that group (a re-run revokes the previous token it recorded).
- The script already proves, as root, that each token reads exactly its paths and has no capability on the token store, `sys/`, other secrets or
  the OTHER groups' paths. **Also prove it with the tokens themselves** (the 403 negative checks), using stdin so no token is in a command line:
  ```bash
  probe() { # <secret name in agents> <openbao path under secret/occitan>   -> exit code of `bao kv get` with THAT token (0 = allowed, nonzero = denied)
    kubectl -n agents get secret "$1" -o jsonpath='{.data.token}' | base64 -d | kubectl exec -i -n occitan-system "$OB" -- sh -c \
      'IFS= read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200; bao kv get "$1" >/dev/null 2>&1; echo "$?"' sh "secret/occitan/$2"
  }
  echo "nervi own password (want 0): $(probe openbao-token-agent-nervi matrix/nervi-password)"
  echo "nervi reads farga's password (want nonzero): $(probe openbao-token-agent-nervi matrix/farga-password)"
  echo "nervi reads guilhem's password (want nonzero): $(probe openbao-token-agent-nervi matrix/guilhem-password)"
  echo "nervi reads the Synapse admin token (want nonzero): $(probe openbao-token-agent-nervi synapse-admin-token)"
  echo "nervi reads gardian-root-token (want nonzero): $(probe openbao-token-agent-nervi gardian-root-token)"
  echo "jobs reads gitlab (want 0): $(probe openbao-token-jobs gitlab)"
  echo "jobs reads a Matrix password (want nonzero): $(probe openbao-token-jobs matrix/nervi-password)"
  echo "guilhem reads the Synapse admin token (want 0): $(probe openbao-token-guilhem synapse-admin-token)"
  echo "guilhem reads gardian-root-token (want nonzero): $(probe openbao-token-guilhem gardian-root-token)"
  echo "minter reads gardian-root-token (want 0): $(probe openbao-token-minter gardian-root-token)"
  echo "minter reads gitlab (want nonzero): $(probe openbao-token-minter gitlab)"
  ```
  (`openbao-token-minter` lives in `occitan-system`, not `agents`: for that one use `-n occitan-system` in the `kubectl get secret`.) Repeat the
  first three lines for a couple of other components. Stop if any "want nonzero" prints 0.
- Check the Secrets exist: `kubectl -n agents get secret -o name | grep openbao-token` should list guilhem, jobs and the eight `agent-*`;
  `occitan-system` should list `openbao-token-minter`.

## 2. Switch the charts to the scoped tokens
The values live in the Applications: `occitan` and `guilhem` in the Occitan root (`deploy/apps/`), `component-agents` and `dispatcher` in
`deploy/apps-manual/` of the Occitan repo (applied by hand). Change one at a time, wait for Healthy, and run the check before the next.

| order | Application / chart | value(s) | what restarts when it syncs | check |
|---|---|---|---|---|
| 1 | `occitan` | `openbaoTokens.enabled: true`; `openbaoTokens.renew.groups: {guilhem: true, agents: false, jobs: true, minter: true}`; `openbaoTokens.renew.components: [gardian, fondament, farga, amassada, cor, caissa, charradissa, nervi]` | nothing running: the Farga token minter CronJob now reads `openbao-token-minter` (next run), and weekly renewal CronJobs appear (one per group, plus one per component) | `kubectl -n agents get cronjob \| grep openbao-token-renew`; trigger one: `kubectl -n agents create job --from=cronjob/openbao-token-renew-jobs renew-test` and check it Completes |
| 2 | `guilhem` | `openbaoTokenSecret: openbao-token-guilhem` | the Guilhem pod (Recreate): its `fetch-tokens` init reads the new Secret. Brief downtime | Guilhem answers a chat turn; `kubectl -n agents logs deploy/guilhem -c fetch-tokens` shows "tokens written" |
| 3 | `dispatcher` | `openbaoTokenSecret: openbao-token-jobs` | the dispatcher pod (it gains `OPENBAO_TOKEN_SECRET`, which dispatched Jobs' init containers use) | `kubectl -n agents rollout status deploy/dispatcher` |
| 4 | `component-agents` | `openbaoTokenPerComponent: true` **and** `openbaoJobsTokenSecret: openbao-token-jobs` (the render fails without the second) | the 8 agent Deployments (each now reads `openbao-token-agent-<name>`); the issue-sync/ingest CronJobs read `openbao-token-jobs` on their next run | see section 3 |

If `anthropic.credentialType: oauth` is in use, set it on `guilhem`, `component-agents` and `dispatcher` too (each rolls its pods; Caissa#124).
Flipping a value back restores the old behaviour (everything defaults to the root `openbao` Secret).

## 3. Dispatcher and component agents: bring-up order and what they need
Prerequisites in namespace `agents` (check, do not create blindly): `ghcr-creds`, `anthropic` (`api-key` required unless `anthropic.credentialType: oauth`;
`oauth-token` optional), `farga-write-token`, the scoped Secrets from step 1, and in `occitan-system`: Farga, Fondament, Gardian, nervi-mcp and the
NATS server reachable (`nervi-nats`).

**Chart knobs from #153 (check them before the first sync).** The CronJobs take `cronjobs.<job>.suspend` and `cronjobs.<job>.schedule` for `ingest`, `issueSync` and
`scan`; `cronjobs.stagger.enabled` (default on, `stepMinutes: 5`) spreads the eight agents' schedules so they do not all start together; the issue-sync job runs
`issueSyncImage` (default: the agent image) with no runtime `apt-get`; the agent memory limit is 768Mi. The local manifests suspend issue-sync
(`cronjobs.issueSync.suspend: true`) until the GitHub App credentials are real; do not unsuspend it before then.

**Farga project name.** The agents' `FARGA_PROJECT` defaults to the agent's own name (`gardian`, `cor`, ...), but the cluster's Farga docs tree has a single
top-level project, `occitan`, with the components as directories (amassada, caissa, charradissa, cor, farga, fondament, gardian). Those per-agent projects do not
exist there. Set `fargaProject: occitan` in the component-agents values (the Application's `helm.values`) before the first run, and check `GET /projects`.

1. **Dispatcher first, before the OpenBao wave** (`kubectl apply -f deploy/apps-manual/dispatcher.yaml` in the Occitan repo; no tokens involved at this point: it runs on its defaults, and
   its `openbaoTokenSecret` is switched to `openbao-token-jobs` in section 2, row 3). The agents call its MCP endpoint. Wait Healthy.
2. **Component agents, one first.** The chart deploys every name in `agents:`; for the first run override the list to a single agent (for example
   `nervi`) in the Application's `helm.values`, verify it end to end (below), then restore the full list. Each agent is a Deployment `<name>-agent`
   (+ Service), a `<name>-ingest` weekly CronJob, a `<name>-issue-sync` CronJob and a `<name>-scan` CronJob.
3. For each agent: `kubectl -n agents rollout status deploy/<name>-agent`; `kubectl -n agents logs deploy/<name>-agent -c fetch-tokens` should end with
   "tokens written" and **no** "cannot read secret/occitan/matrix/<name>-password" error (in per-component mode a denied or missing own-path read is logged).

**Matrix users for the agents: nobody creates them today, and none are needed yet.** The designed bootstrap Job (register nine Matrix users through
shared-secret registration and store `secret/occitan/matrix/<agent>-password`, see the per-agent-matrix-independence spec in the Occitan repo) was never
implemented: no template consumes `matrixBootstrap.image`, `scripts/matrix-reset.sh` only registers `occitan-admin`, `pierre-luc` and `claude-session`
(Guilhem is a virtual AS user), and Charradissa/Corrier do not create them. And nothing in `caissa-cli` reads `MATRIX_PASSWORD`/`MATRIX_USER`
(the init container only exports `MATRIX_PASSWORD` into `/creds/tokens.env`, tolerant of an empty value): chat to the agents goes over Nervi (Corrier owns the
chat-platform credentials). So the agent tier runs without those users. If per-agent Matrix sessions are wanted later, that bootstrap must be built first
(to file as its own issue); until then the `matrix/<component>-password` paths may stay unseeded (the agents' `fetch-tokens` logs the error and continues with an empty password).

## 4. Only after the agents run on scoped tokens: remove the root Secret from `agents`
Preconditions: step 2 rows 1-4 done and verified; every Deployment, CronJob and Job in `agents` references a scoped Secret:
```bash
kubectl -n agents get deploy,cronjob -o json | python3 -c '
import sys, json
for it in json.load(sys.stdin)["items"]:
    names = json.dumps(it)
    if "\"name\": \"openbao\"" in names: print("STILL USES THE ROOT SECRET:", it["kind"], it["metadata"]["name"])'
```
(no output = clean). Then:
```bash
kubectl -n agents delete secret openbao
```
and for future `scripts/init-openbao.sh` runs use `--no-agents` so it does not recreate it.
**Rollback if something breaks** (an agent or Job cannot read OpenBao): re-create it from the copy in `occitan-system` without printing it:
```bash
kubectl -n occitan-system get secret openbao -o json \
 | python3 -c 'import sys,json; d=json.load(sys.stdin); m=d["metadata"]; m["namespace"]="agents"; [m.pop(k,None) for k in ("resourceVersion","uid","creationTimestamp","annotations","ownerReferences","managedFields")]; print(json.dumps(d))' \
 | kubectl apply --server-side --force-conflicts -f -
```
and flip the offending value back to its default (section 2), then investigate which path the scoped token lacked (the init container's error names it).

## 5. First exercise of each Farga writer in the agent tier (then enforce)
Farga stays `FARGA_AUTH_MODE=off` until the counters prove every writer sends the bearer (`docs/proposals/farga-write-token.md`, step 7).
Baseline first: `kubectl -n agents exec deploy/guilhem -- sh -c 'curl -s http://farga.occitan-system.svc.cluster.local:7500/auth/status'` (read-only; note `would_reject_total` and `by_route`).

| writer | trigger (one agent first) | proof |
|---|---|---|
| ingest CronJob | `kubectl -n agents create job --from=cronjob/nervi-ingest ingest-test-1` | the Job Completes (see "cannot work yet": it needs the component's Farga project and a GitHub token); `would_reject_total` does not rise for `POST /signals` / the ingest routes |
| dispatch ack | publish one harmless dispatch to the agent through the nervi MCP (`nervi_publish` on `occitan.dispatch.nervi`, a payload like `{"task":"ack test"}`) | the agent logs "Processing dispatch"; a signal `source=nervi-dispatch-ack` appears in Farga project `nervi` (`GET /signals/recent`); `would_reject_total` unchanged |
| dispatcher invoke | call the dispatcher MCP tool that spawns a Job (via Guilhem, or a `tools/call` to `dispatcher.agents:9090/mcp`) for the agent | a Job `<...>` starts, its `fetch-tokens` uses `openbao-token-jobs`, and its Farga writes carry `FARGA_AUTH_TOKEN` (the env is `optional`, from `farga-write-token`); counters unchanged |

When all three show no `would_reject` for the agent-tier routes (and `mcp_uninspected_total` is understood), repeat for the other seven agents, then follow
the Farga write-token rollout to switch the mode (`FARGA_AUTH_MODE`), with `kubectl -n occitan-system rollout restart deploy/farga` after the Secret changes.

## What cannot work yet
- **`gitlab` and `github-app-*` are placeholders** in OpenBao: tokens will read them successfully (exit 0) but the values are not real, so the GitHub App
  installation token cannot be minted. The ingest/issue-sync/scan CronJobs print "continuing without a fresh GitHub token" and then cannot read private
  repos or open issues. Seed the real values first (`scripts/seed-secret.sh`, one field at a time with `--field`/`--create`).
- **Direct Anthropic HTTP calls (Caissa#123)**: graph extraction, Amassada dispatch, the Farga librarian and the Charradissa responder call
  `api.anthropic.com` with `x-api-key`, so they need a real console API key, not an OAuth token. **Fixed for the `agents` namespace**: the `anthropic`
  Secret there holds the console key (`api-key`) and Guilhem's graph extraction works (no `extraction API error` or 401, stored graph layers present).
  Still true for `occitan-system/anthropic` (Charradissa, which no longer needs it) and for **Farga** (the librarian needs its own key wiring). Turns
  use the `claude` CLI and never depended on this.
- **Ingest CronJobs and the Farga project**: `caissa ingest --component <name>` does **not** use `FARGA_PROJECT`; it always writes the `[<name>][codebase]` and
  `[<name>][architecture]` nodes into project `occitan` with the component as a scope, which matches the cluster's docs tree (one project, component directories).
  `FARGA_PROJECT` is read by `caissa listen` (the agent Deployment), so the trap is there: leave the chart default and the agents work in a project that does not
  exist. Set `fargaProject: occitan` (see section 3). `caissa ingest` needs no change.
- **No Matrix users for the agents** (above): fine for now, blocks per-agent Matrix sessions.
- **`matrixBootstrap.image`** has no consumer; nothing registers Matrix users.
- Real convergence times, the restart behaviour of the guilhem and agent pods while OpenBao is down, and the Farga writer counters on a live cluster are
  unverified: the scripts and charts are only tested offline against stubs.
