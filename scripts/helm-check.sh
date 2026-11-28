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

step "minio images must be pinned (never :latest or untagged); the official images are gone (Caissa#96)"
mi="$(helm template ci deploy/charts/minio | grep -oE 'image: "?[^" ]+' | sed -E 's/image: "?//' | sort -u || true)"
pin_fail=0
while IFS= read -r img; do
  [ -z "$img" ] && continue
  if grep -q '@sha256:[0-9a-f]\{16,\}' <<<"$img"; then continue; fi          # digest pin
  if grep -qE ':[A-Za-z0-9._-]+$' <<<"${img##*/}" && ! grep -qE ':latest$' <<<"$img"; then continue; fi   # explicit non-latest tag
  echo "FAIL: minio chart renders an unpinned image '$img'" >&2; pin_fail=1
done <<<"$mi"
if [ "$pin_fail" -eq 0 ]; then echo "ok: every rendered minio image is pinned"; else fail=1; fi

step "no secret material is printed (chart shell blocks and scripts)"
leak=0
# chart templates must not echo the OpenBao init/unseal/root variables
if grep -nE 'echo[^|>#]*\$\{?(ROOT|UNSEAL|INIT)\}?([^A-Za-z_]|$)' deploy/charts/*/templates/*.yaml | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'; then
  echo "FAIL: a chart template echoes OpenBao init/unseal/root material (above)" >&2; leak=1; fi
# scripts must not print any slice of a value (the \${VAR:0:N} prefix pattern)
if grep -nE '\$\{[A-Za-z_]+:0:[0-9]+\}' scripts/*.sh | grep -v 'helm-check.sh'; then
  echo "FAIL: a script prints a prefix of a value (above)" >&2; leak=1; fi
if [ "$leak" -eq 0 ]; then echo "ok: no secret printing found"; else fail=1; fi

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
