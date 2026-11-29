#!/usr/bin/env bash
# Offline test of scripts/ci-pin-images.sh against a local bare repository (Caissa#121): a lost push race redoes ALL edits (guilhem sandbox
# tag included), an older build never overwrites a newer pin, and a re-run is a no-op.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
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
sandbox() { val deploy/charts/guilhem/values.yaml | grep -oE 'guilhem-sha-[0-9a-f]+' | head -1; }

# 1) a lost push race: the first push is rejected by a pre-receive hook, the script redoes everything and succeeds
cat > "$T/remote.git/hooks/pre-receive" <<HOOK
#!/bin/sh
if [ ! -e "$T/rejected-once" ]; then : > "$T/rejected-once"; echo "simulated race: main moved" >&2; exit 1; fi
HOOK
chmod +x "$T/remote.git/hooks/pre-receive"
work; ( cd "$T/w" && bash scripts/ci-pin-images.sh "$C1" >"$T/out" 2>&1 ) && rc=0 || rc=$?
[ "$rc" -eq 0 ] && grep -q 'attempt 2' "$T/out" && ok "after a lost push the script retries and succeeds (attempt 2)" || { bad "race retry (rc=$rc)"; cat "$T/out" >&2; }
want="sha-$(printf '%s' "$C1" | cut -c1-7)"
[ "$(tick)" = "$want" ] && [ "$(sandbox)" = "guilhem-$want" ] && ok "both the caissa pin and the guilhem sandbox pin carry this build's sha after the retry" || bad "pins after retry: tick=$(tick) sandbox=$(sandbox) want=$want"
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
[ "$fail" -eq 0 ] && echo "ci-pin-images test: all good" || { echo "ci-pin-images test: FAILED" >&2; exit 1; }
