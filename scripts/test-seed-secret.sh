#!/usr/bin/env bash
# Offline test of scripts/seed-secret.sh (Caissa#126): `put` replaces every field, `--field` patches only that field, a missing secret
# fails clearly unless --create, and the token/value never appear in a command line. A stub kubectl executes the `sh -c` payload
# locally against a stateful fake `bao kv` (a directory per secret, one file per field). Proves the script's logic, not OpenBao's.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin" "$T/kv"
export T ROOT="s.ROOTTOKEN0123456789"
cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$T/argv.log"
case "$*" in
  "get pod "*"-o name") echo pod/openbao-0 ;;
  "get secret openbao "*) printf '%s' "$ROOT" | base64 | tr -d '\n' ;;
  "exec -i -n "*) while [ "$1" != "--" ]; do shift; done; shift; PATH="$T/bin:$PATH" exec "$@" ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac
STUB
cat > "$T/bin/bao" <<'STUB'
#!/usr/bin/env bash
[ "${BAO_TOKEN:-}" = "$ROOT" ] || { echo "permission denied" >&2; exit 2; }
echo "bao $*" >> "$T/bao.log"
sub="$2"; path="${3#secret/}"; d="$T/kv/$path"
case "$sub" in
  get) [ -n "${FAKE_GET_RC:-}" ] && { echo "${FAKE_GET_MSG-Error reading $path: Code: 403. permission denied}" >&2; exit "$FAKE_GET_RC"; }
       [ -d "$d" ] || { echo "No value found at $path" >&2; exit 2; } ;;
  put) cas=""; [ "$3" = "-cas=0" ] && { cas=0; path="${4#secret/}"; d="$T/kv/$path"; shift; }
       in="$(cat)"; f="${4%=-}"; [ "$cas" = 0 ] && [ -d "$d" ] && { echo "check-and-set parameter did not match the current version" >&2; exit 2; }
       rm -rf "$d"; mkdir -p "$d"; printf '%s' "$in" > "$d/$f" ;;
  patch) [ -d "$d" ] || exit 2; in="$(cat)"; f="${4%=-}"; printf '%s' "$in" > "$d/$f" ;;
esac
STUB
chmod +x "$T/bin/kubectl" "$T/bin/bao"; export PATH="$T/bin:$PATH"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
reset() { rm -rf "$T/kv"; mkdir -p "$T/kv"; : > "$T/argv.log"; : > "$T/bao.log"; }
fields() { ls "$T/kv/$1" 2>/dev/null | sort | tr '\n' ' '; }
seed() { local v="$1"; shift; printf '%s' "$v" | scripts/seed-secret.sh "$@" >"$T/out" 2>&1; }

reset; seed API-KEY-VALUE occitan/anthropic && [ "$(fields occitan/anthropic)" = "value " ] && ok "default: kv put creates {value}" || bad "default put"
seed OAT-TOKEN-VALUE occitan/anthropic --field oauth-token && [ "$(fields occitan/anthropic)" = "oauth-token value " ] && [ "$(cat "$T/kv/occitan/anthropic/value")" = API-KEY-VALUE ] \
  && ok "--field patches only that field: the existing 'value' survives" || bad "patch dropped a field: $(fields occitan/anthropic)"
seed NEW-OAT occitan/anthropic --field oauth-token && [ "$(cat "$T/kv/occitan/anthropic/oauth-token")" = NEW-OAT ] && [ "$(cat "$T/kv/occitan/anthropic/value")" = API-KEY-VALUE ] && ok "--field updates an existing field and keeps the rest" || bad "update"
seed WHOLE-NEW occitan/anthropic && [ "$(fields occitan/anthropic)" = "value " ] && ok "without --field the whole secret is replaced (documented overwrite)" || bad "default replace"
scripts/seed-secret.sh --help 2>&1 | grep -q -- '--ns <namespace>' && scripts/seed-secret.sh --help 2>&1 | grep -q -- '--replace' && ok "--help prints every flag (--replace and --ns included)" || bad "usage() cuts off flags"
grep -q 'REPLACES every field' scripts/seed-secret.sh && ok "the usage text warns about the overwrite" || bad "no overwrite warning"

# a failed existence check (sealed, 403, timeout: rc 1) must never fall through to a write, even with --create
reset; seed API-KEY-VALUE occitan/anthropic; FAKE_GET_RC=1 seed OAT occitan/anthropic --field oauth-token --create && bad "a failed existence check was treated as 'missing'" \
  || { [ "$(cat "$T/kv/occitan/anthropic/value" 2>/dev/null)" = API-KEY-VALUE ] && [ ! -e "$T/kv/occitan/anthropic/oauth-token" ] && grep -q 'could not tell whether' "$T/out" && ok "a failed existence check (rc 1) fails and writes nothing: the existing 'value' survives --create"; } || bad "rc-1 handling: $(cat "$T/out")"
