#!/usr/bin/env bash
# Offline test of .github/actions/pin-image (Caissa#163) against a local bare repository and a stub `gh`: a newer build pins, an older
# or diverged one leaves the pin alone, an unknown pinned commit FAILS, a lost push race retries from the remote's current state,
# a missing key fails, the YAML edit changes one line only, and the push gives up loudly after the bounded attempts.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
ACT="$SRC/.github/actions/pin-image"
export PIN_ALLOW_RESET=1 PIN_SLEEP=0
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }

# stub gh: `gh api repos/<r>/compare/<a>...<b> --jq .status` answers from $STUB_STATUS (a status word, `404`, or `error`)
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
case "${STUB_STATUS:-ahead}" in
  404) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  error) echo "gh: Bad credentials (HTTP 401)" >&2; exit 1 ;;
  *) echo "$STUB_STATUS" ;;
esac
STUB
chmod +x "$T/bin/gh"; export STUB_LOG="$T/gh.log"
export PATH="$T/bin:$PATH"

SHA_OLD="1111111111111111111111111111111111111111"; SHA_NEW="2222222222222222222222222222222222222222"
seed() {
  rm -rf "$T/remote.git" "$T/seed"; git init -q --bare -b main "$T/remote.git"; git clone -q "$T/remote.git" "$T/seed" 2>/dev/null
  ( cd "$T/seed" && mkdir -p deploy && cat > deploy/values.yaml <<'YAML'
# values
farga:
  image: ghcr.io/miegjorn/farga
  imageTag: sha-1111111 # CI writes sha-<sha> here
gardian:
  imageTag: "sha-aaaaaaa"
sandbox:
  image: ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-1111111
YAML
    git add -A && git commit -q -m base && git push -q -f origin HEAD:main )
}
work() { rm -rf "$T/w"; git clone -q "$T/remote.git" "$T/w" 2>/dev/null; }
head_() { git -C "$T/remote.git" rev-parse main; }
val() { git -C "$T/remote.git" show main:deploy/values.yaml; }
pin() { # <sha> <path> <scope> [extra env assignments...]
  local sha="$1" path="$2" scope="$3"; shift 3
  ( cd "$T/w" && env PIN_SERVICE_REPO=miegjorn/Farga PIN_SHA="$sha" PIN_VALUES_PATH="$path" PIN_FILE=deploy/values.yaml PIN_SCOPE="$scope" "$@" bash "$ACT/pin.sh" >"$T/out" 2>&1 )
}

# 1) a newer build pins; only that line changes (comment and the other keys untouched); the commit message is conventional
seed; work; STUB_STATUS=ahead pin "$SHA_NEW" farga.imageTag farga && rc=0 || rc=$?
[ "$rc" -eq 0 ] && val | grep -qx '  imageTag: sha-2222222 # CI writes sha-<sha> here' && ok "a newer build pins and keeps the trailing comment" || { bad "newer pin (rc=$rc)"; cat "$T/out" >&2; }
[ "$(val | diff <(git -C "$T/remote.git" show main~1:deploy/values.yaml) - | grep -c '^[<>]')" -eq 2 ] && ok "exactly one line changed" || bad "more than one line changed"
[ "$(git -C "$T/remote.git" log -1 --format=%s main)" = "chore(farga): deploy sha-2222222" ] && ok "commit message is chore(<scope>): deploy sha-<7>" || bad "commit message: $(git -C "$T/remote.git" log -1 --format=%s main)"
grep -q "repos/miegjorn/Farga/compare/1111111...$SHA_NEW" "$T/gh.log" && ok "the compare API is asked about pinned...new on the service repo" || bad "compare call: $(cat "$T/gh.log")"

# 2) an older / diverged build must not overwrite
for st in behind diverged; do
  seed; work; before="$(head_)"; STUB_STATUS=$st pin "$SHA_NEW" farga.imageTag farga && rc=0 || rc=$?
  [ "$rc" -eq 0 ] && [ "$(head_)" = "$before" ] && grep -q 'leaving it alone' "$T/out" && ok "'$st' leaves the pin alone and exits 0" || bad "$st (rc=$rc): $(cat "$T/out")"
done

