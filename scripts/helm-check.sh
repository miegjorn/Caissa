#!/usr/bin/env bash
# Lint and render every Helm chart under deploy/charts, offline (no cluster, no cargo, no images).
# Used by .github/workflows/helm-check.yml and runnable locally: scripts/helm-check.sh
#
# Checks:
#   1. `helm lint` + `helm template` for every chart with default values
#   2. the occitan chart with its optional pieces enabled (authentik, the Farga write-token minter
#      together with the Gardian admin secrets it requires)
#   3. the minter's safety guard still fires: rendering it WITHOUT gardian.adminSecrets must fail
set -euo pipefail

cd "$(dirname "$0")/.."
command -v helm >/dev/null || { echo "helm not found on PATH" >&2; exit 1; }
helm version --short

fail=0
step() { printf '\n=== %s\n' "$*"; }

check_chart() { # <chart dir> [helm --set args...]
  local chart="$1"; shift
  if ! helm lint "$chart" "$@"; then echo "FAIL: helm lint $chart $*" >&2; fail=1; fi
  if ! helm template ci "$chart" "$@" >/dev/null; then echo "FAIL: helm template $chart $*" >&2; fail=1; fi
}

step "every chart, default values"
for chart in deploy/charts/*/; do
  [ -f "$chart/Chart.yaml" ] || continue
  echo "--- $chart"
  check_chart "${chart%/}"
done

step "occitan with authentik enabled"
check_chart deploy/charts/occitan --set authentik.enabled=true

step "occitan with the Farga write-token minter + Gardian admin secrets + authentik enabled"
check_chart deploy/charts/occitan \
  --set fargaWriteToken.enabled=true --set gardian.adminSecrets.enabled=true --set authentik.enabled=true

step "occitan with the Gardian OpenBao token store enabled (scoped token + renewal CronJob)"
check_chart deploy/charts/occitan --set gardian.tokenStore.enabled=true
check_chart deploy/charts/occitan --set gardian.tokenStore.enabled=true --set gardian.adminSecrets.enabled=true \
  --set fargaWriteToken.enabled=true --set authentik.enabled=true

step "minter guard: enabling the minter without gardian.adminSecrets must fail to render"
set +e
out=$(helm template ci deploy/charts/occitan --set fargaWriteToken.enabled=true 2>&1)
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  echo "FAIL: expected the render to fail, but it succeeded (guard is gone)" >&2; fail=1
elif ! grep -q "requires gardian.adminSecrets.enabled" <<<"$out"; then
  echo "FAIL: render failed, but not with the guard message:" >&2; echo "$out" | head -5 >&2; fail=1
else
  echo "ok: guard fired as expected"
fi

step "setup-gardian-token-store.sh (stubbed kubectl/bao, offline)"
if ! scripts/test-setup-gardian-token-store.sh; then echo "FAIL: setup-gardian-token-store test" >&2; fail=1; fi

if [ "$fail" -ne 0 ]; then echo; echo "helm-check: FAILED" >&2; exit 1; fi
echo; echo "helm-check: all good"
