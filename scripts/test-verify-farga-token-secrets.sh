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
  "get jobs -n "*"-o jsonpath"*) printf 'mint-now succeeded=%s failed=\n' "${FAKE_SUCCEEDED:-1}" ;;
  "get jobs -n "*"-o name") echo job.batch/mint-now ;;
  "logs "*) printf '[mint-token] Secret agents/farga-write-token: Created\n[mint-token] Secret nervi/farga-write-token: Created\nsome other line\n' ;;
  *) echo "unexpected kubectl: $args" >&2; exit 99 ;;
esac
STUB
chmod +x "$T/bin/kubectl"; export T PATH="$T/bin:$PATH"
secret() { # <ns> <token> [managed-by] [extra-data-json]
  printf '{"metadata":{"labels":{"app.kubernetes.io/managed-by":"%s"}},"data":{"token":"%s"%s}}' "${3:-caissa-mint-token}" "$(b64 "$2")" "${4:-}" > "$T/secret.$1"
}
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
run() { rc=0; scripts/verify-farga-token-secrets.sh "$@" >"$T/out" 2>&1 || rc=$?; }
leaks() { grep -qF "SENTINEL" "$T/out" && return 0; for s in "$SENT" "$OTHER"; do h="$(printf '%s' "$s" | sha256sum | cut -c1-8)"; grep -q "$h" "$T/out" && return 0; done; return 1; }

for ns in agents occitan-system nervi; do secret "$ns" "$SENT"; done
run
[ "$rc" -eq 0 ] && ok "all three namespaces correct: exit 0" || { bad "expected exit 0, got $rc"; cat "$T/out" >&2; }
grep -q "every namespace holds the SAME token" "$T/out" && ok "reports that all namespaces hold the same token" || bad "same-token check missing"
leaks && bad "a secret value or hash prefix LEAKED into the output" || ok "no secret value or hash appears in the output"
grep -q "token_len=${#SENT}" "$T/out" && ok "reports the token length, not the value" || bad "length not reported"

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