# 3) re-running the same build is a no-op, and needs no compare
seed; work; STUB_STATUS=ahead pin "$SHA_NEW" farga.imageTag farga; : > "$T/gh.log"; work; before="$(head_)"
STUB_STATUS=error pin "$SHA_NEW" farga.imageTag farga && rc=0 || rc=$?
[ "$rc" -eq 0 ] && [ "$(head_)" = "$before" ] && [ ! -s "$T/gh.log" ] && ok "re-running the same build changes nothing" || bad "re-run (rc=$rc)"

# 4) an UNKNOWN pinned commit fails and overwrites nothing; so does a compare API error; PIN_ALLOW_UNKNOWN allows it
seed; work; before="$(head_)"; STUB_STATUS=404 pin "$SHA_NEW" farga.imageTag farga && bad "an unknown pinned commit was overwritten" || { [ "$(head_)" = "$before" ] && grep -q 'not a commit of' "$T/out" && ok "an unknown pinned commit fails and overwrites nothing"; } || bad "unknown pin: $(cat "$T/out")"
work; STUB_STATUS=error pin "$SHA_NEW" farga.imageTag farga && bad "a compare API error was accepted" || { [ "$(head_)" = "$before" ] && grep -q 'cannot compare' "$T/out" && ok "a compare API error fails closed"; } || bad "api error: $(cat "$T/out")"
work; STUB_STATUS=404 pin "$SHA_NEW" farga.imageTag farga PIN_ALLOW_UNKNOWN=1 && val | grep -q 'imageTag: sha-2222222' && ok "PIN_ALLOW_UNKNOWN=1 pins over an unknown commit" || bad "allow-unknown: $(cat "$T/out")"

# 5) a pinned value with no sha fails (a placeholder) unless allowed; a quoted value keeps its quotes
seed; work; before="$(head_)"; STUB_STATUS=ahead pin "$SHA_NEW" gardian.imageTag gardian && ok_q=1 || ok_q=0
[ "$ok_q" -eq 1 ] && val | grep -qx '  imageTag: "sha-2222222"' && ok "a quoted value keeps its quotes" || bad "quoted value: $(val | grep -n gardian -A1)"
git -C "$T/remote.git" update-ref refs/heads/main "$before"
cat > "$T/ph.sh" <<'SH'
set -e; cd "$1"; sed -i 's/sha-aaaaaaa/latest/' deploy/values.yaml; git add -A; git commit -q -m placeholder; git push -q origin HEAD:main
SH
work; bash "$T/ph.sh" "$T/w"; before="$(head_)"
STUB_STATUS=ahead pin "$SHA_NEW" gardian.imageTag gardian && bad "a placeholder pin was overwritten" || { [ "$(head_)" = "$before" ] && grep -q 'has no sha to compare' "$T/out" && ok "a pinned value without a sha fails and overwrites nothing"; } || bad "placeholder: $(cat "$T/out")"
work; STUB_STATUS=ahead pin "$SHA_NEW" gardian.imageTag gardian PIN_ALLOW_UNKNOWN=1 && val | grep -q 'sha-2222222' && ok "PIN_ALLOW_UNKNOWN=1 pins over a placeholder" || bad "placeholder allowed: $(cat "$T/out")"

# 6) a missing / renamed key fails and nothing is created; a value template pins part of a longer value
seed; work; before="$(head_)"; STUB_STATUS=ahead pin "$SHA_NEW" farga.imageTagX farga && bad "a missing key was accepted" || { [ "$(head_)" = "$before" ] && grep -q "not found or ambiguous" "$T/out" && ok "a missing key fails loudly and creates nothing"; } || bad "missing key: $(cat "$T/out")"
work; STUB_STATUS=ahead pin "$SHA_NEW" sandbox.image farga PIN_VALUE_TEMPLATE='ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-%s' \
  && val | grep -qx '  image: ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-2222222' && ok "value-template pins a sha inside a longer value (sha read back for ordering)" || bad "template: $(cat "$T/out")"

