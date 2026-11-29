#!/usr/bin/env bash
# Offline test of scripts/ci-pin-images.sh against a local bare repository (Caissa#121): a lost push race redoes ALL edits (guilhem sandbox
# tag included), an older build never overwrites a newer pin, and a re-run is a no-op.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
export PIN_ALLOW_RESET=1   # the script refuses to hard-reset a checkout outside GitHub Actions; the test uses throwaway clones
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git init -q --bare -b main "$T/remote.git"
git clone -q "$T/remote.git" "$T/seed" 2>/dev/null
mkdir -p "$T/seed/scripts"; cp -r "$SRC/deploy" "$T/seed/"; cp "$SRC/scripts/pin-caissa-image.sh" "$SRC/scripts/ci-pin-images.sh" "$T/seed/scripts/"
( cd "$T/seed" && git add -A && git commit -q -m base && git push -q origin HEAD:main && echo c1 > f1 && git add f1 && git commit -q -m c1 && git push -q origin HEAD:main \
  && git rev-parse HEAD > "$T/c1" && echo c2 > f2 && git add f2 && git commit -q -m c2 && git push -q origin HEAD:main && git rev-parse HEAD > "$T/c2" )
C1="$(cat "$T/c1")"; C2="$(cat "$T/c2")"
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
work() { rm -rf "$T/w"; git clone -q "$T/remote.git" "$T/w" 2>/dev/null; }
val() { git -C "$T/remote.git" show main:"$1" 2>/dev/null; }
tick() { val deploy/charts/occitan/values.yaml | sed -nE '/^tickPoller:/,/^[a-zA-Z]/ s/^  imageTag: (sha-[0-9a-f]+).*/\1/p' | head -1; }
sandbox() { val deploy/charts/guilhem/values.yaml | grep -oE 'guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?' | head -1; }

# 1) a lost push race: the first push is rejected by a pre-receive hook, the script redoes everything and succeeds
cat > "$T/remote.git/hooks/pre-receive" <<HOOK
#!/bin/sh
if [ ! -e "$T/rejected-once" ]; then : > "$T/rejected-once"; echo "simulated race: main moved" >&2; exit 1; fi
HOOK
chmod +x "$T/remote.git/hooks/pre-receive"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C1" >"$T/out" 2>&1 ) && rc=0 || rc=$?
[ "$rc" -eq 0 ] && grep -q 'attempt 2' "$T/out" && ok "after a lost push the script retries and succeeds (attempt 2)" || { bad "race retry (rc=$rc)"; cat "$T/out" >&2; }
want="sha-$(printf '%s' "$C1" | cut -c1-7)"
[ "$(tick)" = "$want" ] && [ "$(sandbox)" = "guilhem-$want" ] && ok "both the caissa pin and the guilhem sandbox pin carry this build's sha after the retry"
agent="$(val deploy/charts/dispatcher/values.yaml | sed -nE 's/^agentImage: .*:(guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?).*/\1/p')"
[ "$agent" = "guilhem-$want" ] && ok "the dispatcher agentImage is pinned too" || bad "dispatcher agentImage is '$agent', want guilhem-$want"
ca="$(val deploy/charts/component-agents/values.yaml | grep -oE 'guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?' | head -1)"
[ "$ca" = "guilhem-$want" ] && ok "the component-agents sandbox image is pinned" || bad "component-agents image is '$ca'" || bad "pins after retry: tick=$(tick) sandbox=$(sandbox) want=$want"
rm -f "$T/remote.git/hooks/pre-receive"

# 2) a newer build pins; then the OLDER build arrives late and must not overwrite it
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 ) || { bad "pinning the newer commit failed"; cat "$T/out" >&2; }
new="sha-$(printf '%s' "$C2" | cut -c1-7)"; [ "$(tick)" = "$new" ] && ok "the newer build pins its sha" || bad "newer pin: $(tick)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C1" >"$T/out" 2>&1 ); 
grep -q 'newer commit' "$T/out" && [ "$(tick)" = "$new" ] && [ "$(sandbox)" = "guilhem-$new" ] && ok "an older build does not overwrite a newer pin" || bad "ordering guard: tick=$(tick) $(cat "$T/out")"

