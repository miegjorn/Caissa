#!/usr/bin/env bash
# The BASE of a guilhem rebuild for a Fondament change (Caissa#172): the commit of the caissa image that is currently pinned, never main's HEAD
# (usually a bot pin commit that has no image).
#
#   scripts/guilhem-dispatch-base.sh <occitan-values-file>     run from a full-history checkout of Caissa main
#
# Reads `tickPoller.imageTag`, which must be exactly `sha-<7 hex>`, resolves it to a full commit of THIS checkout, and writes to $GITHUB_OUTPUT:
# base=<full sha>, base7=<7>. A missing or renamed key, an empty or non-sha value, or a commit that is not in the checkout all FAIL; nothing is written.
set -euo pipefail
FILE="${1:?usage: guilhem-dispatch-base.sh <values-file>}"
OUT="${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
TAG="$(sed -nE '/^tickPoller:/,/^[a-zA-Z]/ s/^  imageTag: (sha-[0-9a-f]{7})( .*)?$/\1/p' "$FILE" | head -1)"
[[ "$TAG" =~ ^sha-[0-9a-f]{7}$ ]] || { echo "error: could not read tickPoller.imageTag as sha-<7 hex> from $FILE (missing, renamed or not a sha)" >&2; exit 1; }
BASE="$(git rev-parse --verify "${TAG#sha-}^{commit}")" || { echo "error: the pinned caissa image $TAG is not a commit of this checkout" >&2; exit 1; }
[[ "$BASE" =~ ^[0-9a-f]{40}$ ]] || { echo "error: could not resolve $TAG" >&2; exit 1; }
echo "pinned caissa image: $TAG (commit $BASE)"
{ echo "base=${BASE}"; echo "base7=${TAG#sha-}"; } >> "$OUT"
