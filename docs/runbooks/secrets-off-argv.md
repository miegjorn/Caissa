# Keeping secrets out of command lines

Tracking: Caissa#91, #116, #122, #125. A secret on a command line is visible in `ps` and `/proc/<pid>/cmdline`, in shell history, and
in execve auditing (the Secret body reaches the API server either way). The rule in this repo: **secrets travel on stdin, in a file
descriptor (`<(printf ...)`) or in the environment, never as an argument.** The scripts are bash-only because of `<(...)`.

`scripts/helm-check.sh` (step "no secret-in-argv patterns") fails on `--from-literal`, `--password`, `--docker-password`, `-hmac KEY` and
shell tracing (`set -x`) anywhere under `scripts/`, `docs/`, `deploy/` and `.github/`, and checks the OpenBao entrypoint separately.

## One-time cleanup for Secrets applied before this change
Applying with client-side `kubectl apply` stored the whole Secret (including root token, unseal key, PAT) in the
`kubectl.kubernetes.io/last-applied-configuration` annotation, which `kubectl get secret -o yaml` shows. Server-side apply does not
remove an existing annotation. Remove it once per Secret (names only; do not print values):

```bash
for spec in openbao:occitan-system openbao:agents ghcr-creds:occitan-system ghcr-creds:agents charradissa:occitan-system \
            anthropic:occitan-system anthropic:agents xai:occitan-system xai:agents argocd-ci-token:argo; do
  kubectl annotate secret "${spec%%:*}" -n "${spec##*:}" kubectl.kubernetes.io/last-applied-configuration- 2>&1 | sed 's/^/  /'
done
```
(A "not found" line for a Secret that does not exist on your cluster is fine.)

## Writing new scripts
- kubectl: `--from-file=key=<(printf '%s' "$VALUE")`, applied with `kubectl apply --server-side --force-conflicts`.
- `bao`/`kubectl exec`: send the token as the first stdin line and `IFS= read -r BAO_TOKEN` inside (see `setup-gardian-token-store.sh`).
- curl: put the URL and `Authorization` header in a config on stdin (`curl -K -`) and the body in `--data-binary @<(...)`
  (see `api()` in `scripts/matrix-reset.sh`).
- argocd: no `--password`; log in interactively, and register repositories with a labelled Secret (docs/install.md).
