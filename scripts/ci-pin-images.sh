#!/usr/bin/env bash
# CI step (Caissa#121): pin the chart image tags to the commit whose images were just pushed, commit, and push to main with a bounded retry.
#
#   scripts/ci-pin-images.sh [--guilhem-only] <full-caissa-sha> [<fondament-sha>]   run from the root of a checkout of main (full history: fetch-depth 0)
#
#   --guilhem-only (the Fondament-change rebuild, Caissa#172): pin ONLY the three guilhem sandbox tags; the `caissa` image pins
#   (tickPoller, fargaWriteToken, matrixBootstrap, guilhem.caissaImage, dispatcher image) are NOT touched, so nothing but Guilhem and what
#   shares its image rolls. The caissa sha is then the BASE the image was built from and must still be the pinned caissa image (see below);
#   the Fondament sha is required.
#
#   With the optional Fondament sha (full or at least 7 characters) the guilhem sandbox tag is `guilhem-sha-<caissa7>-<fondament7>`:
#   a Fondament-only change then yields a NEW tag, so the pin changes and Guilhem rolls (Caissa#172). Without it the tag is
#   `guilhem-sha-<caissa7>` as before. The ordering guard looks at the Caissa part only (the `caissa` image pin), which is a commit of THIS repo.
#
# - Guilhem sandbox image tags (`caissa-sandbox:guilhem-sha-*`: guilhem, component-agents, dispatcher `agentImage`; each pin is verified) and the `caissa` image pins (scripts/pin-caissa-image.sh) are applied INSIDE the
#   retry loop: after a lost push race the working tree is reset to origin/main and everything is redone, so no edit is dropped.
# - Ordering guard: if main already pins a commit that is a DESCENDANT of this one, a slower, older build must not overwrite it; the step
#   exits 0 without changing anything.
# - Test hook: PIN_REMOTE (default origin) and PIN_BRANCH (default main) let a test point it at a local bare repository.
set -euo pipefail
# First line of stdin, reading ALL of it. `... | head -1` under `set -o pipefail` can make the PRODUCER die of SIGPIPE (exit 141) when it writes after
# `head` has exited; the substitution then fails and `set -e` aborts the script silently (Caissa#169). This never closes the pipe early.
first_line() { local s; s="$(cat)"; printf '%s' "${s%%$'\n'*}"; }
GUILHEM_ONLY=0
if [[ "${1:-}" == "--guilhem-only" ]]; then GUILHEM_ONLY=1; shift; fi
FULL="${1:?usage: ci-pin-images.sh [--guilhem-only] <full-caissa-sha> [<fondament-sha>]}"
[[ "$GUILHEM_ONLY" -eq 0 || $# -ge 2 ]] || { echo "error: --guilhem-only needs the fondament sha as the second argument" >&2; exit 1; }
FOND=""
if [[ $# -ge 2 ]]; then   # an EMPTY second argument is an error, never "no Fondament sha" (it would pin a tag that was never pushed)
  [[ "$2" =~ ^[0-9a-f]{7,40}$ ]] || { echo "error: '$2' is not a (short or full) commit sha" >&2; exit 1; }
  FOND="$(printf '%s' "$2" | cut -c1-7)"
fi
[[ "$FULL" =~ ^[0-9a-f]{40}$ ]] || { echo "error: '$FULL' is not a full commit sha" >&2; exit 1; }
SHA="$(printf '%s' "$FULL" | cut -c1-7)"
REMOTE="${PIN_REMOTE:-origin}"; BRANCH="${PIN_BRANCH:-main}"
# This script does `git reset --hard` and pushes to main: it is for the CI checkout only. In a developer clone it would destroy local work.
[[ "${GITHUB_ACTIONS:-}" == "true" || "${PIN_ALLOW_RESET:-}" == "1" ]] || { echo "error: refusing to run outside GitHub Actions (it hard-resets the checkout); set PIN_ALLOW_RESET=1 if you really mean it" >&2; exit 1; }
# The ordering guard needs history: fail closed rather than silently turning it off.
[[ "$(git rev-parse --is-shallow-repository)" == "false" ]] || { echo "error: shallow clone: the ordering guard needs full history (checkout fetch-depth: 0)" >&2; exit 1; }
FILES=(deploy/charts/guilhem/values.yaml deploy/charts/component-agents/values.yaml deploy/charts/occitan/values.yaml deploy/charts/dispatcher/values.yaml)

# Pin one `caissa-sandbox:guilhem-sha-*` reference and VERIFY it: exactly one line `<key><image>:guilhem-sha-<SHA>` must exist afterwards, so a renamed or
# removed key fails the step loudly instead of silently staying on an old sha (Caissa#144).
sandbox_pin() { # <file> <key, e.g. "image: ">
  local f="$1" key="$2" img="ghcr.io/miegjorn/caissa-sandbox:guilhem-sha-" want="$SHA${FOND:+-$FOND}"
  # the current value may be `<sha>` or `<sha>-<sha>`; both are replaced by the wanted one
  sed -E "s|^(${key})${img}[0-9a-f]+(-[0-9a-f]+)?|\\1${img}${want}|" "$f" > "$f.tmp" && cat "$f.tmp" > "$f"; rm -f "$f.tmp"
  [[ "$(grep -cE "^${key}${img}${want}([^0-9a-f-]|\$)" "$f")" -eq 1 ]] \
    || { echo "error: $f: no line '${key}${img}<sha>' was found to pin (renamed or removed key?)" >&2; return 1; }
}

apply_pins() {
  sandbox_pin deploy/charts/guilhem/values.yaml "image: "
  sandbox_pin deploy/charts/component-agents/values.yaml "image: "
  sandbox_pin deploy/charts/dispatcher/values.yaml "agentImage: "      # the dispatched Jobs' agent image (was never pinned by CI)
  [[ "$GUILHEM_ONLY" -eq 1 ]] || bash scripts/pin-caissa-image.sh "$SHA" >/dev/null
}

# --guilhem-only: the image was built FROM the caissa image pinned when the build started; if that pin has moved since, the base is stale (a
# newer Caissa build is in flight or done and brings its own Fondament). Refuse loudly rather than pin an image whose base is no longer deployed.
stale_base() {
  local cur
  cur="$(sed -nE '/^tickPoller:/,/^[a-zA-Z]/ s/^  imageTag: sha-([0-9a-f]{7,40}).*/\1/p' deploy/charts/occitan/values.yaml | first_line)"
  [[ "$cur" == "$SHA" ]] && return 1
  if [[ -z "$cur" ]]; then
    echo "error: stale base check: tickPoller.imageTag is missing or is not a sha-<hex> value in deploy/charts/occitan/values.yaml (renamed key?); not pinning." >&2
  else
    echo "error: stale base: the build used caissa sha-$SHA but the pinned caissa image is now sha-$cur; not pinning. Re-run the rebuild (it will use the new base)." >&2
  fi
  return 0
}

# Is the commit currently pinned on main a descendant of ours? (then we are the older build and must not overwrite it)
newer_pin_exists() {
  local cur
  cur="$(sed -nE '/^tickPoller:/,/^[a-zA-Z]/ s/^  imageTag: sha-([0-9a-f]{7,40}).*/\1/p' deploy/charts/occitan/values.yaml | first_line)"
  [[ -n "$cur" && "$cur" != "$SHA" ]] || return 1
  git cat-file -e "$cur^{commit}" 2>/dev/null || return 1
  git merge-base --is-ancestor "$FULL" "$cur"
}

git config user.name "caissa-ci" >/dev/null 2>&1 || true
git config user.email "ci@miegjorn.dev" >/dev/null 2>&1 || true
for attempt in 1 2 3 4 5; do
  git fetch -q "$REMOTE" "$BRANCH"
  git reset -q --hard "$REMOTE/$BRANCH"
  # Only a commit that is already part of main may be pinned (a build from a feature branch, e.g. workflow_dispatch, must never reach main).
  git merge-base --is-ancestor "$FULL" "$REMOTE/$BRANCH" || { echo "error: $FULL is not an ancestor of $REMOTE/$BRANCH; refusing to pin it" >&2; exit 1; }
  if [[ "$GUILHEM_ONLY" -eq 1 ]]; then
    if stale_base; then exit 1; fi
  elif newer_pin_exists; then echo "main already pins a newer commit than $SHA; leaving it alone"; exit 0; fi
  apply_pins
  git add "${FILES[@]}"
  if git diff --staged --quiet; then echo "nothing to change (already pinned to $SHA)"; exit 0; fi
  if [[ "$GUILHEM_ONLY" -eq 1 ]]; then msg="chore(ci): update the guilhem image to sha-$SHA (fondament $FOND) [skip ci]"
  else msg="chore(ci): update guilhem and caissa images to sha-$SHA${FOND:+ (fondament $FOND)} [skip ci]"; fi
  git commit -q -m "$msg"
  if git push -q "$REMOTE" "HEAD:$BRANCH"; then echo "pinned the images to sha-$SHA (attempt $attempt)"; exit 0; fi
  echo "push failed (attempt $attempt): main moved; resetting to $REMOTE/$BRANCH and redoing the edits" >&2
  sleep $((attempt * 2))
done
echo "could not push the image pin after 5 attempts" >&2; exit 1