# 6b) a COMBINED current pin (`guilhem-sha-<caissa7>-<fondament7>`): the first hex run is the sha compared; the value is replaced whole
seed; work; ( cd "$T/w" && sed -i 's#guilhem-sha-1111111#guilhem-sha-1111111-9999999#' deploy/values.yaml && git add -A && git commit -q -m combined && git push -q origin HEAD:main ); work; : > "$T/gh.log"
STUB_STATUS=ahead pin "$SHA_NEW" sandbox.image farga PIN_VALUE_TEMPLATE='ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-%s' \
  && val | grep -qx '  image: ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-2222222' && grep -q "compare/1111111...$SHA_NEW" "$T/gh.log" && ok "a combined current pin is compared on its FIRST sha and replaced whole" || bad "combined pin: $(cat "$T/out") $(cat "$T/gh.log")"

# 7) a lost push race: the first push is rejected, the retry restarts from the remote's CURRENT main and succeeds
seed
cat > "$T/remote.git/hooks/pre-receive" <<HOOK
#!/bin/sh
if [ ! -e "$T/rejected-once" ]; then : > "$T/rejected-once"; echo "simulated race" >&2; exit 1; fi
HOOK
chmod +x "$T/remote.git/hooks/pre-receive"; rm -f "$T/rejected-once"
work; STUB_STATUS=ahead pin "$SHA_NEW" farga.imageTag farga && rc=0 || rc=$?
[ "$rc" -eq 0 ] && grep -q 'attempt 2' "$T/out" && val | grep -q 'imageTag: sha-2222222' && ok "after a lost push the pin retries from the remote's current state (attempt 2)" || { bad "race retry (rc=$rc)"; cat "$T/out" >&2; }
# ...and persistent rejection gives up loudly after the bounded attempts, leaving main untouched
seed; cat > "$T/remote.git/hooks/pre-receive" <<'HOOK'
#!/bin/sh
echo "always rejected" >&2; exit 1
HOOK
chmod +x "$T/remote.git/hooks/pre-receive"
before="$(head_)"; work; STUB_STATUS=ahead pin "$SHA_NEW" farga.imageTag farga PIN_ATTEMPTS=3 && bad "a permanently rejected push reported success" || { [ "$(head_)" = "$before" ] && grep -q 'after 3 attempts' "$T/out" && ok "a permanently rejected push fails after the bounded attempts"; } || bad "bounded retry: $(cat "$T/out")"
rm -f "$T/remote.git/hooks/pre-receive"

# 8) input validation and the developer-clone guard
seed; work
STUB_STATUS=ahead pin "notasha" farga.imageTag farga && bad "a non-sha was accepted" || ok "a non-sha is refused"
STUB_STATUS=ahead pin "$SHA_NEW" farga.imageTag 'a;b' && bad "a scope with shell characters was accepted" || ok "a scope with unexpected characters is refused"
( cd "$T/w" && env -u PIN_ALLOW_RESET -u GITHUB_ACTIONS PIN_SERVICE_REPO=miegjorn/Farga PIN_SHA="$SHA_NEW" PIN_VALUES_PATH=farga.imageTag PIN_FILE=deploy/values.yaml PIN_SCOPE=farga bash "$ACT/pin.sh" >"$T/out" 2>&1 ) \
  && bad "ran outside CI without PIN_ALLOW_RESET" || { grep -q 'refusing to run outside GitHub Actions' "$T/out" && ok "outside CI it refuses (it would hard-reset a developer clone)"; } || bad "dev-clone guard: $(cat "$T/out")"

# 9) the manifest wires every input through env (no expression is pasted into the script), and names the script that exists
grep -q 'run: bash "${{ github.action_path }}/pin.sh"' "$ACT/action.yml" && [ -x "$ACT/pin.sh" ] && ok "action.yml runs pin.sh" || bad "action.yml does not run pin.sh"
for v in PIN_SERVICE_REPO PIN_SHA PIN_VALUES_PATH PIN_FILE PIN_SCOPE PIN_VALUE_TEMPLATE PIN_ATTEMPTS PIN_ALLOW_UNKNOWN GH_TOKEN; do
  grep -q "^        $v:" "$ACT/action.yml" || bad "action.yml does not pass $v"
done

[ "$fail" -eq 0 ] && echo "pin-image action test: all good" || { echo "pin-image action test: FAILED" >&2; exit 1; }