FAKE_GET_RC=1 seed OAT occitan/anthropic --field oauth-token && bad "patch proceeded on a failed existence check" || ok "a failed existence check also stops a plain --field patch"
# rc 2 with an "Error reading" message (403/sealed/unreachable) is NOT "missing"
reset; seed KEEPME occitan/anthropic; FAKE_GET_RC=2 seed OAT occitan/anthropic --field oauth-token --create && bad "an 'Error reading' rc 2 was treated as missing" \
  || { [ ! -e "$T/kv/occitan/anthropic/oauth-token" ] && grep -q 'could not tell whether' "$T/out" && ok "rc 2 with 'Error reading' is not 'missing': nothing written, clear message"; } || bad "rc2 Error-reading handling: $(cat "$T/out")"
# rc 2 with EMPTY stderr and rc 127 (bao missing) are not "missing" either
reset; seed KEEPME occitan/anthropic; FAKE_GET_RC=2 FAKE_GET_MSG="" seed OAT occitan/anthropic --field oauth-token --create && bad "rc 2 with empty stderr was treated as missing" \
  || { [ ! -e "$T/kv/occitan/anthropic/oauth-token" ] && grep -q 'could not tell whether' "$T/out" && ok "rc 2 with empty stderr is not 'missing'"; } || bad "rc2-empty handling: $(cat "$T/out")"
FAKE_GET_RC=127 FAKE_GET_MSG="sh: bao: not found" seed OAT occitan/anthropic --field oauth-token --create && bad "rc 127 was treated as missing" \
  || { [ ! -e "$T/kv/occitan/anthropic/oauth-token" ] && ok "rc 127 (bao not found) is not 'missing'"; } || bad "rc127 handling"
# --create can never overwrite: with the secret present the stub's check-and-set refuses a put -cas=0 (simulated race: get said missing)
reset; seed KEEP occitan/race; FAKE_GET_RC=2 FAKE_GET_MSG="No value found at secret/occitan/race" seed NEW occitan/race --field other --create && bad "create overwrote an existing secret" || { [ "$(cat "$T/kv/occitan/race/value")" = KEEP ] && ok "--create uses check-and-set: it cannot overwrite an existing secret even if the existence check says missing"; } || bad "cas"
reset; seed X occitan/new --field token && bad "patching a missing secret succeeded" || { [ ! -d "$T/kv/occitan/new" ] && grep -q 'does not exist yet; use --create' "$T/out" && ok "a missing secret fails clearly and creates nothing"; } || bad "missing-secret handling: $(cat "$T/out")"
seed TOK occitan/new --field token --create && [ "$(fields occitan/new)" = "token " ] && ok "--create creates the secret with just that field" || bad "--create"
seed TOK2 occitan/new --field extra --create && [ "$(fields occitan/new)" = "extra token " ] && ok "--create on an existing secret patches (keeps the others)" || bad "--create existing: $(fields occitan/new)"
seed ONLY occitan/new --field only --replace && [ "$(fields occitan/new)" = "only " ] && ok "--replace explicitly replaces the whole secret" || bad "--replace"
seed X occitan/new --create && bad "--create without --field accepted" || ok "--create without --field is refused"
seed X occitan/new --field a --create --replace && bad "--create with --replace accepted" || ok "--create and --replace are mutually exclusive"
for a in "--field a;b" "--mount x|y" "--ns \$(z)"; do seed X occitan/new $a && bad "unsafe value accepted: $a" || ok "refused: $a"; done
for pth in "occitan/x..y" "occitan/../x" "occitan//x" "occitan/x/" "/occitan/x" "occitan/.." "a b"; do seed X "$pth" --field f --create && bad "unsafe path accepted: $pth" || ok "path refused: $pth"; done
reset; seed X occitan/new --field token --create; grep -q '(create;' "$T/out" && ok "the message says what was done (create), not 'patch'" || bad "message: $(cat "$T/out")"

reset; seed SECRETVALUE0123456789 occitan/anthropic --field oauth-token --create
grep -qF "$ROOT" "$T/argv.log" "$T/out" && bad "the OpenBao token is in a command line or the output" || ok "the token is in no command line and not in the output"
grep -qF SECRETVALUE0123456789 "$T/argv.log" "$T/bao.log" "$T/out" && bad "the value is in an argv or the output" || ok "the value is in no command line and not in the output"

[ "$fail" -eq 0 ] && echo "seed-secret test: all good" || { echo "seed-secret test: FAILED" >&2; exit 1; }
