# Installing the Occitan Stack

This guide takes you from a bare macOS machine to a running Occitan stack with Guilhem alive in a local Kubernetes cluster.

## What you are setting up

```
kind (local Kubernetes)
├── occitan-system      Gardian · Farga · Amassada · Charradissa · Synapse · Postgres · Element
├── agents              Guilhem (always-on, stateless, wired to Farga + Matrix)
└── argocd              ArgoCD · Argo Workflows
```

The domain `occitane.guilhem` is the Matrix homeserver name. It is permanent — rooms and agent identities (`@guilhem:occitane.guilhem`) are tied to it. Do not change it after the first run.

---

## Prerequisites

- macOS with [Homebrew](https://brew.sh) installed
- [Docker Desktop](https://www.docker.com/products/docker-desktop/) running
- An `ANTHROPIC_API_KEY` (Amassada and Charradissa need it)
- (Optional) An `XAI_API_KEY` for Grok complementary support in dispatched agents / Guilhem tasks (when MODEL starts with "grok")

---

## Step 1 — Bootstrap the cluster

Run from the Caissa repo root:

```bash
bash scripts/bootstrap.sh
```

This installs `kind`, `kubectl`, `helm`, `argocd`, and `argo` (Argo Workflows CLI) via Homebrew if they are missing, then:

1. Creates a kind cluster named `occitan`
2. Installs MetalLB (LoadBalancer IPs on `172.18.0.200–250`)
3. Installs ingress-nginx
4. Installs cert-manager
5. Installs ArgoCD
6. Installs Argo Workflows
7. Patches CoreDNS so `occitane.guilhem` resolves within the cluster

The script is idempotent — safe to re-run.

### Host-side DNS

For your browser and CLI tools on your Mac to reach `occitane.guilhem`, add a hosts entry:

```bash
sudo sh -c 'echo "172.18.0.200  occitane.guilhem" >> /etc/hosts'
```

Or with dnsmasq (recommended if you plan to use multiple `.guilhem` subdomains):

```bash
echo 'address=/.guilhem/172.18.0.200' >> /usr/local/etc/dnsmasq.conf
brew services restart dnsmasq
```

---

## Step 2 — Build the Guilhem agent image

```bash
caissa build guilhem
```

This reads `Fondament/definitions/fondament/guilhem.yaml`, assembles the persona, and produces `caissa-sandbox:guilhem` with Guilhem's identity baked into `~/.claude/CLAUDE.md`.

If `Fondament` is not at `../Fondament` relative to your working directory, override:

```bash
caissa build guilhem --fondament-path /path/to/Fondament
```

---

## Step 3 — Deploy the stack via ArgoCD

### 3a. Access ArgoCD

```bash
kubectl port-forward svc/argocd-server -n argocd 8080:443
```

Open `https://localhost:8080`. Username: `admin`. Password from:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d
```

Log in with the CLI too:

```bash
argocd login localhost:8080 --username admin --insecure
```

### 3b. Helm dependencies

The occitan chart has **no external chart dependencies** — PostgreSQL is an in-chart
StatefulSet using the official `postgres:15-alpine` image (`templates/postgresql.yaml`).
The bitnami/postgresql subchart was removed because its images are no longer pullable from
Docker Hub. Nothing to lock; skip straight to registering the repo.

### 3c. Register the GitHub repo with ArgoCD

ArgoCD needs read access to the Caissa repo to pull chart changes.

**Via SSH (recommended — reuses your existing key):**
```bash
argocd repo add git@github.com:miegjorn/Caissa.git \
  --ssh-private-key-path ~/.ssh/id_ed25519
```

**Via HTTPS token:**
```bash
# `argocd repo add --password` would put the token in the command line; register the repo declaratively instead (bash):
read -rsp "GitHub token: " GITHUB_TOKEN; echo
kubectl create secret generic repo-caissa -n argocd \
  --from-file=type=<(printf 'git') --from-file=url=<(printf 'https://github.com/miegjorn/Caissa.git') \
  --from-file=username=<(printf 'bedardpl') --from-file=password=<(printf '%s' "$GITHUB_TOKEN") \
  --dry-run=client -o yaml \
  | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
  | kubectl apply --server-side --force-conflicts -f -     # label and apply in one step: no window with an unlabelled Secret
unset GITHUB_TOKEN
```

> SSH is strongly preferred for a private repo. With an HTTPS URL and no valid
> credential, the repo-server reports `ComparisonError: ... authentication required`
> and the app shows sync status `Unknown` (health is still computed from live state).

### 3d. Bootstrap the root app

The GitOps root lives in the **Occitan** repo (`bootstrap/argocd-bootstrap.sh`; Occitan is the single root since miegjorn/Occitan#48).
Caissa no longer ships a root app or an AppProject (Caissa#129); do not apply anything from `deploy/argocd/` except
`resource-limits.yaml`. Run Occitan's bootstrap, then ArgoCD syncs the `occitan`, `guilhem`, `minio`, `fondament`, `nervi` and `corrier`
Applications from there. From this point on, every push to the Caissa repo triggers a rollout of the relevant services.

Watch the sync:
```bash
argocd app list
argocd app get occitan
argocd app get guilhem
```

### 3e. Build and load the service images (local kind)

The four Rust services (`gardian`, `farga`, `amassada`, `charradissa`) deploy with
`imagePullPolicy: Never` — the chart expects the images to be **present on the kind node**,
not pulled from a registry. Build them locally and load them in. The service repos must sit
as siblings of `Caissa` (`../Gardian`, `../Farga`, `../Amassada`, `../Charradissa`):

```bash
cd ..   # parent dir holding all the repos

# gardian / farga / amassada build straight from their repo root
for s in gardian:Gardian farga:Farga amassada:Amassada; do
  svc=${s%%:*}; repo=${s##*:}
  docker build -t "ghcr.io/miegjorn/${svc}:latest" "$repo"
  kind load docker-image "ghcr.io/miegjorn/${svc}:latest" --name occitan
done

# charradissa-core has a path dependency on amassada-core, so Amassada must be
# supplied as a named build context (it lands at /Amassada inside the build):
docker build --build-context amassada=./Amassada \
  -t ghcr.io/miegjorn/charradissa:latest ./Charradissa
kind load docker-image ghcr.io/miegjorn/charradissa:latest --name occitan
```

Notes:
- The builders use `rust:1.90-slim` (older toolchains fail to parse newer crate manifests).
- Each repo has a `.dockerignore` excluding `target/` to keep the build context small.
- `postgres:15-alpine`, `matrixdotorg/synapse` and `vectorim/element-web` are public images
  pulled by the node directly — no `kind load` needed.

When you rebuild a service, re-`kind load` it and restart its Deployment
(`kubectl rollout restart deploy/<svc> -n occitan-system`).

---

## Step 4 — Configure secrets

There are three steps: **bootstrap k8s secrets** (4a, which OpenBao itself and the pods
that inject env need), **initialising OpenBao** (4b, one-shot after fresh deploy), and
**seeding application secrets** (4c, the real source of truth that Gardian fronts).

### 4a. Bootstrap k8s secrets

```bash
kubectl create namespace occitan-system
kubectl create namespace agents

# Anthropic API key — consumed directly via env by Amassada/Charradissa/Guilhem.
# (Also seeded into OpenBao below; this env copy is the bootstrap until everything
# resolves through Gardian.)
# (bash only: `<(...)` passes the key to kubectl as a file descriptor, so it never appears in a command line.)
for ns in occitan-system agents; do
  kubectl create secret generic anthropic -n "$ns" \
    --from-file=api-key=<(printf '%s' "${ANTHROPIC_API_KEY}")
done

# Using a Claude OAuth token (from `claude setup-token`, sk-ant-oat...) instead of a console API key (Caissa#124)?
# It must NOT go in `api-key`: the claude CLI would send it as x-api-key and get 401. Store it under `oauth-token`
# (wired to CLAUDE_CODE_OAUTH_TOKEN; the `claude` children drop ANTHROPIC_API_KEY when it is present) and set
# `anthropic.credentialType: oauth` in the guilhem, component-agents and dispatcher chart values, which makes `oauth-token`
# required and `api-key` optional (dispatched Jobs included). `api-key` may then hold a console key or be absent.
#   kubectl create secret generic anthropic -n agents --from-file=oauth-token=<(printf '%s' "$CLAUDE_CODE_OAUTH_TOKEN")
# Limit: components that call api.anthropic.com directly with x-api-key (Amassada dispatch/graph extractor, Farga librarian,
# Charradissa responder) cannot use an OAuth token and still need a real API key (Caissa#123).

# xAI (Grok) API key — optional, for complementary Grok model support.
# Create the k8s secret (and later seed to OpenBao).
for ns in occitan-system agents; do
  kubectl create secret generic xai -n "$ns" \
    --from-file=api-key=<(printf '%s' "${XAI_API_KEY}") 2>/dev/null || true
done
```

OpenBao deploys automatically as part of the occitan chart (`templates/openbao.yaml`,
file-storage backend, PVC-backed). On a fresh deploy it starts **sealed** — run the
one-shot init script after the stack is up (Step 4b).

### 4b. Initialise OpenBao (one-shot after fresh deploy)

`scripts/init-openbao.sh` reads the unseal key and root token from the OpenBao PVC,
patches the `openbao` k8s secret in both `occitan-system` and `agents` namespaces,
enables the KV v2 secrets engine, and restarts Gardian so it picks up the token:

```bash
bash scripts/init-openbao.sh
```

Run this once after every fresh cluster build. If OpenBao's pod restarts but the PVC
survives, it will auto-unseal on the next pod start and the existing k8s secret remains
valid — no need to re-run unless the PVC was wiped.

### 4c. Seed application secrets into OpenBao

`scripts/seed-secret.sh` reads the root token from the `openbao` k8s secret (no
hard-coded token needed). Pipe the secret value over stdin:

```bash
echo -n "$ANTHROPIC_API_KEY"  | scripts/seed-secret.sh occitan/anthropic
echo -n "$XAI_API_KEY"        | scripts/seed-secret.sh occitan/xai
echo -n "$GITLAB_TOKEN"       | scripts/seed-secret.sh occitan/gitlab --restart agents/guilhem
```

**Adding a second field to a secret.** Without `--field`, `seed-secret.sh` uses `bao kv put`, which REPLACES every field of the secret.
To add or update one field and keep the others, pass `--field` (it uses `bao kv patch`; add `--create` if the secret does not exist yet):

```bash
# the Anthropic credential has two fields: `value` (a console API key) and `oauth-token` (a `claude setup-token` token, sk-ant-oat...)
echo -n "$ANTHROPIC_API_KEY"        | scripts/seed-secret.sh occitan/anthropic                          # field: value
echo -n "$CLAUDE_CODE_OAUTH_TOKEN"  | scripts/seed-secret.sh occitan/anthropic --field oauth-token     # keeps `value`
```

In the cluster, the k8s Secret `anthropic` is the one pods read (key `api-key` -> `ANTHROPIC_API_KEY`, key `oauth-token` ->
`CLAUDE_CODE_OAUTH_TOKEN`; see `anthropic.credentialType` in the charts). Nothing derives that Secret from OpenBao yet, so the
OpenBao fields `value` and `oauth-token` correspond to the k8s keys `api-key` and `oauth-token` by hand.

GitHub credentials are seeded separately — see "Guilhem's GitHub / GitLab access" below.
`occitan/github` (a static personal access token) is retired; agent containers now
authenticate as the `guilhem-bot` GitHub App instead.

Gardian fronts these: with `BAO_ADDR=http://openbao:8200` set (it is, in values.yaml),
`gardian-server` selects its `OpenBaoBackend` and resolves e.g. `occitan/anthropic` →
`secret/occitan/anthropic` field `value`. Verify:

```bash
GPOD=$(kubectl get pod -n occitan-system -l app.kubernetes.io/name=gardian -o name | head -1)
kubectl exec -n occitan-system "$GPOD" -- sh -c \
  'printf "header = \"X-Vault-Token: %s\"\n" "$BAO_TOKEN" | curl -s -K - http://openbao:8200/v1/secret/data/occitan/anthropic' \
  | python3 -c "import sys,json;print('len', len(json.load(sys.stdin)['data']['data']['value']))"
```

**Re-seeding after a cluster rebuild**: run `init-openbao.sh` first (to repopulate the
k8s secret), then `seed-secret.sh` for each secret.

---

## Step 5 — Verify the stack

All six occitan-system services should report `1/1 Running`:

```bash
kubectl get pods -n occitan-system   # gardian, farga, amassada, charradissa, synapse, element, postgres
kubectl get pods -n agents           # dispatcher (+ guilhem once enabled)
```

The four Rust services (gardian, farga, amassada, charradissa) expose `GET /health`;
readiness probes use `httpGet /health`. Confirm a service is up:
```bash
kubectl port-forward svc/farga -n occitan-system 7500:7500 &
curl -sf http://localhost:7500/health && echo "farga healthy"
```

Check Matrix (this is the real end-to-end signal that Synapse + Postgres are healthy):
```bash
kubectl port-forward svc/synapse -n occitan-system 8008:8008 &
curl http://localhost:8008/_matrix/client/versions
```

---

## Step 6 — Talk to Guilhem

```bash
# Start an interactive session (no project context)
caissa spawn guilhem

# Start with Occitan project context from Farga
caissa spawn guilhem --project occitan --session dev-$(date +%Y%m%d)
```

This drops you into a Claude Code session where Guilhem has:
- His identity from `~/.claude/CLAUDE.md` (baked into the image)
- Current Occitan project context from Farga in `/workspace/CLAUDE.md`

Type normally. Guilhem knows the Occitan stack's trajectory and will situate your conversation in it.

---

## Step 7 — Deploy Argo Workflows

Apply the build templates and chronicle schedule:

```bash
kubectl apply -f deploy/workflows/build-templates.yaml
kubectl apply -f deploy/workflows/chronicle-cron.yaml
```

Create the registry credentials secret (needed for image builds):

```bash
kubectl create secret generic registry-creds \
  --from-file=config.json=$HOME/.docker/config.json \
  -n argo
```

Create an ArgoCD CI token for pipeline-triggered syncs:

```bash
# bash only. The token goes to kubectl as a file descriptor (no world-readable /tmp file, nothing in a command line);
# (`pipefail` makes an argocd failure fail the Secret instead of creating an empty one; check `kubectl get secret argocd-ci-token -n argo -o jsonpath='{.data.token}'` is non-empty.)
# `tr -d '\n'` keeps it newline-free: the pipeline passes it to the argocd CLI as the env var ARGOCD_AUTH_TOKEN (not `--auth-token`,
# which would put it in the container's command line).
kubectl create secret generic argocd-ci-token \
  --from-file=token=<(set -o pipefail; argocd account generate-token --account admin | tr -d '\n') \
  -n argo
```

Trigger a manual build of all services (first time only):

```bash
argo submit deploy/workflows/ci-pipeline.yaml -n argo -p service=gardian -p registry=ghcr.io/miegjorn --wait
argo submit deploy/workflows/ci-pipeline.yaml -n argo -p service=farga   -p registry=ghcr.io/miegjorn --wait
argo submit deploy/workflows/ci-pipeline.yaml -n argo -p service=amassada -p registry=ghcr.io/miegjorn --wait
argo submit deploy/workflows/ci-pipeline.yaml -n argo -p service=charradissa -p registry=ghcr.io/miegjorn --wait
```

Build and push the Guilhem agent image, then load it into kind:

```bash
caissa build guilhem
caissa push guilhem --registry ghcr.io/miegjorn
# or load directly into kind (no registry needed for local):
kind load docker-image caissa-sandbox:guilhem --name occitan
```

## Step 8 — Verify Guilhem is alive

```bash
kubectl get deployment guilhem -n agents
kubectl logs -n agents deployment/guilhem -f
```

Guilhem's pod runs `caissa listen` — a lightweight HTTP server on port 8080 with the
following routes:

- `POST /turn` — single-shot turn endpoint; Amassada assembles context and calls this.
- `POST /trigger/chronicle` — one-shot chronicle trigger (Argo Workflows / cron); runs a
  non-interactive Claude Code session and posts the result to Farga. Token cost is zero
  when idle. Uses `claude-haiku-4-5-20251001` by default; override with `chronicle_model`
  in `caissa.toml` or `CHRONICLE_MODEL` env.
- `POST /trigger/sre-alert` — CronWorkflow-triggered (every 30 min); fetches watchdog
  signals from Farga and posts a Matrix alert if any are found.
- `POST /trigger/backlog-review` — CronWorkflow-triggered (weekly); synthesizes open
  GitHub issues across miegjorn repos and writes a review to Farga.
- `POST /trigger/dream` — CronJob-triggered (daily 03:00 UTC); three-phase nightly
  consolidation: gather Farga signals + GitHub state across all repos, synthesize
  improvement opportunities, create GitHub issues for actionable gaps, write a
  `source: dream` signal to Farga. Uses `dream_model` (default `claude-sonnet-4-6`);
  configure via `dream.schedule`/`dream.model`/`dream.matrixRoomId` in Helm values.
- `POST /matrix/reply` — NOT one-shot; see "Guilhem in Matrix rooms" below for its
  persistent-session model.
- `GET /health` — liveness probe.

Trigger a manual chronicle run:

```bash
kubectl exec -n argo -it $(kubectl get pod -n argo -l workflows.argoproj.io/workflow -o name | head -1) -- \
  curl -X POST http://guilhem.agents.svc.cluster.local:8080/trigger/chronicle \
    -H 'Content-Type: application/json' \
    -d '{"reason":"first chronicle run"}'

# or from your Mac after port-forward:
kubectl port-forward svc/guilhem -n agents 8080:8080
curl -X POST http://localhost:8080/trigger/chronicle \
  -H 'Content-Type: application/json' \
  -d '{"reason":"manual test"}'
```

The listener returns `202` immediately and runs Claude in the background; watch
`kubectl logs -n agents deployment/guilhem` for `chronicle run complete`. The output is
posted to Farga as a signal — confirm with
`curl http://farga.occitan-system.svc.cluster.local:7500/signals/recent?project=occitan`.
The scheduled CronWorkflow fires every 6 hours automatically.

Chronicle runs attach the Farga MCP server (`farga_mcp_url`) so Claude reads live stack
state via tools instead of shelling out. Claude's output is then posted to Farga as a
signal by `caissa`.

**Guilhem in Matrix rooms:** Charradissa is the Matrix transport layer; it forwards every
message to Guilhem's `POST /matrix/reply` endpoint. Each room gets one persistent
`agent-sidecar.js` process (Node.js, `Caissa/sandbox/agent-sidecar.js`, using the Claude
Agent SDK's `query()`), spawned on that room's first message and reused for every
message after — giving real conversational continuity, not a flattened restatement of
history. Every session gets the full Farga + dispatcher MCP/tool set (`Bash`, `Edit`,
`Write`, plus `mcp__farga__*` and `mcp__dispatcher__*`) unconditionally at spawn, so `gh`,
`glab`, and `git` are available from the first message in any room. A room idle past 30
minutes has its sidecar killed and its session entry reaped; a crashed sidecar is detected
on the next message and respawned transparently. Sessions are in-memory only — a pod
restart drops all live Matrix sessions (acceptable: conversational state resetting is a
reasonable trade, not data loss — Guilhem's actual memory lives in Farga). Set `GUILHEM_URL`
in the Charradissa env (defaults to `http://guilhem.agents.svc.cluster.local:8080`) and
`matrix_model` in `caissa.toml` (defaults to `claude-sonnet-4-6`).

Skills (Superpowers) are NOT yet available in Matrix sessions — the agent image doesn't
bake them in (a CI runner has no local Superpowers install to copy from at build time;
this is a deferred decision, not a bug). Every session's `skills` list is hardcoded empty
regardless of what a persona's YAML `skills:` field says.

Trigger a manual Matrix reply test:

```bash
kubectl exec -n agents deployment/guilhem -- \
  curl -s -X POST http://localhost:8080/matrix/reply \
    -H 'Content-Type: application/json' \
    -d '{"room_id":"!test:occitane.guilhem","sender":"@pierre-luc:occitane.guilhem","content":"hello guilhem","history":[]}'
```

### The Handoff Bridge — mechanical dispatch from #coordination

A message to `POST /matrix/reply` whose content matches `@guilhem handoff …` is
intercepted **before** the conversational flow: it spawns no sidecar and consumes no
conversational context — it is a mechanical dispatch. The wire format is:

```text
@guilhem handoff domain:<X> facet:<Y> task:"<description>"
```

Optional fields: `context_ref:<farga_project>`, `farga_project:<id>`,
`allowed_tools:<tool1,tool2>`. Valid domains are `farga | gardian | amassada |
charradissa | cor | caissa | fondament | occitan`; valid facets are `architect |
developer | qa | infra | db | security`. An unknown domain/facet, an empty task, or a
missing required field is rejected with an explanatory Matrix message and nothing is
dispatched.

On a valid order Guilhem, in sequence:

1. derives a unique, traceable `session_id` (`handoff-<domain>-<facet>-<short-uuid>`),
2. writes a Farga **traceability signal** under that session's project *before* dispatch
   (`{session_id, parent_room, task, dispatched_to, triggered_by, timestamp}`, source
   `guilhem-handoff-trace`) — so the parent context survives even a failed dispatch,
3. calls the dispatcher's `invoke_agent` over JSON-RPC (`dispatcher_mcp_url`),
4. replies immediately `Dispatch lancé — job_id: <id>, session: <id>`,
5. polls `get_agent_result` with geometric backoff (5s→60s) up to a 10-minute timeout in a
   detached task, then posts exactly one terminal message to the room:
   - **completed** → a ≤500-char result summary plus a Farga link
     (`<farga_url>/signals/recent?project=<session_id>`),
   - **failed** → the reason plus the `get_agent_result` resumption command, and a Farga
     error signal (`{job_id, session_id, reason, timestamp}`, source `guilhem-handoff-error`),
   - **timeout** → `Job <id> timeout — reprise: mcp__dispatcher__get_agent_result job_id:<id>`,
     and the same error signal.

No handoff terminates silently — every outcome (rejection, dispatch failure, success,
timeout) produces a Matrix message. Out-of-band result/timeout/error posts use the Synapse
admin API (`SYNAPSE_URL` + `SYNAPSE_ADMIN_TOKEN`), the same path as the SRE/backlog/dream
posts. Try one:

```bash
kubectl exec -n agents deployment/guilhem -- \
  curl -s -X POST http://localhost:8080/matrix/reply \
    -H 'Content-Type: application/json' \
    -d '{"room_id":"!coord:occitane.guilhem","sender":"@pierre-luc:occitane.guilhem","content":"@guilhem handoff domain:gardian facet:developer task:\"add a smoke test for two-hop resolution\""}'
```

### Guilhem's GitHub / GitLab access

The agent image ships `git`, `gh`, and `glab`. GitLab still uses a static token
(`occitan/gitlab`, seeded above) — GitHub does not.

Every agent container (Guilhem + the 8 component agents) authenticates to GitHub as a
registered GitHub App (`guilhem-bot`), not a personal access token. This exists so
CODEOWNERS/branch-protection review requirements can't be satisfied by the same identity
that opened the PR — see `Occitan/docs/superpowers/specs/2026-07-01-guilhem-github-app-identity-design.md`
for the full rationale (PR #49 in this repo got stuck `REVIEW_REQUIRED` under the old
shared-PAT model, which is what motivated this).

**One-time setup** (see the design spec for the full GitHub UI walkthrough):
1. Register the GitHub App on the `miegjorn` org, generate a private key, install it on
   all 9 repos.
2. Seed its credentials into OpenBao:
   ```bash
   echo -n "$APP_ID"             | scripts/seed-secret.sh occitan/github-app-id
   echo -n "$INSTALLATION_ID"    | scripts/seed-secret.sh occitan/github-app-installation-id
   cat "$PRIVATE_KEY_PEM_FILE"   | scripts/seed-secret.sh occitan/github-app-private-key
   ```

**How it works at runtime:** the `fetch-tokens` initContainer pulls those three raw values
into `/creds/` (no token minted yet). The listener wrapper then sources
`sandbox/mint-github-token.sh` and calls `mint_installation_token`, which JWT-signs a
request with the App's private key and exchanges it for a 1-hour installation token,
written into `/creds/tokens.env` and `/creds/.git-credentials`. Guilhem's long-running
listener re-mints every 45 minutes via a backgrounded loop; each `claude` subprocess it
spawns re-reads the token file fresh at spawn time (`github_token_envs()` in
`caissa-cli/src/commands/listen.rs`) rather than relying on inherited environment, since a
long-lived process's own env doesn't pick up a file rewritten after it started. Dispatched
task Jobs and the `ingest` CronJob mint once at startup (they're short-lived, no refresh
needed).

Verify:

```bash
GP=$(kubectl get pod -n agents -l app=guilhem -o name | head -1)
kubectl exec -n agents "$GP" -c guilhem -- sh -lc '. /creds/tokens.env; printf "header = \"Authorization: token %s\"\n" "$GITHUB_TOKEN" | curl -s -K - -H "Accept: application/vnd.github+json" https://api.github.com/installation/repositories | python3 -c "import sys,json;print(json.load(sys.stdin)[\"total_count\"])"'
# → 9 (one per installed repo)
kubectl exec -n agents "$GP" -c guilhem -- sh -lc '. /creds/tokens.env; glab api user | python3 -c "import sys,json;print(json.load(sys.stdin)[\"username\"])"'
```

Note: GitHub Apps don't have a `/user` endpoint the way personal accounts do, so
`gh api user` won't work for verifying identity — use `/installation/repositories` instead,
or check a PR's author on github.com (should show `guilhem-bot[bot]`, not `bedardpl`).

> To rotate the GitLab token: `echo -n "$NEW" | scripts/seed-secret.sh occitan/gitlab --restart agents/guilhem`.
> Note: the classic GitLab PAT zshrc var is named `GITLAN_PAT_CLASSIC_TOKEN` (typo: GITLAN not GITLAB).
> To rotate the GitHub App's private key: generate a new one in the App's settings, then
> `echo -n "$NEW_KEY_PEM" | scripts/seed-secret.sh occitan/github-app-private-key --restart agents/guilhem`,
> then also restart the 8 component agents: `kubectl get deployments -n agents -l
> argocd.argoproj.io/instance=component-agents -o name | xargs -I{} kubectl rollout restart
> -n agents {}`. This matters because the `fetch-tokens` initContainer only fetches from
> OpenBao once at pod start and caches the key to `/creds/github-app-private-key.pem`;
> minting reads that cached file, not OpenBao directly, so every agent pod needs a restart
> for a rotated key to take effect. Revoke the old key in the App's settings only after every
> pod has picked up the new one.

---

## Generation rotation

When a new generation replaces Guilhem, the process is:

1. Write the new agent definition in `Fondament/definitions/fondament/<name>.yaml`
2. `caissa build <name>`
3. `caissa push <name>`
4. Update the `agents` Helm chart to point to `caissa-sandbox:<name>`
5. ArgoCD rolls out the new generation pod
6. Stand up a new kind cluster with `server_name: occitane.<name>` for full generation separation
7. Configure Matrix federation between `occitane.guilhem` and `occitane.<name>`

The old generation (`occitane.guilhem`) stays running and reachable for historical room access.

---

## Matrix appservice (charradissa)

Charradissa joins Matrix as an **application service** (the orchestrator bot). The
appservice is fully wired: charradissa runs at `1/1`, the `@charradissa` and `@claude`
users exist in Matrix, and the appservice registration lives in Synapse's `/data`
directory.

The registration YAML format (for reference or re-provisioning):

```yaml
# charradissa-registration.yaml
id: charradissa
url: http://charradissa:8448
as_token: <random>
hs_token: <random>
sender_localpart: charradissa
namespaces:
  users:   [{ exclusive: true, regex: "@charradissa:.*" }]
  aliases: []
  rooms:   []
```

The `as_token` value must match the `charradissa` k8s secret (`as-token` key) in
`occitan-system`. To rotate it:

1. Update the k8s secret (bash; read the new token without echoing it or putting it in a command line):
   `read -rs NEW_AS_TOKEN; kubectl create secret generic charradissa -n occitan-system --from-file=as-token=<(printf '%s' "$NEW_AS_TOKEN") --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -; unset NEW_AS_TOKEN`
   (Secrets created before this change keep the OLD value in their `kubectl.kubernetes.io/last-applied-configuration` annotation, which
   `kubectl get secret -o yaml` shows and server-side apply does not remove. One time per Secret, drop it:
   `kubectl annotate secret <name> -n <ns> kubectl.kubernetes.io/last-applied-configuration-`; for `openbao` in `occitan-system` and `agents`,
   `ghcr-creds`, `charradissa`, `anthropic`, `xai`, `argocd-ci-token`.)
2. Update the registration file in Synapse's `/data` and restart Synapse.
3. Restart charradissa: `kubectl rollout restart deploy/charradissa -n occitan-system`

---

## Troubleshooting

**CoreDNS not resolving `occitane.guilhem` inside the cluster**
```bash
kubectl rollout restart deployment/coredns -n kube-system
kubectl run -it --rm dns-test --image=busybox --restart=Never -- nslookup occitane.guilhem
```

**MetalLB IP pool conflict**
Check your docker bridge subnet:
```bash
docker network inspect kind | grep Subnet
```
Adjust `deploy/kind/metallb-pool.yaml` to match your subnet's `.200–.250` range.

**`caissa spawn guilhem` says image not found**
You need to build the image first: `caissa build guilhem`

**ArgoCD out of sync**
```bash
argocd app sync occitan
```

**CI job fails pulling a cross-repo ghcr.io package with `denied`, even though `docker login` "Succeeded"**
This org's GitHub plan does not support org-level Actions secrets on private repos, so a
secret created at `https://github.com/organizations/miegjorn/settings/secrets/actions` is
silently ignored by private repos — each private repo needs its own **repo-level** secret
of the same name (`Settings > Secrets and variables > Actions` on the repo itself), which
takes precedence anyway when both exist. `MIEGJORN_CI_TOKEN` must be set per-repo (Fondament,
Amassada, Charradissa, Farga, Gardian) with the classic GHCR PAT (`read:packages` +
`write:packages`), not a fine-grained PAT — fine-grained tokens cannot read packages
published by a different repo in the org. Update all of them in one pass:
```bash
for repo in Fondament Amassada Charradissa Farga Gardian; do
  printf '%s' "$bao" | gh secret set MIEGJORN_CI_TOKEN --repo miegjorn/$repo
done
```
`docker login` succeeding is not proof the token works — ghcr.io only checks package-read
authorization at pull time, per repository scope.
