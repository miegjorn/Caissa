# Gardian admin secrets (`GARDIAN_ROOT_TOKEN`, `GARDIAN_API_KEY`)

Gardian's privileged endpoints need two credentials that the chart did not provide until now:

| Env var | Used by | If unset |
|---|---|---|
| `GARDIAN_ROOT_TOKEN` | `POST /tokens` requires `Authorization: Bearer $GARDIAN_ROOT_TOKEN` | `/tokens` rejects **every** request (fail closed) |
| `GARDIAN_API_KEY` | the `api_key` accepted by `POST /auth` | `/auth` returns 401 for every request |

Both are required to mint scoped agent tokens (see the Farga write-token design). The values live in
OpenBao, the source of truth, and are pulled into Gardian's pod by an initContainer (same pattern as
Guilhem's `fetch-tokens`); they are never copied into a k8s Secret and never appear in the pod spec.

The chart option is **off by default** (`gardian.adminSecrets.enabled: false`), so merging the chart
change alters nothing until you opt in.

## 1. Seed the secrets (once)

These generate a random value and store it at the paths the chart reads
(`secret/occitan/gardian-root-token`, `secret/occitan/gardian-api-key`). Run from the repo root with
`kubectl` pointed at the cluster; `scripts/seed-secret.sh` reads the value from stdin so it never lands
in argv or shell history. Do **not** use `--restart` yet.

```bash
openssl rand -hex 32 | tr -d '\n' | scripts/seed-secret.sh occitan/gardian-root-token
openssl rand -hex 32 | tr -d '\n' | scripts/seed-secret.sh occitan/gardian-api-key
```

> **`--field` pitfall.** The chart reads the field named `value`, which is `seed-secret.sh`'s default.
> Do **not** pass `--field token` (that is what the Synapse admin token path
> `secret/occitan/synapse-admin-token` uses, read with `-field=token` by Guilhem's `fetch-tokens`).
> A mismatched field makes the initContainer fail and Gardian's pod stays in `Init:Error`.

Check they exist (shows only the field names, not values):

```bash
kubectl exec -n occitan-system deploy/openbao -- sh -c \
  'BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=$(cat /bao/data/.root-token) \
   bao kv get -format=json secret/occitan/gardian-root-token | grep -c "\"value\""'
```

## 2. Enable

Set `gardian.adminSecrets.enabled: true` in the values used by the `occitan` app (commit it, let
ArgoCD sync). Gardian restarts. **Do this only after step 1**: if the secrets are missing the
initContainer fails and Gardian stays down.

Verify:

```bash
kubectl get pods -n occitan-system -l app.kubernetes.io/name=gardian          # 1/1 Running
kubectl logs -n occitan-system deploy/gardian | grep -c "GARDIAN_ROOT_TOKEN is not set"   # expect 0
```

## Rollback
Set `gardian.adminSecrets.enabled: false` and sync. Gardian goes back to the previous command and
`/tokens` rejects everything again. Nothing else depends on the secrets until the minter lands.

## Rotation
Re-seed the value and restart Gardian so it re-reads it:

```bash
openssl rand -hex 32 | tr -d '\n' | scripts/seed-secret.sh occitan/gardian-root-token --restart occitan-system/gardian
```

Gardian keeps root and agent tokens **in memory** (token persistence is tracked separately in #77), so a
restart invalidates every token it previously issued. Anything holding a Gardian agent token must
re-mint after a Gardian restart.
