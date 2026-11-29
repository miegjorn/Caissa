#!/usr/bin/env bash
# Offline test (#91): seed-secret.sh, init-openbao.sh and refresh-ghcr-creds.sh must never put the OpenBao token,
# the unseal key, the seeded value or the GHCR PAT in a command line. A stub kubectl records every argv and stdin.
# Proves plumbing only: it cannot show what a real kubectl/bao does.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
export FAKE_TOKEN="s.TESTTOKEN0123456789abcdef" FAKE_UNSEAL="TESTUNSEAL0123456789abcdef" FAKE_PAT="ghp_TESTPAT0123456789abcdef" FAKE_VALUE="TESTVALUE0123456789abcdef"
export LOG="$tmp/argv.log" STDIN_LOG="$tmp/stdin.log"
cat > "$tmp/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LOG"
case "$1" in
  get)
    case "$2" in
      pod) echo pod/openbao-0 ;;
      secret) printf '%s' "$FAKE_TOKEN" | base64 | tr -d '\n' ;;
    esac ;;
  exec)
    all="$*"
    if [[ "$all" == *"/.unseal-key"* ]]; then printf '%s' "$FAKE_UNSEAL"
    elif [[ "$all" == *"/.root-token"* ]]; then printf '%s' "$FAKE_TOKEN"
    else
      [[ "$all" == *" -i "* ]] && cat >> "$STDIN_LOG"
      [[ "$all" == *"kv get"* ]] && printf '%s' "$FAKE_PAT"
    fi ;;
  create) echo "kind: Secret" ;;
  apply) cat > /dev/null ;;
esac
exit 0
STUB
chmod +x "$tmp/bin/kubectl"; export PATH="$tmp/bin:$PATH"
fail=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fail=1; }
no_secret_in_argv() { # <label>
  for v in "$FAKE_TOKEN" "$FAKE_UNSEAL" "$FAKE_PAT" "$FAKE_VALUE"; do
    if grep -qF -- "$v" "$LOG"; then bad "$1: a secret value appears in a kubectl command line"; return; fi
    # also the base64 form a --docker-password / auth field would carry
    if grep -qF -- "$(printf '%s' "$v" | base64 | tr -d '\n')" "$LOG"; then bad "$1: a base64 secret appears in a command line"; return; fi
  done
  ok "$1: no secret in any kubectl command line"
}

: > "$LOG"; : > "$STDIN_LOG"
printf '%s' "$FAKE_VALUE" | "$here/seed-secret.sh" occitan/test >/dev/null
no_secret_in_argv seed-secret
grep -qxF "$FAKE_TOKEN" "$STDIN_LOG" && ok "seed-secret: token travels on stdin" || bad "seed-secret: token not on stdin"
grep -qF "$FAKE_VALUE" "$STDIN_LOG" && ok "seed-secret: value travels on stdin" || bad "seed-secret: value not on stdin"

: > "$LOG"; : > "$STDIN_LOG"
"$here/init-openbao.sh" >/dev/null 2>&1 || true
no_secret_in_argv init-openbao
grep -qxF "$FAKE_TOKEN" "$STDIN_LOG" && ok "init-openbao: token travels on stdin" || bad "init-openbao: token not on stdin"

: > "$LOG"; : > "$STDIN_LOG"
"$here/refresh-ghcr-creds.sh" >/dev/null 2>&1 || true
no_secret_in_argv refresh-ghcr-creds
grep -q -- '--docker-password' "$LOG" && bad "refresh-ghcr-creds: still uses --docker-password" || ok "refresh-ghcr-creds: no --docker-password"

[[ $fail -eq 0 ]] && echo "tokens-off-argv test: all good" || { echo "tokens-off-argv test: FAILED"; exit 1; }
