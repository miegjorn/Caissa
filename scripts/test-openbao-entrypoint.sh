#!/usr/bin/env bash
# Offline test of the rendered OpenBao entrypoint (Caissa#91): runs the real script text against a fake `bao`/`nc` and checks that
# the unseal key arrives on stdin (never argv), that a failed unseal fails the container instead of printing "unsealed", and that
# first-run key files are created private. Proves the script logic, not OpenBao's behaviour.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin" "$T/data"
helm template ci deploy/charts/occitan | awk '/^  entrypoint.sh: \|/{f=1;next} f&&/^---/{exit} f' | sed -e 's/^    //' -e "s|/bao/data|$T/data|g" > "$T/entrypoint.sh"
[ -s "$T/entrypoint.sh" ] || { echo "FAIL: could not extract the entrypoint" >&2; exit 1; }
KEY="TESTUNSEALKEY0123456789"; ROOT="s.TESTROOT0123456789"; export T KEY ROOT
cat > "$T/bin/bao" <<'STUB'
#!/bin/sh
echo "bao $*" >> "$T/argv.log"
case "$1" in
  server) sleep 1; touch "$T/server.done"; exit 0 ;;
  status) exit "${FAKE_STATUS:-2}" ;;
  operator) printf 'Unseal Key 1: %s\nInitial Root Token: %s\n' "$KEY" "$ROOT" ;;
  write) in="$(cat)"; echo "$in" >> "$T/stdin.log"; [ "${FAKE_UNSEAL_FAIL:-0}" = 1 ] && exit 2; [ -n "$in" ] || exit 2 ;;
esac
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin/nc"; chmod +x "$T/bin/bao" "$T/bin/nc"; export PATH="$T/bin:$PATH"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
reset() { rm -f "$T/data"/.* "$T"/*.log "$T/server.done" 2>/dev/null || true; : > "$T/argv.log"; : > "$T/stdin.log"; }

reset; printf '%s' "$KEY" > "$T/data/.unseal-key"
sh "$T/entrypoint.sh" >"$T/out" 2>&1 && ok "restart with a stored key: exit 0" || bad "restart path failed: $(cat "$T/out")"
grep -qxF "$KEY" "$T/stdin.log" && ok "the stored key reaches 'bao write sys/unseal key=-' on stdin" || bad "key not on stdin"
grep -qF "$KEY" "$T/argv.log" "$T/out" && bad "the key appears in a command line or the output" || ok "the key is in no command line and not in the output"
[ -e "$T/server.done" ] && ok "the entrypoint waits for the server (it does not exit before it)" || bad "the entrypoint exited without waiting for the server"
grep -q '^bao write sys/unseal key=-$' "$T/argv.log" && grep -q '\[openbao\] unsealed' "$T/out" && ok "reports unsealed only after a successful write" || bad "unseal path output"

reset; printf '%s' "$KEY" > "$T/data/.unseal-key"
FAKE_UNSEAL_FAIL=1 sh "$T/entrypoint.sh" >"$T/out" 2>&1 && bad "a failed unseal exited 0" || { grep -q 'unseal failed' "$T/out" && ! grep -q '\] unsealed' "$T/out" && ok "a failed unseal exits non-zero, says so, and never prints 'unsealed'"; } || bad "failed-unseal handling: $(cat "$T/out")"
grep -qF "$KEY" "$T/out" && bad "the key appears in the failure output" || ok "a failed unseal does not print the key"
reset; : > "$T/data/.unseal-key"
sh "$T/entrypoint.sh" >"$T/out" 2>&1 && bad "an empty key was treated as unsealed" || ok "an empty stored key fails the container instead of leaving a sealed pod"

reset
FAKE_UNSEAL_FAIL=1 sh "$T/entrypoint.sh" >"$T/out" 2>&1 && bad "a failed first-run unseal exited 0" || { grep -q 'unseal failed after init' "$T/out" && ! grep -q "$KEY" "$T/out" && ok "a failed first-run unseal exits non-zero without printing the key"; } || bad "first-run failed-unseal handling: $(cat "$T/out")"
reset
( umask 022; sh "$T/entrypoint.sh" >"$T/out" 2>&1 ) && ok "first run: exit 0" || bad "first run failed: $(cat "$T/out")"
[ "$(cat "$T/data/.unseal-key" 2>/dev/null)" = "$KEY" ] && [ "$(cat "$T/data/.root-token" 2>/dev/null)" = "$ROOT" ] && ok "first run stores the key and root token on the PVC" || bad "first-run key files"
[ "$(stat -c %a "$T/data/.unseal-key")" = 600 ] && [ "$(stat -c %a "$T/data/.root-token")" = 600 ] && ok "key files are mode 600" || bad "key file modes: $(stat -c %a "$T/data/.unseal-key")"
grep -qxF "$KEY" "$T/stdin.log" && ok "first run unseals through stdin as well" || bad "first-run unseal not on stdin"
grep -qF "$KEY" "$T/argv.log" "$T/out" && bad "first run leaked the key" || ok "first run: the key and root token are in no command line and not in the output"
grep -qF "$ROOT" "$T/out" "$T/argv.log" && bad "root token leaked" || true

[ "$fail" -eq 0 ] && echo "openbao-entrypoint test: all good" || { echo "openbao-entrypoint test: FAILED" >&2; exit 1; }
