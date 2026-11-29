#!/usr/bin/env bash
# Derive the guilhem image tag and the shas the pin step needs (Caissa#172). ONE derivation, used by build.yml AND build-guilhem-dispatch.yml:
#
#   scripts/guilhem-tag.sh <caissa-full-sha> <fondament-checkout-dir>
#
# Writes to $GITHUB_OUTPUT: tag=guilhem-sha-<caissa7>-<fondament7>, caissa=<full>, caissa7=<7>, fondament=<full>.
# Both shas are validated, so an empty or malformed one fails the step instead of pushing `guilhem-sha-<c7>-` and pinning a tag that was
# never pushed. Nothing is written on failure.
set -euo pipefail
CAISSA="${1:?usage: guilhem-tag.sh <caissa-full-sha> <fondament-checkout-dir>}"
FDIR="${2:?usage: guilhem-tag.sh <caissa-full-sha> <fondament-checkout-dir>}"
OUT="${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
[[ "$CAISSA" =~ ^[0-9a-f]{40}$ ]] || { echo "error: the caissa sha is not a full commit sha" >&2; exit 1; }
FONDAMENT="$(git -C "$FDIR" rev-parse HEAD)"
[[ "$FONDAMENT" =~ ^[0-9a-f]{40}$ ]] || { echo "error: could not read the Fondament commit in '$FDIR'" >&2; exit 1; }
C7="$(printf '%s' "$CAISSA" | cut -c1-7)"; F7="$(printf '%s' "$FONDAMENT" | cut -c1-7)"
{
  echo "tag=guilhem-sha-${C7}-${F7}"
  echo "caissa=${CAISSA}"
  echo "caissa7=${C7}"
  echo "fondament=${FONDAMENT}"
} >> "$OUT"
