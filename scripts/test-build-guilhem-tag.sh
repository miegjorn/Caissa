#!/usr/bin/env bash
# Offline tests of the three scripts behind the guilhem image pipeline (Caissa#172), run against throwaway repositories and a stub `docker`:
#   guilhem-tag.sh           the tag and the shas, ONE derivation for build.yml and build-guilhem-dispatch.yml
#   guilhem-dispatch-base.sh the base of a dispatch rebuild: the pinned caissa image's commit, never main's HEAD
#   image-tag-exists.sh      never overwrite an existing (mutable) tag
# The workflows only call these scripts (scripts/helm-check.sh asserts that), so what is tested here is what runs.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }
short() { printf '%s' "$1" | cut -c1-7; }
mkrepo() { rm -rf "$1"; git init -q "$1"; ( cd "$1" && echo x > f && git add f && git commit -q -m c ); }

# ── guilhem-tag.sh ──────────────────────────────────────────────────────────────────────────────────────────────
mkdir -p "$T/ws"; mkrepo "$T/ws/Caissa"; mkrepo "$T/ws/Fondament"
C="$(git -C "$T/ws/Caissa" rev-parse HEAD)"; F="$(git -C "$T/ws/Fondament" rev-parse HEAD)"
tag() { : > "$T/out"; ( cd "$T/ws/Caissa" && GITHUB_OUTPUT="$T/out" bash "$SRC/scripts/guilhem-tag.sh" "$@" ) >"$T/log" 2>&1; }

tag "$C" ../Fondament && rc=0 || rc=$?
[ "$rc" -eq 0 ] && grep -qx "tag=guilhem-sha-$(short "$C")-$(short "$F")" "$T/out" && ok "the tag is guilhem-sha-<caissa7>-<fondament7>, from the right directory" || bad "tag output (rc=$rc): $(cat "$T/out" "$T/log")"
grep -qx "caissa=$C" "$T/out" && grep -qx "fondament=$F" "$T/out" && grep -qx "caissa7=$(short "$C")" "$T/out" && ok "the full shas and caissa7 are output (one derivation)" || bad "sha outputs: $(cat "$T/out")"
( cd "$T/ws/Fondament" && echo y >> f && git commit -qam c2 ); F2="$(git -C "$T/ws/Fondament" rev-parse HEAD)"
tag "$C" ../Fondament; grep -qx "tag=guilhem-sha-$(short "$C")-$(short "$F2")" "$T/out" && ok "a new Fondament commit changes the second part only" || bad "fondament change: $(cat "$T/out")"
# the caissa sha is the ARGUMENT (main HEAD is not assumed): a different one changes the first part only
tag "1111111111111111111111111111111111111111" ../Fondament; grep -qx "tag=guilhem-sha-1111111-$(short "$F2")" "$T/out" && ok "the caissa part follows the argument, not the checkout's HEAD" || bad "caissa arg: $(cat "$T/out")"
for bad_c in "" "abc" "$(short "$C")" "${C}0" "ZZ$(printf '%s' "$C" | cut -c3-)"; do
  tag "$bad_c" ../Fondament && bad "a bad caissa sha '$bad_c' was accepted" || { [ ! -s "$T/out" ] && ok "a bad caissa sha ('$(printf '%s' "$bad_c" | cut -c1-12)') fails and outputs nothing"; } || bad "bad caissa sha output: $(cat "$T/out")"
done
mv "$T/ws/Fondament" "$T/ws/Fondament.gone"; tag "$C" ../Fondament && bad "a missing Fondament checkout was accepted" || { [ ! -s "$T/out" ] && ok "a missing Fondament checkout fails and outputs nothing"; } || bad "missing fondament output: $(cat "$T/out")"
mkdir "$T/ws/Fondament"; tag "$C" ../Fondament && bad "a non-repository Fondament directory was accepted" || { [ ! -s "$T/out" ] && ok "a Fondament directory that is not a repository fails and outputs nothing"; } || bad "non-repo output: $(cat "$T/out")"
rmdir "$T/ws/Fondament"; mv "$T/ws/Fondament.gone" "$T/ws/Fondament"

