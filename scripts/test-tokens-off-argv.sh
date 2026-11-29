#!/usr/bin/env bash
# Offline test (#91): seed-secret.sh, init-openbao.sh and refresh-ghcr-creds.sh must never put the OpenBao token,
# the unseal key, the seeded value or the GHCR PAT in a command line, AND must still deliver them (stdin / files).
# A stub kubectl records every argv, saves the content of every --from-file, and EXECUTES the remote `sh -c` payload
# locally against a fake `bao` that logs $BAO_TOKEN and stdin, so the stdin protocol is exercised for real.
# Proves plumbing only: it cannot show what a real kubectl/bao does.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/files"
export FAKE_TOKEN="s.TESTTOKEN0123456789abcdef" FAKE_UNSEAL="TESTUNSEAL0123456789abcdef" FAKE_PAT='ghp_TESTPAT0123456789abcdef' FAKE_VALUE="TESTVALUE0123456789abcdef"
export GHCR_USER="tester-user"   # never inherit one from the caller
export T="$tmp" LOG="$tmp/argv.log" BAO_LOG="$tmp/bao.log"
cat > "$tmp/bin/bao" <<'STUB'
#!/usr/bin/env bash
in="$(cat 2>/dev/null || true)"
printf 'bao %s | BAO_TOKEN=%s | stdin=%s\n' "$*" "${BAO_TOKEN:-}" "$in" >> "$BAO_LOG"
[[ "$1 $2" == "kv get" ]] && printf '%s' "$FAKE_PAT"
exit 0
STUB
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
    else while [[ "$1" != "--" ]]; do shift; done; shift; PATH="$T/bin:$PATH" "$@"; fi ;;
  create)
    if [[ "$2" == secret ]]; then
      name=""; for a in "$@"; do case "$a" in --from-file=*) kv="${a#--from-file=}"; cat "${kv#*=}" > "$T/files/$4.${kv%%=*}" ;; esac; done
    fi
    echo "kind: Secret" ;;
  apply) cat > /dev/null ;;
