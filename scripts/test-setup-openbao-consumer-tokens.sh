#!/usr/bin/env bash
# Offline test of scripts/setup-openbao-consumer-tokens.sh. The stub `bao` is a small evaluator: it records each policy
# written, ties tokens to the policy they were created with, and answers `sys/capabilities-accessor` (the real shapes) / `kv get` from the policy's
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
  # Drain stdin completely BEFORE running the command, then feed it from a file: a command that exits without reading its whole stdin would
  # otherwise give the writer (`printf ... | kubectl exec -i`) a SIGPIPE and, under pipefail, a spurious exit 141 (flaky under load, Caissa#169).
  "exec -i -n "*) in="$(mktemp "$T/stdin.XXXXXX")"; cat > "$in"; while [ "$1" != "--" ]; do shift; done; shift; exec "$@" < "$in" ;;
  "get secret openbao-token-"*) n="$3"; [ -s "$T/secret.accessor.$n" ] && printf '%s' "$(cat "$T/secret.accessor.$n")" | base64 | tr -d '\n' || exit 1 ;;
  "create secret generic "*) name="$4"; ns="$6"
      for a in "$@"; do case "$a" in --from-file=token=*) cat "${a#--from-file=token=}" > "$T/secret.$name" ;; --from-file=accessor=*) cat "${a#--from-file=accessor=}" > "$T/secret.accessor.$name" ;; esac; done
      echo "kind: Secret"; echo "meta: $name $ns" ;;
  "apply --server-side --force-conflicts -f -") m="$(cat)"; echo "$m" | sed -n 's/^meta: //p' >> "$T/applied.txt" ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac
STUB
cat > "$T/bin/bao" <<'STUB'
#!/usr/bin/env bash
in=""; [ -t 0 ] || in="$(cat || true)"
echo "bao $* | token=${BAO_TOKEN:-}" >> "$T/bao.log"
tokof() { case "$1" in ACC-*) echo "s.NEW-${1#ACC-}" ;; *) echo "$1" ;; esac; }
polfile() { cat "$T/tok/$1" 2>/dev/null | sed -n 's/.*-policy=\([^ ]*\).*/\1/p' | head -1; }
allowed() { # <token> <path> -> 0 if the token's policy lists that exact path with read
  [ "${FAKE_WIDE:-0}" = 1 ] && [ "$1" != ROOT-TOKEN-VALUE ] && return 0
  pol="$(polfile "$1")"; [ -n "$pol" ] && grep -qxF "path \"$2\" {" "$T/pol/$pol"
}
case "$1 $2" in
  "policy write") printf '%s' "$in" > "$T/pol/$3" ;;
  "token create") n="$(( $(ls "$T/tok" | wc -l) + 1 ))"; t="s.NEW-$n"; echo "$*" > "$T/tok/$t"; printf '{"auth": {"client_token": "%s", "accessor": "ACC-%s"}}\n' "$t" "$n" ;;
  # OpenBao 2.3.1's CLI has NO `token capabilities -accessor` (Caissa#183): the stub answers exactly as the real binary does
  "token capabilities") echo "flag provided but not defined: -accessor" >&2; exit 1 ;;
  "write -format=json") # bao write -format=json sys/capabilities-accessor accessor=<acc> paths=<path>[,<path>...] (the API behind it), as root
      [ "$3" = "sys/capabilities-accessor" ] || { echo "unexpected write: $*" >&2; exit 96; }
      [ "${BAO_TOKEN:-}" = ROOT-TOKEN-VALUE ] || { echo "capabilities must run as root" >&2; exit 97; }
      acc="${4#accessor=}"; paths="${5#paths=}"
      [ "${FAKE_EMPTYCAPS:-0}" = 1 ] && { echo '{"request_id":"x","data":{},"warnings":null}'; exit 0; }
      [ "${FAKE_CAPS_ERROR:-0}" = 1 ] && { echo "Error writing data to sys/capabilities-accessor: Code: 500" >&2; exit 2; }
      body=""; first=""
      IFS=',' read -ra ps <<< "$paths"
      for p in "${ps[@]}"; do
        if allowed "$(tokof "$acc")" "$p"; then c='"read"'; else c='"deny"'; fi
        [ -z "$first" ] && first="$c"
        body="$body${body:+,}\"$p\": [$c]"
      done
      # the real shape: a single path ALSO gets a "capabilities" key; several paths get only the per-path keys
      if [ "${#ps[@]}" -eq 1 ]; then body="\"capabilities\": [$first], $body"; fi
      printf '{\n  "request_id": "x",\n  "lease_id": "",\n  "data": {\n    %s\n  },\n  "warnings": null\n}\n' "$body" ;;
  "token revoke") [ "$3" = "-self" ] && echo "revoke-self by ${BAO_TOKEN:-}" >> "$T/revoked.txt" || echo "$*" >> "$T/revoked.txt" ;;
  # OpenBao 2.3.1: `token lookup` has NO -field flag (Caissa#183); the answer is JSON like the real one (display_name, policies)
  "token lookup") [ "$3" = "-accessor" ] && [ "$4" = "-format=json" ] || { echo "flag provided but not defined: ${3:-}" >&2; exit 1; }
      acc="$5"; [ -n "${FAKE_LOOKUP_ERR:-}" ] && { echo "$FAKE_LOOKUP_ERR" >&2; exit 2; }
      lk() { printf '{\n  "request_id": "x",\n  "data": {\n    "accessor": "%s",\n    "display_name": "%s",\n    "id": "",\n    "orphan": true,\n    "policies": [\n      "%s"\n    ]\n  }\n}\n' "$acc" "$1" "$2"; }
      case "$acc" in
      ACC-GARDIAN) lk token-gardian gardian-token-store ;;
      ACC-WRONGPOL) lk token-consumer-jobs consumer-agents-read ;;
      ACC-*) n="${acc#ACC-}"; f="$T/tok/s.NEW-$n"; [ -f "$f" ] || { echo "Error looking up token: Code: 400. Errors: * invalid accessor" >&2; exit 2; }
             lk "$(sed -n 's/.*-display-name=\([^ ]*\).*/token-\1/p' "$f")" "$(sed -n 's/.*-policy=\([^ ]*\).*/\1/p' "$f")" ;;
      *) echo "Error looking up token: Code: 400. Errors: * invalid accessor" >&2; exit 2 ;; esac ;;
  "kv get")
      p="${*: -1}"; mp="${p%%/*}"; rest="${p#*/}"; if allowed "${BAO_TOKEN:-}" "$mp/data/$rest"; then [ "${FAKE_UNSEEDED:-0}" = 1 ] && { echo "No value found at $p" >&2; exit 2; } || exit 0
      else echo "Error reading $p: Error making API request. Code: 403. Errors: * permission denied" >&2; exit 2; fi ;;