# ── guilhem-dispatch-base.sh ────────────────────────────────────────────────────────────────────────────────────
# a Caissa history: B (an image was built here, pinned), then a bot pin commit P (main's HEAD, no image)
mkrepo "$T/c"; B="$(git -C "$T/c" rev-parse HEAD)"; B7="$(short "$B")"
vals() { mkdir -p "$T/c/deploy/charts/occitan"; printf '%s\n' "$1" > "$T/c/deploy/charts/occitan/values.yaml"; }
vals "tickPoller:
  image: ghcr.io/miegjorn/caissa
  imageTag: sha-$B7 # CI writes sha-<sha> here on every main push
  replicas: 1
other:
  imageTag: sha-0000000"
( cd "$T/c" && git add -A && git commit -q -m "chore(ci): pin [skip ci]" ); P="$(git -C "$T/c" rev-parse HEAD)"
base() { : > "$T/out"; ( cd "$T/c" && GITHUB_OUTPUT="$T/out" bash "$SRC/scripts/guilhem-dispatch-base.sh" deploy/charts/occitan/values.yaml ) >"$T/log" 2>&1; }
base && rc=0 || rc=$?
[ "$rc" -eq 0 ] && grep -qx "base=$B" "$T/out" && grep -qx "base7=$B7" "$T/out" && ok "the base is the PINNED caissa image's commit" || bad "base output (rc=$rc): $(cat "$T/out" "$T/log")"
! grep -qx "base=$P" "$T/out" && ok "the base is NOT main's HEAD (the bot pin commit)" || bad "base resolved to HEAD"
for mut in 's/^tickPoller:/tickPollerX:/' 's/^  imageTag: sha-[0-9a-f]*/  imageTag: latest/' 's/^  imageTag: sha-[0-9a-f]*/  imageTag: sha-abc/' 's/^  imageTag: sha-[0-9a-f]*/  imageTag: sha-deadbee/' 's/^  imageTag: sha-[0-9a-f]*/  imageTag: /'; do
  sed -E "$mut" "$T/c/deploy/charts/occitan/values.yaml" > "$T/c/v.n"; cp "$T/c/deploy/charts/occitan/values.yaml" "$T/c/v.bak"; mv "$T/c/v.n" "$T/c/deploy/charts/occitan/values.yaml"
  base && bad "a bad tickPoller pin ('$mut') was accepted" || { [ ! -s "$T/out" ] && ok "a missing, renamed, non-sha, short or unknown-commit tickPoller pin fails and outputs nothing ($mut)"; } || bad "bad pin output: $(cat "$T/out")"
  mv "$T/c/v.bak" "$T/c/deploy/charts/occitan/values.yaml"
done

# ── image-tag-exists.sh (stub docker) ───────────────────────────────────────────────────────────────────────────
mkdir -p "$T/bin"
cat > "$T/bin/docker" <<'STUB'
#!/bin/sh
[ "$1" = manifest ] && [ "$2" = inspect ] || { echo "unexpected docker call: $*" >&2; exit 9; }
case "${STUB_DOCKER:-}" in
  exists) echo '{}'; exit 0 ;;
  missing) echo "no such manifest: $3" >&2; exit 1 ;;
  unknown) echo "manifest unknown" >&2; exit 1 ;;
  denied) echo "unauthorized: authentication required" >&2; exit 1 ;;
  net) echo "dial tcp: lookup ghcr.io: no such host" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/bin/docker"
ex() { : > "$T/out"; PATH="$T/bin:$PATH" GITHUB_OUTPUT="$T/out" STUB_DOCKER="$1" bash "$SRC/scripts/image-tag-exists.sh" "${2-ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-1234567-abcdef0}" >"$T/log" 2>&1; }
ex exists && grep -qx 'exists=true' "$T/out" && ok "an existing tag is reported (the caller skips build and push)" || bad "exists: $(cat "$T/out" "$T/log")"
for m in missing unknown; do ex $m && grep -qx 'exists=false' "$T/out" && ok "'$m' means the tag is absent" || bad "$m: $(cat "$T/out" "$T/log")"; done
for m in denied net; do ex $m && bad "a $m error was read as an answer" || { [ ! -s "$T/out" ] && ok "a $m error FAILS (guessing 'absent' would overwrite an existing tag)"; } || bad "$m output: $(cat "$T/out")"; done
for r in "" "nocolon" "ghcr.io/x:y z" "ghcr.io/x:a;b"; do ex exists "$r" && bad "a bad reference '$r' was accepted" || ok "a malformed image reference ('$r') is refused"; done

[ "$fail" -eq 0 ] && echo "guilhem pipeline scripts test: all good" || { echo "guilhem pipeline scripts test: FAILED" >&2; exit 1; }