esac
exit 0
STUB
chmod +x "$tmp/bin/kubectl" "$tmp/bin/bao"; export PATH="$tmp/bin:$PATH"
fail=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fail=1; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
no_secret_in_argv() { # <label> <secrets...>
  local label="$1"; shift
  for v in "$@"; do
    if grep -qF -- "$v" "$LOG"; then bad "$label: a secret value appears in a kubectl command line"; return; fi
    if grep -qF -- "$(b64 "$v")" "$LOG"; then bad "$label: a base64 secret appears in a command line"; return; fi
  done
  if grep -qF -- "$(b64 "$GHCR_USER:$FAKE_PAT")" "$LOG"; then bad "$label: base64(user:PAT) appears in a command line"; return; fi
  ok "$label: no secret in any kubectl command line"
}
reset() { : > "$LOG"; : > "$BAO_LOG"; rm -f "$tmp"/files/*; }

# --- seed-secret.sh
reset
printf '%s' "$FAKE_VALUE" | "$here/seed-secret.sh" occitan/test >/dev/null || bad "seed-secret exited non-zero"
no_secret_in_argv seed-secret "$FAKE_TOKEN" "$FAKE_VALUE"
grep -qF "bao kv put secret/occitan/test value=- | BAO_TOKEN=$FAKE_TOKEN | stdin=$FAKE_VALUE" "$BAO_LOG" \
  && ok "seed-secret: bao received the token in its environment and the value on stdin" || bad "seed-secret: wrong bao invocation: $(cat "$BAO_LOG")"

# --- init-openbao.sh
reset
"$here/init-openbao.sh" >/dev/null 2>&1 || bad "init-openbao exited non-zero"
no_secret_in_argv init-openbao "$FAKE_TOKEN" "$FAKE_UNSEAL"
grep -q '^apply --server-side' "$LOG" && ! grep -q '^apply -f -' "$LOG" && ok "init-openbao: applied server-side (no last-applied annotation)" || bad "init-openbao: client-side apply"
[[ "$(cat "$tmp/files/openbao.token" 2>/dev/null)" == "$FAKE_TOKEN" && "$(cat "$tmp/files/openbao.unseal-key" 2>/dev/null)" == "$FAKE_UNSEAL" ]] \
  && ok "init-openbao: the Secret receives the token and unseal key as files" || bad "init-openbao: Secret content wrong"
grep -qF "bao secrets enable -path=secret kv-v2 | BAO_TOKEN=$FAKE_TOKEN" "$BAO_LOG" && ok "init-openbao: secrets enable ran with the token from stdin" || bad "init-openbao: secrets enable"

# --- refresh-ghcr-creds.sh (from OpenBao)
reset
"$here/refresh-ghcr-creds.sh" >/dev/null 2>&1 && ok "refresh-ghcr-creds: exit 0" || bad "refresh-ghcr-creds exited non-zero"
no_secret_in_argv refresh-ghcr-creds "$FAKE_TOKEN" "$FAKE_PAT"
grep -q -- '--docker-password' "$LOG" && bad "refresh-ghcr-creds: still uses --docker-password" || ok "refresh-ghcr-creds: no --docker-password"
grep -q -- '--type=kubernetes.io/dockerconfigjson' "$LOG" && ok "refresh-ghcr-creds: the Secret type is kubernetes.io/dockerconfigjson" || bad "refresh-ghcr-creds: wrong or missing --type"
grep -qE '^apply --server-side --force-conflicts' "$LOG" && ok "refresh-ghcr-creds: applied server-side with --force-conflicts" || bad "refresh-ghcr-creds: not applied server-side"
grep -q '^create secret generic ghcr-creds ' "$LOG" && ok "refresh-ghcr-creds: created secret ghcr-creds" || bad "refresh-ghcr-creds: no create secret generic ghcr-creds (script died early?)"
grep -qF "bao kv get -field=value secret/occitan/ghcr | BAO_TOKEN=$FAKE_TOKEN" "$BAO_LOG" && ok "refresh-ghcr-creds: the OpenBao token reached bao via stdin" || bad "refresh-ghcr-creds: token not delivered"
cfg="$tmp/files/ghcr-creds..dockerconfigjson"
if [[ -s "$cfg" ]] && python3 -I - "$cfg" "$GHCR_USER" "$FAKE_PAT" <<'PY'
import json,sys,base64
d=json.load(open(sys.argv[1]))["auths"]["ghcr.io"]
assert d["username"]==sys.argv[2] and d["password"]==sys.argv[3]
assert base64.b64decode(d["auth"]).decode()==sys.argv[2]+":"+sys.argv[3]
PY
then ok "refresh-ghcr-creds: dockerconfigjson parses and holds user, PAT and base64(user:PAT)"; else bad "refresh-ghcr-creds: dockerconfigjson missing or wrong"; fi

# --- awkward characters must round-trip, not corrupt the JSON
reset
WEIRD_USER='we"ird\user'; WEIRD_PAT='pa"ss\wo/rd'
GHCR_PAT="$WEIRD_PAT" "$here/refresh-ghcr-creds.sh" --from-env --username "$WEIRD_USER" >/dev/null 2>&1 || bad "refresh-ghcr-creds --from-env exited non-zero"
if python3 -I - "$cfg" "$WEIRD_USER" "$WEIRD_PAT" <<'PY'
import json,sys,base64
d=json.load(open(sys.argv[1]))["auths"]["ghcr.io"]
assert d["username"]==sys.argv[2] and d["password"]==sys.argv[3]
assert base64.b64decode(d["auth"]).decode()==sys.argv[2]+":"+sys.argv[3]
PY
then ok "refresh-ghcr-creds: quotes and backslashes are escaped and round-trip"; else bad "refresh-ghcr-creds: JSON broken by special characters"; fi
grep -qF -- "$WEIRD_PAT" "$LOG" && bad "refresh-ghcr-creds --from-env: PAT in argv" || ok "refresh-ghcr-creds --from-env: PAT not in argv"
reset
GHCR_PAT="$FAKE_PAT" "$here/refresh-ghcr-creds.sh" --from-env --username "" >/dev/null 2>"$tmp/err" && bad "an empty username was accepted" || { grep -q 'user .* is empty' "$tmp/err" && ok "refresh-ghcr-creds: an empty username is refused with a clear error"; } || bad "empty username error message"
reset
if GHCR_PAT=$'bad\xff\xfebytes' "$here/refresh-ghcr-creds.sh" --from-env >/dev/null 2>"$tmp/err"; then bad "invalid UTF-8 was accepted"
elif grep -q "not valid UTF-8" "$tmp/err"; then ok "refresh-ghcr-creds: invalid UTF-8 is refused with a clear error"
else bad "invalid UTF-8 refused without the expected message: $(head -c 200 "$tmp/err")"; fi
reset
GHCR_PAT=$'bad\nnewline' "$here/refresh-ghcr-creds.sh" --from-env >/dev/null 2>&1 && bad "a control character in the PAT was accepted" || ok "refresh-ghcr-creds: a control character in the PAT is refused"

# --- matrix-reset.sh: the api()/register_user helpers keep bearer tokens, passwords and the MAC out of curl's argv
reset
mkdir -p "$tmp/mr"; cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LOG"
data=""; cfgstdin=""
for a in "$@"; do case "$a" in @*) data="${a#@}" ;; esac; done
[[ " $* " == *" -K - "* ]] && cfgstdin="$(cat)"
printf 'stdin<<%s>>\n' "$cfgstdin" >> "$T/curl.stdin"
[[ -n "$data" ]] && { printf 'body<<%s>>\n' "$(cat "$data")" >> "$T/curl.stdin"; }
if [[ -n "$cfgstdin" ]]; then
  case "$cfgstdin" in *register*) echo '{"access_token":"tok"}' ;; *) echo '{"room_id":"!r:x"}' ;; esac
else case "$*" in *register*) echo '{"nonce":"abc123"}' ;; *) echo '{}' ;; esac; fi
STUB
chmod +x "$tmp/bin/curl"; : > "$tmp/curl.stdin"
helpers="$(sed -n '/^api() {/,/^}/p;/^register_user() {/,/^}/p' "$here/matrix-reset.sh")"
if [[ -n "$helpers" ]]; then
  ( HOMESERVER="http://hs.test"; SHARED_SECRET="SHAREDSECRET0123456789"; eval "$helpers"
    PW="USERPASSWORD0123456789"; api POST /_matrix/client/v3/createRoom "BEARERTOKEN0123456789" '{"a":1}' >/dev/null
    register_user alice "$PW" true >/dev/null
    register_user bob "$PW" false >/dev/null )
  for v in BEARERTOKEN0123456789 USERPASSWORD0123456789 SHAREDSECRET0123456789; do
    grep -qF "$v" "$LOG" && bad "matrix-reset helpers: $v appears in curl's command line" || true
  done
  grep -qF 'Authorization: Bearer BEARERTOKEN0123456789' "$tmp/curl.stdin" && ok "matrix-reset: the bearer token reaches curl on stdin (-K -)" || bad "matrix-reset: bearer not on stdin"
  expected="$(python3 -I -c 'import hmac,hashlib;print(hmac.new(b"SHAREDSECRET0123456789",b"abc123\x00alice\x00USERPASSWORD0123456789\x00admin",hashlib.sha1).hexdigest())')"
  grep -qF "\"mac\": \"$expected\"" "$tmp/curl.stdin" && ok "matrix-reset: the register MAC is HMAC-SHA1 over nonce NUL user NUL password NUL admin" || bad "matrix-reset: wrong register MAC"
  expected_na="$(python3 -I -c 'import hmac,hashlib;print(hmac.new(b"SHAREDSECRET0123456789",b"abc123\x00bob\x00USERPASSWORD0123456789\x00notadmin",hashlib.sha1).hexdigest())')"
  grep -qF "\"mac\": \"$expected_na\"" "$tmp/curl.stdin" && ok "matrix-reset: the notadmin MAC uses the literal 'notadmin'" || bad "matrix-reset: wrong notadmin MAC"
  grep -qF "$expected" "$LOG" && bad "matrix-reset: the MAC is in curl's argv" || ok "matrix-reset: no password, key or MAC in curl's command line"
else bad "matrix-reset: helpers not found"; fi

[[ $fail -eq 0 ]] && echo "tokens-off-argv test: all good" || { echo "tokens-off-argv test: FAILED"; exit 1; }
