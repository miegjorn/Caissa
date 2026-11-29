#!/usr/bin/env bash
# Runs the REAL "Compute the image tag" step of .github/workflows/build.yml (extracted, not copied) against throwaway repositories laid out
# like the build: a Caissa checkout with a sibling Fondament checkout (Caissa#172). A mutation of the step (wrong directory, no validation)
# changes what these cases see.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
fail=0; ok() { echo "ok:   $*"; }; bad() { echo "FAIL: $*" >&2; fail=1; }

# extract the run block of the step named "Compute the image tag"
python3 - "$SRC/.github/workflows/build.yml" > "$T/step.sh" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().split('\n')
i = next(n for n, l in enumerate(lines) if l.strip() == '- name: Compute the image tag')
j = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
indent = len(lines[j + 1]) - len(lines[j + 1].lstrip())
out = []
for l in lines[j + 1:]:
    if l.strip() and len(l) - len(l.lstrip()) < indent:
        break
    out.append(l[indent:] if l.strip() else '')
print('\n'.join(out))
PY
[ -s "$T/step.sh" ] || { echo "FAIL: could not extract the tag step from build.yml" >&2; exit 1; }

mkrepo() { rm -rf "$1"; git init -q "$1"; ( cd "$1" && echo x > f && git add f && git commit -q -m c ); }
mkdir -p "$T/ws"; mkrepo "$T/ws/Caissa"; mkrepo "$T/ws/Fondament"
C="$(git -C "$T/ws/Caissa" rev-parse HEAD)"; F="$(git -C "$T/ws/Fondament" rev-parse HEAD)"
short() { printf '%s' "$1" | cut -c1-7; }
run() { : > "$T/out"; ( cd "$T/ws/Caissa" && env GITHUB_OUTPUT="$T/out" bash "$T/step.sh" ) >"$T/log" 2>&1; }

run && rc=0 || rc=$?
[ "$rc" -eq 0 ] && grep -qx "tag=guilhem-sha-$(short "$C")-$(short "$F")" "$T/out" && ok "the tag is guilhem-sha-<caissa7>-<fondament7>, from the right directories" || { bad "tag output (rc=$rc): $(cat "$T/out" "$T/log")"; }
grep -qx "caissa=$C" "$T/out" && grep -qx "fondament=$F" "$T/out" && grep -qx "caissa7=$(short "$C")" "$T/out" && ok "the full shas and the 7-character caissa sha are output (one derivation)" || bad "sha outputs: $(cat "$T/out")"
# the two checkouts must really be the ones read: a different Fondament HEAD changes only the second part
( cd "$T/ws/Fondament" && echo y >> f && git commit -qam c2 ); F2="$(git -C "$T/ws/Fondament" rev-parse HEAD)"
run; grep -qx "tag=guilhem-sha-$(short "$C")-$(short "$F2")" "$T/out" && ok "a new Fondament commit changes the second part only" || bad "fondament change: $(cat "$T/out")"
# a missing Fondament checkout, or a non-repo, FAILS and outputs nothing (never a half tag)
mv "$T/ws/Fondament" "$T/ws/Fondament.gone"; run && bad "a missing Fondament checkout was accepted" || { [ ! -s "$T/out" ] && ok "a missing Fondament checkout fails and outputs nothing"; } || bad "missing fondament output: $(cat "$T/out")"
mkdir "$T/ws/Fondament"; run && bad "a non-repository Fondament directory was accepted" || { [ ! -s "$T/out" ] && ok "a Fondament directory that is not a repository fails and outputs nothing"; } || bad "non-repo output: $(cat "$T/out")"
rmdir "$T/ws/Fondament"; mv "$T/ws/Fondament.gone" "$T/ws/Fondament"

[ "$fail" -eq 0 ] && echo "build-guilhem tag step test: all good" || { echo "build-guilhem tag step test: FAILED" >&2; exit 1; }