# 3) re-running the same build is a no-op
before="$(git -C "$T/remote.git" rev-parse main)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 )
[ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "re-running the same build changes nothing" || bad "re-run changed main"
bash scripts/ci-pin-images.sh notasha >/dev/null 2>&1 && bad "a non-sha argument was accepted" || ok "a non-sha argument is refused"

# 3a) the combined tag (Caissa#172): a Fondament sha adds `-<fondament7>` to every guilhem sandbox pin, a Fondament-only change
#     (same Caissa commit) yields a NEW tag, and the ordering guard still looks at the Caissa part only
F1="aaaaaaa1111111111111111111111111111111aa"; F2="bbbbbbb2222222222222222222222222222222bb"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F1" >"$T/out" 2>&1 ) || { bad "pin with a fondament sha failed"; cat "$T/out" >&2; }
c7="$(printf '%s' "$C2" | cut -c1-7)"
for f in guilhem component-agents; do
  v="$(val deploy/charts/$f/values.yaml | grep -oE 'guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?' | head -1)"
  [ "$v" = "guilhem-sha-$c7-aaaaaaa" ] && ok "$f carries the combined tag guilhem-sha-<caissa7>-<fondament7>" || bad "$f tag is '$v'"
done
v="$(val deploy/charts/dispatcher/values.yaml | sed -nE 's/^agentImage: .*:(guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?).*/\1/p')"
[ "$v" = "guilhem-sha-$c7-aaaaaaa" ] && ok "the dispatcher agentImage carries the combined tag" || bad "agentImage is '$v'"
[ "$(tick)" = "sha-$c7" ] && ok "the caissa image pin is the Caissa sha only" || bad "tick pin is $(tick)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F2" >"$T/out" 2>&1 ) || { bad "a Fondament-only change failed"; cat "$T/out" >&2; }
[ "$(sandbox)" = "guilhem-sha-$c7-bbbbbbb" ] && ok "a Fondament-only change (same Caissa commit) gives a NEW tag, so the pin changes" || bad "fondament-only: $(sandbox)"
before="$(git -C "$T/remote.git" rev-parse main)"; work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F2" >"$T/out" 2>&1 )
[ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "re-running the same Caissa+Fondament build changes nothing" || bad "same combined build changed main"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C1" "$F1" >"$T/out" 2>&1 )
[ "$(sandbox)" = "guilhem-sha-$c7-bbbbbbb" ] && grep -q 'newer commit' "$T/out" && ok "an OLDER Caissa build with another Fondament sha does not overwrite the newer pin" || bad "older caissa with fondament: $(sandbox) $(cat "$T/out")"
( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "notasha" >/dev/null 2>&1 ) && bad "a bad fondament sha was accepted" || ok "a non-sha fondament argument is refused"

# 3a3) argument edge cases (T2): an EMPTY second argument is an error (never "no fondament sha"), 7 and 8..39-character shas are
#      shortened to 7, combined-to-plain without the second argument replaces the combined tag, and an OLDER Caissa commit carrying a NEWER
#      Fondament sha is left alone on purpose (the Caissa ordering guard wins; the Fondament change rides the next Caissa build)
before="$(git -C "$T/remote.git" rev-parse main)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "" >"$T/out" 2>&1 ) && bad "an empty fondament argument was accepted" || { [ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && grep -q 'not a (short or full) commit sha' "$T/out" && ok "an empty second argument is refused and nothing is pushed"; } || bad "empty fond arg: $(cat "$T/out")"
for fa in "ddddddd" "dddddddeeeeeeee" "dddddddeeeeeeeeffffffffffffffffffffff"; do
  work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$fa" >"$T/out" 2>&1 ) || { bad "fondament arg '$fa' failed: $(cat "$T/out")"; continue; }
  [ "$(sandbox)" = "guilhem-sha-$c7-ddddddd" ] && ok "a ${#fa}-character fondament sha is shortened to 7" || bad "fond arg length ${#fa}: $(sandbox)"
done
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 ) || bad "a run without the second argument failed"
[ "$(sandbox)" = "guilhem-sha-$c7" ] && ok "without the second argument the combined tag is replaced by the plain Caissa tag" || bad "combined to plain: $(sandbox)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F2" >/dev/null 2>&1 ); before="$(git -C "$T/remote.git" rev-parse main)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C1" "ffffff9" >"$T/out" 2>&1 )
[ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && grep -q 'newer commit' "$T/out" && ok "an older Caissa commit with a newer Fondament sha is left alone (intended: the Caissa ordering guard wins)" || bad "older caissa + newer fondament: $(cat "$T/out")"

# 3a4) transition (T4): three files in three DIFFERENT states, none a Caissa-pinned combined tag (Fondament's stopgap wrote a plain
#      guilhem-sha-<fondament7>, the others are older plain/combined tags). Caissa's guard reads the caissa image pin, never these,
#      so one run replaces all three (never stuck, never fail-closed)
work; ( cd "$T/w" && sed -E 's/guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?/guilhem-sha-abbd15a/' deploy/charts/guilhem/values.yaml > g.n && mv g.n deploy/charts/guilhem/values.yaml \
  && sed -E 's/guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?/guilhem-sha-9202462/' deploy/charts/component-agents/values.yaml > c.n && mv c.n deploy/charts/component-agents/values.yaml \
  && sed -E 's/guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?/guilhem-sha-1234567-7654321/' deploy/charts/dispatcher/values.yaml > d.n && mv d.n deploy/charts/dispatcher/values.yaml \
  && git add -A && git commit -q -m "mixed states" && git push -q origin HEAD:main )
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F1" >"$T/out" 2>&1 ) || { bad "pinning over mixed states failed: $(cat "$T/out")"; }
for f in guilhem component-agents; do
  v="$(val deploy/charts/$f/values.yaml | grep -oE 'guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?' | head -1)"
  [ "$v" = "guilhem-sha-$c7-aaaaaaa" ] && ok "mixed-state $f is replaced by the combined tag" || bad "mixed-state $f is '$v'"
done
v="$(val deploy/charts/dispatcher/values.yaml | sed -nE 's/^agentImage: .*:(guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?).*/\1/p')"
[ "$v" = "guilhem-sha-$c7-aaaaaaa" ] && ok "the mixed-state dispatcher agentImage is replaced by the combined tag" || bad "mixed-state agentImage is '$v'"

# 3a5) (T3) a renamed key must still FAIL when a Fondament sha is given
for spec in "deploy/charts/guilhem/values.yaml:s/^image:/imageX:/" "deploy/charts/component-agents/values.yaml:s/^image:/imageX:/" "deploy/charts/dispatcher/values.yaml:s/^agentImage:/agentImageX:/"; do
  f="${spec%%:*}"; expr="${spec#*:}"
  work; good="$(git -C "$T/remote.git" rev-parse main)"; ( cd "$T/w" && sed -E "$expr" "$f" > "$f.n" && mv "$f.n" "$f" && git add -A && git commit -q -m mutate && git push -q origin HEAD:main )
  before="$(git -C "$T/remote.git" rev-parse main)"
  ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F2" >"$T/out" 2>&1 ) && bad "a missing pin key was accepted with a fondament sha ($f)" || { grep -q 'was found to pin' "$T/out" && [ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "a renamed key in $f fails with a fondament sha too, nothing pushed"; } || bad "missing-key (fond) for $f: $(cat "$T/out")"
  git -C "$T/remote.git" update-ref refs/heads/main "$good"
done

# 3a6) --guilhem-only (the Fondament-change rebuild): only the three guilhem tags move; the caissa image pins do not; a stale base is refused
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F1" >/dev/null 2>&1 ); work
occ_before="$(val deploy/charts/occitan/values.yaml | md5sum)"; disp_img_before="$(val deploy/charts/dispatcher/values.yaml | grep -v '^agentImage:' | md5sum)"
( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" "$F2" >"$T/out" 2>&1 ) || { bad "--guilhem-only failed: $(cat "$T/out")"; }
[ "$(sandbox)" = "guilhem-sha-$c7-bbbbbbb" ] && ok "--guilhem-only moves the guilhem tag to the new Fondament sha" || bad "guilhem-only tag: $(sandbox)"
[ "$(val deploy/charts/component-agents/values.yaml | grep -oE 'guilhem-sha-[0-9a-f]+(-[0-9a-f]+)?' | head -1)" = "guilhem-sha-$c7-bbbbbbb" ] && ok "--guilhem-only moves component-agents too" || bad "guilhem-only component-agents"
[ "$(val deploy/charts/occitan/values.yaml | md5sum)" = "$occ_before" ] && [ "$(val deploy/charts/dispatcher/values.yaml | grep -v '^agentImage:' | md5sum)" = "$disp_img_before" ] \
  && ok "--guilhem-only does not touch the caissa image pins (occitan values and the dispatcher image are unchanged)" || bad "--guilhem-only changed caissa image pins"
git -C "$T/remote.git" log -1 --format=%s main | grep -q 'update the guilhem image to' && ok "--guilhem-only has its own commit message" || bad "guilhem-only commit message: $(git -C "$T/remote.git" log -1 --format=%s main)"
before="$(git -C "$T/remote.git" rev-parse main)"; work; ( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" "$F2" >/dev/null 2>&1 )
[ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "re-running --guilhem-only with the same shas changes nothing" || bad "guilhem-only rerun changed main"
# stale base: the pinned caissa image is C2, so a build based on C1 is refused (fails, nothing pushed)
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C1" "ccccccc" >"$T/out" 2>&1 ) && bad "a stale base was pinned" || { grep -q 'stale base' "$T/out" && [ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "a stale base (the pinned caissa image moved) is refused loudly and nothing is pushed"; } || bad "stale base: $(cat "$T/out")"
( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" >"$T/out" 2>&1 ) && bad "--guilhem-only without a fondament sha was accepted" || ok "--guilhem-only without the fondament sha is refused"
( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" "" >"$T/out" 2>&1 ) && bad "--guilhem-only with an empty fondament sha was accepted" || ok "--guilhem-only with an empty fondament sha is refused"

# 3a7) --guilhem-only must not touch ANY caissa image pin, even when they are OLDER than the base (mutation: also calling pin-caissa-image.sh must fail
#      this test). Seed fargaWriteToken, matrixBootstrap, guilhem.caissaImage, the dispatcher image.tag and tickPoller (== the base) so that a
#      pin-caissa-image run would visibly change four of them; then every file is byte-identical except the guilhem `image:` lines.
git -C "$T/remote.git" update-ref refs/heads/main "$(git -C "$T/remote.git" rev-parse main)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F1" >/dev/null 2>&1 ); work
( cd "$T/w" && sed -E '/^fargaWriteToken:/,/^[a-zA-Z]/ s/^(  imageTag: ).*/\1sha-0000001/; /^matrixBootstrap:/,/^[a-zA-Z]/ s#^(  image: ghcr.io/miegjorn/caissa:).*#\1sha-0000002#' deploy/charts/occitan/values.yaml > o.n && mv o.n deploy/charts/occitan/values.yaml \
  && sed -E 's#^(  caissaImage: ghcr.io/miegjorn/caissa:).*#\1sha-0000003#' deploy/charts/guilhem/values.yaml > g.n && mv g.n deploy/charts/guilhem/values.yaml \
  && sed -E '/^image:/,/^[a-zA-Z]/ s/^(  tag: ).*/\1sha-0000004/' deploy/charts/dispatcher/values.yaml > d.n && mv d.n deploy/charts/dispatcher/values.yaml \
  && git add -A && git commit -q -m "older caissa pins" && git push -q origin HEAD:main )
snap() { for f in deploy/charts/occitan/values.yaml deploy/charts/guilhem/values.yaml deploy/charts/component-agents/values.yaml deploy/charts/dispatcher/values.yaml; do echo "== $f"; val "$f" | grep -v -E '^(image|agentImage): .*caissa-sandbox:guilhem-sha-'; done | md5sum; }
before_snap="$(snap)"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" "$F2" >"$T/out" 2>&1 ) || bad "--guilhem-only over older caissa pins failed: $(cat "$T/out")"
[ "$(snap)" = "$before_snap" ] && ok "--guilhem-only leaves every other line of all four values files byte-identical (older caissa pins stay older)" || bad "--guilhem-only changed a line other than the guilhem image tags"
[ "$(sandbox)" = "guilhem-sha-$c7-bbbbbbb" ] && ok "...and still moved the guilhem tag" || bad "guilhem-only did not move the tag over older pins"
# the same seeded state under a NORMAL pin DOES change those lines (so the check above can fail)
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F2" >/dev/null 2>&1 )
[ "$(snap)" != "$before_snap" ] && ok "(control) a normal pin does move the caissa image pins that --guilhem-only left alone" || bad "control: a normal pin changed nothing, the byte-identical check proves nothing"

# 3a8) the stale-base check re-runs INSIDE the retry loop: the first push is rejected, a push build pins tickPoller in between, attempt 2 fails
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" "$F1" >/dev/null 2>&1 )   # main: tick == C2
rm -rf "$T/other"; git clone -q "$T/remote.git" "$T/other" 2>/dev/null
cat > "$T/remote.git/hooks/pre-receive" <<HOOK
#!/bin/sh
if [ ! -e "$T/raced" ]; then
  : > "$T/raced"
  unset GIT_DIR GIT_QUARANTINE_PATH GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PUSH_OPTION_COUNT   # a hook runs inside the bare repo's environment
  ( cd "$T/other" && git pull -q origin main && sed -E '/^tickPoller:/,/^[a-zA-Z]/ s/^(  imageTag: )[^ #]+/\1sha-deadbee/' deploy/charts/occitan/values.yaml > o.n && mv o.n deploy/charts/occitan/values.yaml \
    && git add -A && git commit -q -m "a push build pinned tickPoller" && git push -q origin HEAD:main ) >/dev/null 2>&1
  echo "simulated race: a push build pinned in between" >&2; exit 1
fi
HOOK
chmod +x "$T/remote.git/hooks/pre-receive"; rm -f "$T/raced"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" "$F2" >"$T/out" 2>&1 ) && bad "a base that went stale between attempts was pinned" || { grep -q 'stale base' "$T/out" && grep -q 'now sha-deadbee' "$T/out" && ok "the stale-base check re-runs on attempt 2 and refuses (a push build pinned in between)"; } || bad "stale base in the retry loop: $(cat "$T/out")"
rm -f "$T/remote.git/hooks/pre-receive"
# an empty or renamed tickPoller key can never pass the stale-base check
for expr in 's/^tickPoller:/tickPollerX:/' '/^tickPoller:/,/^[a-zA-Z]/ s/^(  imageTag: )[^ #]+/\1latest/' '/^tickPoller:/,/^[a-zA-Z]/ s/^  imageTag: .*/  imageTag:/'; do
  work; good="$(git -C "$T/remote.git" rev-parse main)"; ( cd "$T/w" && sed -E "$expr" deploy/charts/occitan/values.yaml > o.n && mv o.n deploy/charts/occitan/values.yaml && git add -A && git commit -q -m mutate && git push -q origin HEAD:main )
  before="$(git -C "$T/remote.git" rev-parse main)"; work
  ( cd "$T/w" && bash scripts/ci-pin-images.sh --guilhem-only "$C2" "$F2" >"$T/out" 2>&1 ) && bad "--guilhem-only passed with a broken tickPoller key ($expr)" || { grep -q 'stale base check: tickPoller.imageTag is missing\|stale base' "$T/out" && [ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "a renamed/empty/non-sha tickPoller key refuses the guilhem-only pin and pushes nothing"; } || bad "broken tickPoller ($expr): $(cat "$T/out")"
  git -C "$T/remote.git" update-ref refs/heads/main "$good"
done

# 3b) a renamed key must FAIL the step (not silently stay on an old sha), and nothing is pushed
for spec in "deploy/charts/guilhem/values.yaml:s/^image:/imageX:/" "deploy/charts/component-agents/values.yaml:s/^image:/imageX:/" "deploy/charts/dispatcher/values.yaml:s/^agentImage:/agentImageX:/"; do
  f="${spec%%:*}"; expr="${spec#*:}"
  work; good="$(git -C "$T/remote.git" rev-parse main)"; ( cd "$T/w" && sed -E "$expr" "$f" > "$f.n" && mv "$f.n" "$f" && git add -A && git commit -q -m mutate && git push -q origin HEAD:main )
  before="$(git -C "$T/remote.git" rev-parse main)"
  ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 ) && bad "a missing pin key was accepted ($f)" || { grep -q 'was found to pin' "$T/out" && ok "a renamed key in $f fails the pin step loudly"; } || bad "missing-key handling for $f: $(cat "$T/out")"
  # restore the remote for the next case
  git -C "$T/remote.git" update-ref refs/heads/main "$good"
done

# 4) a commit that is NOT on main (a feature-branch run) must never be pinned or pushed
work; ( cd "$T/w" && git checkout -q -b feature && echo f > ff && git add ff && git commit -q -m feat && git rev-parse HEAD > "$T/cf" )
before="$(git -C "$T/remote.git" rev-parse main)"
( cd "$T/w" && bash scripts/ci-pin-images.sh "$(cat "$T/cf")" >"$T/out" 2>&1 ) && bad "a commit that is not on main was pinned" || { grep -q 'not an ancestor' "$T/out" && [ "$(git -C "$T/remote.git" rev-parse main)" = "$before" ] && ok "a commit that is not an ancestor of main is refused and main is untouched"; } || bad "non-ancestor handling: $(cat "$T/out")"

# 5) in a developer clone (no GITHUB_ACTIONS, no PIN_ALLOW_RESET) it refuses and leaves local work alone
work; ( cd "$T/w" && echo dirty >> f1 && env -u PIN_ALLOW_RESET -u GITHUB_ACTIONS bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 ) && bad "ran outside CI without PIN_ALLOW_RESET" || { grep -q 'refusing to run outside GitHub Actions' "$T/out" && grep -q dirty "$T/w/f1" && ok "outside CI it refuses and does not touch local work"; } || bad "dev-clone guard: $(cat "$T/out")"
( cd "$T/w" && git checkout -q f1 && GITHUB_ACTIONS=true env -u PIN_ALLOW_RESET bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 ) && ok "GITHUB_ACTIONS=true is accepted" || bad "GITHUB_ACTIONS=true refused: $(cat "$T/out")"

# 6) a shallow clone fails closed (the ordering guard needs history)
rm -rf "$T/ws"; git clone -q --depth 1 "file://$T/remote.git" "$T/ws" 2>/dev/null
( cd "$T/ws" && bash scripts/ci-pin-images.sh "$C2" >"$T/out" 2>&1 ) && bad "a shallow clone was accepted" || { grep -q 'shallow clone' "$T/out" && ok "a shallow clone fails closed"; } || bad "shallow handling: $(cat "$T/out")"
[ "$fail" -eq 0 ] && echo "ci-pin-images test: all good" || { echo "ci-pin-images test: FAILED" >&2; exit 1; }
