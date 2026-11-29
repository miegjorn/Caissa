#!/usr/bin/env bash
# Ordered, race-safe image pin (Caissa#163). Run by action.yml from a checkout of Caissa's main (full history not needed).
#
# Env (set by action.yml):
#   PIN_SERVICE_REPO   owner/name of the repo whose build is being pinned (for the compare API)
#   PIN_SHA            full 40-char commit sha of that build
#   PIN_VALUES_PATH        dotted path of the scalar to pin, e.g. farga.imageTag  
#   PIN_FILE           values file, relative to the checkout
#   PIN_SCOPE          conventional-commit scope, e.g. farga  ->  "chore(farga): deploy sha-<7>"
#   PIN_VALUE_TEMPLATE the value to write, `%s` = the 7-char sha (default `sha-%s`)
#   PIN_ATTEMPTS       push attempts (default 5)
#   PIN_ALLOW_UNKNOWN  1 = a pinned value that is not a commit of the service repo (or has no sha) may be overwritten
#   GH_TOKEN           token for `gh api` (compare)
# Test hooks: PIN_REMOTE (origin) / PIN_BRANCH (main) / PIN_SLEEP (base seconds between attempts, default 2).
#
# Behaviour, each point covered by scripts/test-pin-image-action.sh:
# - every attempt starts from the remote's CURRENT main (fetch + reset --hard), so a lost push race loses no edit;
# - ordering guard: the pinned commit is compared with this build via the service repo's compare API. `ahead`/`identical` pins;
#   `behind`/`diverged` leaves the pin alone and exits 0. An UNKNOWN pinned commit (not in the service repo, or no sha in the
#   value) FAILS rather than overwrites, unless PIN_ALLOW_UNKNOWN=1 (first pin of a placeholder);
# - a missing/renamed key fails (never creates one); the edit is verified after writing;
# - no concurrency group is needed or wanted: every attempt restarts from main and re-checks ancestry, so overlapping jobs converge on the
#   newest pin, and a group's single pending slot can drop a newer job. See README.md ("Concurrency").
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${PIN_SERVICE_REPO:?}" "${PIN_SHA:?}" "${PIN_VALUES_PATH:?}" "${PIN_FILE:?}" "${PIN_SCOPE:?}"
[[ "$PIN_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "error: PIN_SHA is not a full commit sha" >&2; exit 1; }
[[ "$PIN_SERVICE_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "error: PIN_SERVICE_REPO is not owner/name" >&2; exit 1; }
[[ "$PIN_SCOPE" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: PIN_SCOPE has unexpected characters" >&2; exit 1; }
# This script hard-resets the checkout to the remote and pushes: CI only (a developer clone would lose local work).
[[ "${GITHUB_ACTIONS:-}" == "true" || "${PIN_ALLOW_RESET:-}" == "1" ]] \
  || { echo "error: refusing to run outside GitHub Actions (it hard-resets the checkout); set PIN_ALLOW_RESET=1 if you really mean it" >&2; exit 1; }
REMOTE="${PIN_REMOTE:-origin}"; BRANCH="${PIN_BRANCH:-main}"; ATTEMPTS="${PIN_ATTEMPTS:-5}"; SLEEP="${PIN_SLEEP:-2}"
[[ "$ATTEMPTS" =~ ^[1-9][0-9]?$ ]] || { echo "error: PIN_ATTEMPTS must be 1..99" >&2; exit 1; }
SHORT="${PIN_SHA:0:7}"
TEMPLATE="${PIN_VALUE_TEMPLATE:-sha-%s}"
[[ "$TEMPLATE" == *%s* ]] || { echo "error: PIN_VALUE_TEMPLATE must contain %s" >&2; exit 1; }
NEW="${TEMPLATE//%s/$SHORT}"
scalar() { python3 -I "$HERE/yaml_scalar.py" "$@"; }

git config user.email >/dev/null 2>&1 || git config user.email "ci@miegjorn.dev"
git config user.name  >/dev/null 2>&1 || git config user.name  "Occitan CI"

for attempt in $(seq 1 "$ATTEMPTS"); do
  git fetch -q "$REMOTE" "$BRANCH"
  git reset -q --hard "$REMOTE/$BRANCH"

  CUR="$(scalar get "$PIN_FILE" "$PIN_VALUES_PATH")" || { echo "error: $PIN_FILE: '$PIN_VALUES_PATH' not found or ambiguous (renamed key?); nothing was changed" >&2; exit 1; }
  if [ "$CUR" = "$NEW" ]; then echo "already pinned to $NEW"; exit 0; fi

  CUR_SHA="$(printf '%s' "$CUR" | sed -nE 's/.*sha-([0-9a-f]{7,40}).*/\1/p')"
  if [ -z "$CUR_SHA" ]; then
    [ "${PIN_ALLOW_UNKNOWN:-0}" = "1" ] || { echo "error: the current pin '$CUR' has no sha to compare; refusing to overwrite it (PIN_ALLOW_UNKNOWN=1 to allow the first pin)" >&2; exit 1; }
  else
    if OUT="$(gh api "repos/${PIN_SERVICE_REPO}/compare/${CUR_SHA}...${PIN_SHA}" --jq .status 2>&1)"; then
      STATUS="$OUT"
    elif grep -qE 'HTTP (404|422)|No commit found|Not Found' <<<"$OUT"; then
      STATUS="unknown-commit"
    else
      echo "error: cannot compare $CUR_SHA with $PIN_SHA: $OUT" >&2; exit 1
    fi
    case "$STATUS" in
      ahead|identical) ;;
      behind|diverged)
        echo "Caissa already pins $CUR, which is newer than (or unrelated to) $NEW ($STATUS); leaving it alone"; exit 0 ;;
      unknown-commit)
        [ "${PIN_ALLOW_UNKNOWN:-0}" = "1" ] || { echo "error: pinned commit $CUR_SHA is not a commit of $PIN_SERVICE_REPO; refusing to overwrite it (PIN_ALLOW_UNKNOWN=1 to allow)" >&2; exit 1; } ;;
      *) echo "error: unexpected compare status '$STATUS'" >&2; exit 1 ;;
    esac
  fi

  scalar set "$PIN_FILE" "$PIN_VALUES_PATH" "$NEW"
  [ "$(scalar get "$PIN_FILE" "$PIN_VALUES_PATH")" = "$NEW" ] || { echo "error: $PIN_FILE: '$PIN_VALUES_PATH' was not updated" >&2; exit 1; }
  git add -- "$PIN_FILE"
  if git diff --staged --quiet; then echo "already pinned to $NEW"; exit 0; fi
  git commit -q -m "chore($PIN_SCOPE): deploy sha-$SHORT"
  if git push -q "$REMOTE" "HEAD:$BRANCH"; then echo "pinned $NEW (attempt $attempt)"; exit 0; fi
  echo "push failed (attempt $attempt): $BRANCH moved; retrying from its current state" >&2
  sleep $((attempt * SLEEP))
done
echo "error: could not push the image pin after $ATTEMPTS attempts" >&2
exit 1
