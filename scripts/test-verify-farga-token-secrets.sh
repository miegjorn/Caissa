#!/usr/bin/env bash
# Offline test of scripts/verify-farga-token-secrets.sh with a stub kubectl. Plants a SENTINEL secret value and proves it
# (and any hash of it) never appears in the output, and that each failure mode is reported.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
SENT="SENTINEL-farga-token-do-not-print-0123456789abcdef"; OTHER="SENTINEL-other-token-do-not-print-fedcba9876543210"
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args="$*"
case "$args" in
  "version "*) exit 0 ;;
  "get secret farga-write-token -n "*) ns="${args##* -n }"; ns="${ns%% *}"; f="$T/secret.$ns"; [ -f "$f" ] && cat "$f" || exit 1 ;;
  "get cronjob farga-token-minter "*) [ "${FAKE_NO_CRONJOB:-0}" = 1 ] && exit 1 || exit 0 ;;
  "get pods -n "*"-o json") ns="${args#get pods -n }"; ns="${ns%% *}"; f="$T/pods.$ns"; [ -f "$f" ] && cat "$f" || echo '{"items":[]}' ;;
  "get jobs -n "*"-o jsonpath"*) printf 'mint-now succeeded=%s failed=\n' "${FAKE_SUCCEEDED:-1}" ;;
  "get jobs -n "*"-o name") echo job.batch/mint-now ;;
  "logs "*) printf '[mint-token] Secret agents/farga-write-token: Created\n[mint-token] Secret nervi/farga-write-token: Created\nsome other line\n' ;;
  *) echo "unexpected kubectl: $args" >&2; exit 99 ;;
esac
STUB
chmod +x "$T/bin/kubectl"; export T PATH="$T/bin:$PATH"
secret() { # <ns> <token> [managed-by] [extra-data-json]
  printf '{"metadata":{"creationTimestamp":"2026-11-28T10:00:00Z","labels":{"app.kubernetes.io/managed-by":"%s"}},"data":{"token":"%s"%s}}' "${3:-caissa-mint-token}" "$(b64 "$2")" "${4:-}" > "$T/secret.$1"
}
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
run() { rc=0; scripts/verify-farga-token-secrets.sh "$@" >"$T/out" 2>&1 || rc=$?; }
leaks() { grep -qF "SENTINEL" "$T/out" && return 0; for s in "$SENT" "$OTHER"; do h="$(printf '%s' "$s" | sha256sum | cut -c1-8)"; grep -q "$h" "$T/out" && return 0; done; return 1; }

pod() { # <name> <phase> <startTime> <uses-secret yes|no>
  ref='{"name":"FARGA_AUTH_TOKEN","valueFrom":{"secretKeyRef":{"name":"farga-write-token","key":"token","optional":true}}}'
  [ "$4" = no ] && ref='{"name":"OTHER","value":"'"$SENT"'"}'   # an unrelated literal env carrying the sentinel: must never be printed
  printf '{"metadata":{"name":"%s"},"status":{"phase":"%s","startTime":"%s"},"spec":{"containers":[{"name":"c","env":[%s]}]}}' "$1" "$2" "$3" "$ref"
}
for ns in agents occitan-system nervi; do secret "$ns" "$SENT"; done
run
[ "$rc" -eq 0 ] && ok "all three namespaces correct: exit 0" || { bad "expected exit 0, got $rc"; cat "$T/out" >&2; }
grep -q "every namespace holds the SAME token" "$T/out" && ok "reports that all namespaces hold the same token" || bad "same-token check missing"
leaks && bad "a secret value or hash prefix LEAKED into the output" || ok "no secret value or hash appears in the output"
grep -q "token_len=${#SENT}" "$T/out" && ok "reports the token length, not the value" || bad "length not reported"

# pods: stale (started before the Secret at 10:00), fresh, a pod that does not use the Secret, a finished pod
printf '{"items":[%s,%s,%s,%s]}' "$(pod guilhem-old Running 2026-11-28T09:00:00Z yes)" "$(pod guilhem-new Running 2026-11-28T11:00:00Z yes)" \
  "$(pod unrelated Running 2026-11-28T09:00:00Z no)" "$(pod done-job Succeeded 2026-11-28T09:00:00Z yes)" > "$T/pods.agents"
run
grep -q "STALE guilhem-old" "$T/out" && ok "a pod that started before the Secret was written is reported STALE" || bad "stale pod not reported"
grep -q "fresh guilhem-new" "$T/out" && ok "a pod that started after is reported fresh" || bad "fresh pod not reported"
grep -q "unrelated\|done-job" "$T/out" && bad "a pod that does not use the Secret (or has finished) was listed" || ok "pods that do not use the Secret, or have finished, are ignored"
grep -q "WARN: 1 pod" "$T/out" && ok "stale pods produce a restart warning" || bad "no warning"
[ "$rc" -eq 0 ] && ok "stale pods are a warning by default (exit 0)" || bad "default run failed on a warning (rc=$rc)"
leaks && bad "LEAK: a literal env value from a pod spec was printed" || ok "no value from pod specs is printed"
run --strict; [ "$rc" -eq 1 ] && ok "--strict makes a stale pod a failure" || bad "--strict did not fail (rc=$rc)"
rm -f "$T/pods.agents"

secret nervi "$OTHER"; run
{ [ "$rc" -eq 1 ] && grep -q "different tokens" "$T/out"; } && ok "different tokens across namespaces: exit 1" || bad "mismatch not detected (rc=$rc)"
leaks && bad "LEAK when tokens differ" || ok "still no leak when tokens differ"

secret nervi "$SENT"; secret agents "short"; run
{ [ "$rc" -eq 1 ] && grep -q "shorter than 32" "$T/out"; } && ok "a too-short token fails" || bad "short token accepted (rc=$rc)"

secret agents "$SENT"; rm -f "$T/secret.nervi"; run
{ [ "$rc" -eq 1 ] && grep -q "nervi: Secret farga-write-token not found" "$T/out"; } && ok "a missing Secret fails" || bad "missing secret not reported (rc=$rc)"

secret nervi "$SENT" "someone-else"; run
{ [ "$rc" -eq 1 ] && grep -q "not written by the minter" "$T/out"; } && ok "a Secret not written by the minter is flagged" || bad "foreign owner not flagged (rc=$rc)"

secret nervi "$SENT"; secret agents "$SENT" caissa-mint-token ',"previous":"'"$(b64 "$OTHER")"'"'; run
{ grep -q "previous=yes" "$T/out"; } && ok "a rotation overlap (previous) is reported as present" || bad "previous not reported"
leaks && bad "LEAK of the previous value" || ok "the previous value is not printed either"

secret agents "$SENT"; FAKE_SUCCEEDED=0 run
{ [ "$rc" -eq 1 ] && grep -q "no successful minter Job" "$T/out"; } && ok "no successful minter Job fails" || bad "failed job not detected (rc=$rc)"
FAKE_SUCCEEDED=1 run --dry-run; [ "$rc" -eq 0 ] && ok "--dry-run is read-only and exits 0" || bad "dry-run"

[ "$fail" -eq 0 ] && echo "verify-farga-token-secrets test: all good" || { echo "verify-farga-token-secrets test: FAILED" >&2; exit 1; }
