#!/usr/bin/env bash
# Offline test of scripts/setup-openbao-consumer-tokens.sh. The stub `bao` is a small evaluator: it records each policy
# written, ties tokens to the policy they were created with, and answers `token capabilities` / `kv get` from the policy's
# EXACT paths, so the test exercises the GENERATED policies, not just the commands. Proves plumbing and policy text, not
# OpenBao's enforcement.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin" "$T/pol" "$T/tok"
: > "$T/kubectl.argv"; : > "$T/bao.log"; : > "$T/applied.txt"

cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$T/kubectl.argv"
case "$*" in
  "get pod "*"-o name") echo pod/openbao-0 ;;
  "get secret openbao "*) printf '%s' "$(printf 'ROOT-TOKEN-VALUE' | base64)" ;;
  "exec -i -n "*) while [ "$1" != "--" ]; do shift; done; shift; exec "$@" ;;
  "create secret generic "*) name="$4"; ns="$6"; cat > "$T/secret.$name"; echo "kind: Secret"; echo "meta: $name $ns" ;;
  "apply -f -") m="$(cat)"; echo "$m" | sed -n 's/^meta: //p' >> "$T/applied.txt" ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac
STUB
cat > "$T/bin/bao" <<'STUB'
#!/usr/bin/env bash
in=""; [ -t 0 ] || in="$(cat || true)"
echo "bao $* | token=${BAO_TOKEN:-}" >> "$T/bao.log"
polfile() { cat "$T/tok/$1" 2>/dev/null | sed -n 's/.*-policy=\([^ ]*\).*/\1/p' | head -1; }
allowed() { # <token> <path> -> 0 if the token's policy lists that exact path with read
  [ "${FAKE_WIDE:-0}" = 1 ] && [ "$1" != ROOT-TOKEN-VALUE ] && return 0
  pol="$(polfile "$1")"; [ -n "$pol" ] && grep -qxF "path \"$2\" {" "$T/pol/$pol"
}
case "$1 $2" in
  "policy write") printf '%s' "$in" > "$T/pol/$3" ;;
  "token create") n="$(( $(ls "$T/tok" | wc -l) + 1 ))"; t="s.NEW-$n"; echo "$*" > "$T/tok/$t"; printf '{"auth": {"client_token": "%s", "accessor": "ACC-%s"}}\n' "$t" "$n" ;;
  "token capabilities") if allowed "${BAO_TOKEN:-}" "$3"; then echo read; else echo deny; fi ;;
  "kv get")
      p="${*: -1}"; mp="${p%%/*}"; rest="${p#*/}"; if allowed "${BAO_TOKEN:-}" "$mp/data/$rest"; then [ "${FAKE_UNSEEDED:-0}" = 1 ] && { echo "No value found at $p" >&2; exit 2; } || exit 0
      else echo "Error reading $p: Error making API request. Code: 403. Errors: * permission denied" >&2; exit 2; fi ;;
esac
exit 0
STUB
chmod +x "$T/bin/kubectl" "$T/bin/bao"; export T PATH="$T/bin:$PATH"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
reset() { rm -f "$T"/pol/* "$T"/tok/* "$T"/secret.*; : > "$T/kubectl.argv"; : > "$T/bao.log"; : > "$T/applied.txt"; }

reset; scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] && ok "all three groups: exit 0" || { bad "exit $rc"; cat "$T/out" >&2; }
for g in guilhem agents minter; do [ -s "$T/pol/consumer-$g-read" ] && ok "policy consumer-$g-read written" || bad "no policy for $g"; done
has() { grep -qxF "path \"secret/data/occitan/$2\" {" "$T/pol/consumer-$1-read"; }
{ has guilhem synapse-admin-token && has guilhem matrix/guilhem-password && has guilhem gitlab; } && ok "guilhem may read the Synapse admin token, its Matrix password and gitlab" || bad "guilhem paths"
! has agents synapse-admin-token && ok "component agents / Jobs may NOT read the Synapse admin token" || bad "agents can read synapse-admin-token"
{ has agents matrix/nervi-password && has agents matrix/gardian-password && has agents github-app-private-key; } && ok "agents get one exact Matrix password path per component" || bad "agents paths"
! has agents matrix/guilhem-password && ok "agents cannot read Guilhem's Matrix password" || bad "agents can read guilhem password"
{ [ "$(grep -c '^path ' "$T/pol/consumer-minter-read")" -eq 2 ] && has minter gardian-root-token && has minter gardian-api-key; } && ok "minter policy is exactly gardian-root-token and gardian-api-key" || bad "minter paths"
for g in guilhem agents minter; do
  if grep -E '\*|_gardian|sys/|list|"create"|"update"|"delete"|"sudo"' "$T/pol/consumer-$g-read" | grep -v '^#' >/dev/null; then bad "policy $g has a wildcard, token-store, sys, or non-read capability"; else ok "policy $g: no wildcard, no token store, no sys/, read only"; fi
done
grep -q 'token create -orphan -period=768h -policy=consumer-agents-read' "$T/bao.log" && ok "tokens are orphan + periodic with only their own policy" || bad "token create flags"
grep -qx "openbao-token-guilhem agents" "$T/applied.txt" && grep -qx "openbao-token-agents agents" "$T/applied.txt" && grep -qx "openbao-token-minter occitan-system" "$T/applied.txt" \
  && ok "Secrets applied in the right namespaces (guilhem/agents in agents, minter in occitan-system)" || bad "secret namespaces: $(cat "$T/applied.txt" | tr '\n' ';')"
for f in "$T"/secret.openbao-token-*; do grep -q '^s\.NEW-' "$f" || bad "Secret content is not a new token ($f)"; done; ok "each Secret holds its new token (via stdin)"
grep -E 'ROOT-TOKEN-VALUE|s\.NEW-' "$T/kubectl.argv" >/dev/null && bad "a token appeared in a kubectl command line" || ok "no token in any kubectl command line"
grep -qE 'bao kv get -field=value secret/occitan/gitlab' "$T/bao.log" && ok "the init containers' exact command (bao kv get -field=value) was run with the scoped token" || bad "kv get not exercised"
grep -E 's\.NEW-' "$T/out" && bad "a token was printed in the script output" || ok "no token in the script output"

reset; FAKE_WIDE=1 scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -ne 0 ] && grep -q "too wide" "$T/out" && [ ! -s "$T/applied.txt" ]; } && ok "a too-wide token is rejected and its Secret is NOT written" || bad "too-wide accepted (rc=$rc, applied=$(cat "$T/applied.txt"))"

reset; FAKE_UNSEEDED=1 scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -eq 0 ] && grep -q "inconclusive" "$T/out"; } && ok "an unseeded path is reported as inconclusive, not as a pass" || bad "unseeded handling (rc=$rc)"

reset; scripts/setup-openbao-consumer-tokens.sh --only minter >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -eq 0 ] && [ ! -e "$T/pol/consumer-guilhem-read" ] && [ -s "$T/pol/consumer-minter-read" ]; } && ok "--only minter touches only the minter group" || bad "--only"

reset; scripts/setup-openbao-consumer-tokens.sh --dry-run >/dev/null && [ ! -s "$T/kubectl.argv" ] && ok "--dry-run calls nothing" || bad "dry-run touched kubectl"
scripts/setup-openbao-consumer-tokens.sh --only nonsense >/dev/null 2>&1 && bad "unknown group accepted" || ok "an unknown group is refused"

[ "$fail" -eq 0 ] && echo "setup-openbao-consumer-tokens test: all good" || { echo "setup-openbao-consumer-tokens test: FAILED" >&2; exit 1; }
