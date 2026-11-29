# Farga optimizer agent token (Caissa#151)

`fargaOptimizer.enabled` (**off by default**) adds a CronJob that keeps Secret `farga-optimizer-token` (key `token`) in
`occitan-system` filled with a fresh Gardian **agent token** for `occitan/farga-optimizer`. Farga mounts the Secret as a
directory at `/run/secrets/farga-optimizer` and re-reads `FARGA_GARDIAN_TOKEN_FILE` before every resolve.

## How it works
- `caissa mint-token --mode agent-token` (every 30 minutes, `concurrencyPolicy: Forbid`, `activeDeadlineSeconds: 600`):
  `/auth`, then `/tokens`, then it writes only the agent token plus two annotations (`occitan.miegjorn.io/refreshed-at`,
  unix seconds, and `occitan.miegjorn.io/root-token-id`, a non-secret id).
- Agent tokens last 60 minutes, so **one missed run is absorbed, two are not**. Alarm on `refreshed-at` older than ~75 minutes.
- The run does **not** revoke its own root after a successful write (revoking cascades to the agent token it just wrote).
  It revokes the **previous** run's root instead, which cascades to the previous agent token. On any failure it revokes
  its own root, so a run that handed over nothing leaves nothing live.
- Its own ServiceAccount and Role: get/patch pinned to `farga-optimizer-token`, plus namespace-wide `create` (Kubernetes cannot
  restrict `create` by name). The Secret is created and updated by the minter and is **not rendered by the chart**, so ArgoCD
  neither owns nor self-heals it. Do not add it to the chart.
- The Farga volume is `optional: true`, so Farga starts before the first mint. It is a directory mount with no `subPath`
  (a `subPath` mount never updates).

## Before enabling (all three)
1. Gardian's per-address policy for `occitan/farga-optimizer` (Gardian#37). Without it the mint is rejected.
2. **A persistent Gardian token store (Caissa#77).** Gardian's store is in-memory by default, so every Gardian restart invalidates
   the token until the next run (up to 30 minutes).
3. A caissa image that has `--mode agent-token` (`fargaWriteToken.imageTag`, pinned by CI after Caissa#161 merges). Also set
   `fargaWriteToken.enabled` and `gardian.adminSecrets.enabled` (the chart fails closed otherwise).

## Known behaviour
- **Stale-file window.** Run N+1 revokes run N's root, so run N's token dies, while a pod's Secret volume refreshes only after
  about a minute. If Farga resolves in that window with the stale file it gets a 401, re-reads the same file and fails that
  sweep. It retries on the next sweep. Rare because sweeps are infrequent; if it matters, keep two root ids and reap the one
  from two runs ago (a code change).
- At most one older root plus its agent token can linger after a failed reap (a warning in the minter's log).
- `fargaOptimizer.prMode` is `off` by default (`dry-run` is the other value); Farga reads it as `OPTIMIZER_PR_MODE`.

## Enable
Set `fargaOptimizer.enabled: true` (with the prerequisites), sync, then `kubectl create job -n occitan-system
--from=cronjob/farga-optimizer-token-minter mint-now`. Check the Secret's `refreshed-at` annotation and Farga's resolve.
Roll back with `fargaOptimizer.enabled: false`; the Secret stays and its token expires within the hour.