esac
exit 0
STUB
chmod +x "$T/bin/kubectl" "$T/bin/bao"; export T PATH="$T/bin:$PATH"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
reset() { rm -f "$T"/pol/* "$T"/tok/* "$T"/secret.* "$T"/revoked.txt; : > "$T/revoked.txt"; : > "$T/kubectl.argv"; : > "$T/bao.log"; : > "$T/applied.txt"; }

reset; scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] && ok "all three groups: exit 0" || { bad "exit $rc"; cat "$T/out" >&2; }
for g in guilhem agents jobs minter; do [ -s "$T/pol/consumer-$g-read" ] && ok "policy consumer-$g-read written" || bad "no policy for $g"; done
has() { grep -qxF "path \"secret/data/occitan/$2\" {" "$T/pol/consumer-$1-read"; }
{ has guilhem synapse-admin-token && has guilhem matrix/guilhem-password && has guilhem gitlab; } && ok "guilhem may read the Synapse admin token, its Matrix password and gitlab" || bad "guilhem paths"
{ has jobs gitlab && has jobs github-app-private-key && ! has jobs matrix/nervi-password && ! has jobs matrix/guilhem-password && ! has jobs synapse-admin-token; } && ok "jobs group: gitlab + github-app only, no Matrix passwords" || bad "jobs paths"
! has agents synapse-admin-token && ok "component agents / Jobs may NOT read the Synapse admin token" || bad "agents can read synapse-admin-token"
{ has agents matrix/nervi-password && has agents matrix/gardian-password && has agents github-app-private-key; } && ok "agents get one exact Matrix password path per component" || bad "agents paths"
! has agents matrix/guilhem-password && ok "agents cannot read Guilhem's Matrix password" || bad "agents can read guilhem password"
{ [ "$(grep '^path ' "$T/pol/consumer-minter-read" | grep -vc renew-self)" -eq 2 ] && has minter gardian-root-token && has minter gardian-api-key; } && ok "minter policy is exactly gardian-root-token and gardian-api-key" || bad "minter paths"
for g in guilhem agents jobs minter; do
  if awk '/^path "auth\/token\/renew-self"/{skip=1} skip{ if(/^}/){skip=0}; next} !/^#/' "$T/pol/consumer-$g-read" | grep -E '\*|_gardian|sys/|list|"create"|"update"|"delete"|"sudo"' >/dev/null; then bad "policy $g has a wildcard, token-store, sys, or non-read capability"; else ok "policy $g: no wildcard, no token store, no sys/, read only"; fi
done
grep -q 'token create -orphan -no-default-policy -period=768h -policy=consumer-agents-read' "$T/bao.log" && ok "tokens are orphan + periodic, no default policy, only their own policy" || bad "token create flags"
grep -qx "openbao-token-guilhem agents" "$T/applied.txt" && grep -qx "openbao-token-agents agents" "$T/applied.txt" && grep -qx "openbao-token-jobs agents" "$T/applied.txt" && grep -qx "openbao-token-minter occitan-system" "$T/applied.txt" \
  && ok "Secrets applied in the right namespaces (guilhem/agents in agents, minter in occitan-system)" || bad "secret namespaces: $(cat "$T/applied.txt" | tr '\n' ';')"
for f in "$T"/secret.openbao-token-*; do case "$f" in *.accessor.*) continue ;; esac; grep -q '^s\.NEW-' "$f" || bad "Secret content is not a new token ($f)"; done; ok "each Secret holds its new token (via stdin)"
grep -E 'ROOT-TOKEN-VALUE|s\.NEW-' "$T/kubectl.argv" >/dev/null && bad "a token appeared in a kubectl command line" || ok "no token in any kubectl command line"
grep -qE 'bao kv get -field=value secret/occitan/gitlab' "$T/bao.log" && ok "the init containers' exact command (bao kv get -field=value) was run with the scoped token" || bad "kv get not exercised"
grep -q 'renew-self' "$T/pol/consumer-agents-read" && ok "renew-self is granted explicitly (no default policy)" || bad "no renew-self"
ls "$T"/secret.accessor.openbao-token-* >/dev/null 2>&1 && grep -q '^ACC-' "$T/secret.accessor.openbao-token-agents" && ok "the accessor is stored in the Secret" || bad "accessor not stored"
grep -q -- '--server-side' "$T/kubectl.argv" && ! grep -q 'apply -f -' "$T/kubectl.argv" && ok "Secrets are applied server-side (no last-applied annotation)" || bad "client-side apply used"
c1=$(grep -c 'sys/capabilities-accessor' "$T/bao.log"); [ "$c1" -gt 40 ] && ok "capability checks include sibling-group paths ($c1 checks)" || bad "too few capability checks ($c1)"
grep -E 's\.NEW-' "$T/out" && bad "a token was printed in the script output" || ok "no token in the script output"

reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1; first=$(cat "$T/secret.accessor.openbao-token-jobs")
scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1; second=$(cat "$T/secret.accessor.openbao-token-jobs")
{ [ "$first" != "$second" ] && grep -q -- "-accessor $first" "$T/revoked.txt" && ! grep -q -- "-accessor $second" "$T/revoked.txt"; } && ok "a re-run revokes the previous token recorded in the Secret, not the new one" || bad "previous token not revoked ($first -> $second): $(cat "$T/revoked.txt")"

# a tampered Secret must not execute code in the OpenBao pod or revoke a foreign token
reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1
printf '%s' "ACC-1; touch $T/PWNED" > "$T/secret.accessor.openbao-token-jobs"
scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ ! -e "$T/PWNED" ] && ! grep -q 'PWNED' "$T/revoked.txt" && grep -q 'malformed' "$T/out"; } && ok "a malicious accessor in the Secret is not executed, not revoked, and is reported" || bad "malicious accessor handled badly (PWNED=$([ -e "$T/PWNED" ] && echo yes || echo no))"
[ "$rc" -eq 0 ] && ok "a malformed stored accessor does not fail the run (the new token is still committed)" || bad "run failed on a malformed accessor (rc=$rc)"
reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1
printf '%s' "ACC-GARDIAN" > "$T/secret.accessor.openbao-token-jobs"
scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1 || true
{ ! grep -q 'ACC-GARDIAN' "$T/revoked.txt" && grep -q 'not ours' "$T/out"; } && ok "a foreign token's accessor in the Secret is NOT revoked" || bad "foreign token revoked"

# a leading "-" is not an accessor ("-self" would be an option); a lookup failure is not "already gone"; the policies must match
reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1
printf '%s' "-self" > "$T/secret.accessor.openbao-token-jobs"
scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1 || true
{ grep -q 'malformed' "$T/out" && ! grep -q -- ' -self' "$T/revoked.txt"; } && ok "an accessor with a leading dash is rejected and never passed to revoke" || bad "leading-dash accessor"
reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1; first=$(cat "$T/secret.accessor.openbao-token-jobs")
FAKE_LOOKUP_ERR="Error: permission denied" scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1 || true
{ ! grep -q 'already gone' "$T/out" && grep -q 'could not look up the previous token' "$T/out" && ! grep -q -- "-accessor $first" "$T/revoked.txt"; } && ok "a failed lookup is reported as such (not 'already gone') and nothing is revoked" || bad "lookup failure handling: $(cat "$T/out" | tail -3)"
reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1
printf '%s' "ACC-WRONGPOL" > "$T/secret.accessor.openbao-token-jobs"
scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1 || true
{ grep -q 'not ours' "$T/out" && ! grep -q 'ACC-WRONGPOL' "$T/revoked.txt"; } && ok "a token with our display name but other policies is NOT revoked" || bad "policy match not enforced"
reset; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1
printf '%s' "ACC-99" > "$T/secret.accessor.openbao-token-jobs"
scripts/setup-openbao-consumer-tokens.sh --only jobs >"$T/out" 2>&1 || true
grep -q 'already gone' "$T/out" && ok "an explicit 'invalid accessor' answer is reported as already gone" || bad "already-gone case"

# per-component tokens (Caissa#117): one token per agent with ONLY its own Matrix password
reset; scripts/setup-openbao-consumer-tokens.sh --per-component >"$T/out" 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] && ok "--per-component: exit 0" || { bad "--per-component failed"; cat "$T/out" >&2; }
n=$(ls "$T"/pol/consumer-agent-*-read 2>/dev/null | wc -l | tr -d ' '); [ "$n" -eq 8 ] && ok "--per-component creates one policy per component agent (8)" || bad "expected 8 agent policies, got $n"
hasc() { grep -qxF "path \"secret/data/occitan/$2\" {" "$T/pol/consumer-agent-$1-read"; }
{ hasc nervi matrix/nervi-password && ! hasc nervi matrix/farga-password && ! hasc nervi matrix/guilhem-password && ! hasc nervi synapse-admin-token && hasc nervi gitlab; } \
  && ok "agent-nervi may read its own Matrix password and gitlab/github-app only (not another component's, not Guilhem's)" || bad "agent-nervi paths"
grep -qx "openbao-token-agent-nervi agents" "$T/applied.txt" && grep -qx "openbao-token-agent-farga agents" "$T/applied.txt" && ok "per-component Secrets are applied in the agents namespace" || bad "per-component secrets: $(tr '\n' ';' < "$T/applied.txt")"
[ ! -e "$T/pol/consumer-agents-read" ] && ok "--per-component does not re-mint the shared 'agents' token" || bad "--per-component re-created the shared agents token"
# pre-minted base tokens survive a later --per-component run untouched (not re-minted, not revoked)
reset; scripts/setup-openbao-consumer-tokens.sh --only guilhem >/dev/null 2>&1; scripts/setup-openbao-consumer-tokens.sh --only jobs >/dev/null 2>&1; scripts/setup-openbao-consumer-tokens.sh --only minter >/dev/null 2>&1
before_acc="$(cat "$T"/secret.accessor.openbao-token-guilhem "$T"/secret.accessor.openbao-token-jobs "$T"/secret.accessor.openbao-token-minter)"; : > "$T/revoked.txt"
scripts/setup-openbao-consumer-tokens.sh --per-component >"$T/out" 2>&1 || bad "--per-component after pre-minting failed"
after_acc="$(cat "$T"/secret.accessor.openbao-token-guilhem "$T"/secret.accessor.openbao-token-jobs "$T"/secret.accessor.openbao-token-minter)"
{ [ "$before_acc" = "$after_acc" ] && [ ! -s "$T/revoked.txt" ]; } && ok "pre-minted guilhem/jobs/minter tokens are untouched and nothing is revoked by --per-component" || bad "--per-component disturbed pre-minted tokens (revoked: $(cat "$T/revoked.txt"))"
scripts/setup-openbao-consumer-tokens.sh --per-component --components "" >/dev/null 2>&1 && bad "--per-component with no components exited 0" || ok "--per-component with an empty component list fails instead of creating nothing"
reset; scripts/setup-openbao-consumer-tokens.sh --per-component >"$T/out" 2>&1
[ ! -e "$T/pol/consumer-guilhem-read" ] && [ ! -e "$T/pol/consumer-jobs-read" ] && [ ! -e "$T/pol/consumer-minter-read" ] && ok "--per-component touches only the agent-* groups (guilhem, jobs and minter keep their running tokens)" || bad "--per-component re-minted a base group"
# the init containers' probe: an agent token is exercised on ITS OWN Matrix path, not on a path it may not read
grep -q 'kv get -field=value secret/occitan/matrix/nervi-password' "$T/bao.log" && ok "agent-nervi's token was proven with its own Matrix path" || bad "own-path probe missing"
[ "$(grep -c 'kv get -field=value secret/occitan/matrix/' "$T/bao.log")" -eq 8 ] && ! grep -q 'kv get -field=value secret/occitan/gitlab' "$T/bao.log" \
  && ok "each of the 8 agent tokens is probed once, on a Matrix path (never on the shared gitlab path)" || bad "agent probes: $(grep -c 'kv get' "$T/bao.log") kv gets"
# the sibling denial must really run for agent groups: the bao log shows capability checks of agent-nervi's accessor on other components' paths
nervi_acc="$(grep -o 'ACC-[0-9]*' "$T/secret.accessor.openbao-token-agent-nervi")"
for other in farga gardian guilhem; do
  grep -q "write -format=json sys/capabilities-accessor accessor=$nervi_acc paths=secret/data/occitan/matrix/$other-password" "$T/bao.log" && ok "agent-nervi was checked (as root) against $other's password path" || bad "no sibling denial check for $other"
done
grep -q "write -format=json sys/capabilities-accessor accessor=$nervi_acc paths=secret/data/occitan/synapse-admin-token" "$T/bao.log" && ok "agent-nervi was checked against the Synapse admin token" || bad "no synapse-admin-token denial check"
# a tampered accessor for a per-component Secret is handled like the others
reset; scripts/setup-openbao-consumer-tokens.sh --only agent-nervi >/dev/null 2>&1
printf '%s' "ACC-1; touch $T/PWNED2" > "$T/secret.accessor.openbao-token-agent-nervi"
scripts/setup-openbao-consumer-tokens.sh --only agent-nervi >"$T/out" 2>&1 || true
{ [ ! -e "$T/PWNED2" ] && grep -q 'malformed' "$T/out"; } && ok "a tampered per-component accessor is not executed" || bad "per-component tamper"
for bad_c in "Nervi" "nervi-" "1nervi" "a.b"; do scripts/setup-openbao-consumer-tokens.sh --dry-run --components "$bad_c" >/dev/null 2>&1 && bad "component name accepted: $bad_c" || ok "component name refused: $bad_c"; done
reset; scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1; ls "$T"/pol/consumer-agent-* >/dev/null 2>&1 && bad "per-component groups created without the flag" || ok "per-component groups are opt-in (not created by default)"
reset; scripts/setup-openbao-consumer-tokens.sh --only agent-nervi >"$T/out" 2>&1 && [ -e "$T/pol/consumer-agent-nervi-read" ] && [ ! -e "$T/pol/consumer-agent-farga-read" ] && ok "--only agent-nervi creates just that token" || bad "--only agent-nervi"
scripts/setup-openbao-consumer-tokens.sh --only agent-bogus >/dev/null 2>&1 && bad "an unknown component group was accepted" || ok "--only agent-<unknown> is refused"

reset; FAKE_WIDE=1 scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -ne 0 ] && grep -q "too wide" "$T/out" && [ ! -s "$T/applied.txt" ] && [ -s "$T/revoked.txt" ]; } && ok "a too-wide token is rejected, REVOKED, and its Secret is NOT written" || bad "too-wide accepted (rc=$rc, applied=$(cat "$T/applied.txt"))"

reset; FAKE_EMPTYCAPS=1 scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -ne 0 ] && grep -q "no capabilities answer" "$T/out" && [ ! -s "$T/applied.txt" ]; } && ok "an empty capabilities answer fails the check (not a pass)" || bad "empty caps accepted (rc=$rc)"
reset; FAKE_CAPS_ERROR=1 scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -ne 0 ] && [ ! -s "$T/applied.txt" ]; } && ok "an API error from the capabilities call fails closed (nothing applied)" || bad "capabilities API error accepted (rc=$rc)"
# the parser on the REAL response shapes, captured from OpenBao 2.3.1 (Caissa#183): one path gets BOTH "capabilities" and the path key, several paths only the path keys
eval "$(sed -n '/^caps_of_key() {/,/^}/p' scripts/setup-openbao-consumer-tokens.sh)"
parse() { local flat rest; flat="$(printf '%s' "$1" | tr -d ' \n\t')"; rest="${flat#*\"data\":\{}"; [ "$rest" != "$flat" ] || return 0; caps_of_key "$2" "$rest" || caps_of_key capabilities "$rest" || true; }
one='{"request_id":"r","lease_id":"","lease_duration":0,"renewable":false,"data":{"capabilities":["read"],"secret/data/occitan/gitlab":["read"]},"warnings":null}'
many='{
  "request_id": "r",
  "data": {
    "secret/data/occitan/gitlab": [
      "read"
    ],
    "secret/data/occitan/other": [
      "deny"
    ]
  },
  "warnings": null
}'
deny1='{"data":{"capabilities":["deny"],"sys/policy":["deny"]}}'
multi='{"data":{"secret/data/x":["read","update"],"secret/data/y":["deny"]}}'
[ "$(parse "$one" secret/data/occitan/gitlab)" = read ] && ok "capabilities parser: the single-path shape (path key and capabilities key)" || bad "single-path parse: $(parse "$one" secret/data/occitan/gitlab)"
[ "$(parse "$many" secret/data/occitan/gitlab)" = read ] && [ "$(parse "$many" secret/data/occitan/other)" = deny ] && ok "capabilities parser: the multi-path shape, each path its own answer" || bad "multi-path parse"
[ "$(parse "$deny1" sys/policy)" = deny ] && ok "capabilities parser: deny" || bad "deny parse"
[ "$(parse "$multi" secret/data/x | tr '\n' ,)" = "read,update," ] && ok "capabilities parser: several capabilities on one path" || bad "multi capabilities: $(parse "$multi" secret/data/x)"
[ -z "$(parse '{"data":{}}' secret/data/x)" ] && [ -z "$(parse 'not json' secret/data/x)" ] && [ -z "$(parse '' secret/data/x)" ] && [ -z "$(parse "$many" secret/data/missing)" ] \
  && ok "capabilities parser: an empty, unparsable or missing answer gives NO output (fail closed)" || bad "parser accepted a bad answer"
for bad_arg in "--mount a;b" "--org x\$(y)" "--period 1h|2" "--components a/b"; do
  scripts/setup-openbao-consumer-tokens.sh --dry-run $bad_arg >/dev/null 2>&1 && bad "unsafe value accepted: $bad_arg" || ok "unsafe value refused: $bad_arg"
done

reset; FAKE_UNSEEDED=1 scripts/setup-openbao-consumer-tokens.sh >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -eq 0 ] && grep -q "inconclusive" "$T/out"; } && ok "an unseeded path is reported as inconclusive, not as a pass" || bad "unseeded handling (rc=$rc)"

reset; scripts/setup-openbao-consumer-tokens.sh --only minter >"$T/out" 2>&1 && rc=0 || rc=$?
{ [ "$rc" -eq 0 ] && [ ! -e "$T/pol/consumer-guilhem-read" ] && [ -s "$T/pol/consumer-minter-read" ]; } && ok "--only minter touches only the minter group" || bad "--only"

reset; scripts/setup-openbao-consumer-tokens.sh --dry-run >/dev/null && [ ! -s "$T/kubectl.argv" ] && ok "--dry-run calls nothing" || bad "dry-run touched kubectl"
scripts/setup-openbao-consumer-tokens.sh --only nonsense >/dev/null 2>&1 && bad "unknown group accepted" || ok "an unknown group is refused"

[ "$fail" -eq 0 ] && echo "setup-openbao-consumer-tokens test: all good" || { echo "setup-openbao-consumer-tokens test: FAILED" >&2; exit 1; }
