#!/usr/bin/env bash
# Does an image tag already exist in the registry? (Caissa#172: the guilhem tag is mutable and the image is not reproducible, so a re-run for the
# same commits would overwrite the tag with a DIFFERENT image while the pin diff is empty and nothing rolls.) If it exists, the caller skips the
# build and the push and goes straight to the idempotent pin.
#
#   scripts/image-tag-exists.sh <image:tag>        writes exists=true|false to $GITHUB_OUTPUT
#
# `docker manifest inspect`: success = exists; "no such manifest"/"manifest unknown"/"not found" = absent; ANY other failure (auth, network) fails the
# step, because guessing "absent" there would overwrite an existing tag.
set -euo pipefail
REF="${1:?usage: image-tag-exists.sh <image:tag>}"
OUT="${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"
[[ "$REF" =~ ^[a-z0-9./_-]+:[A-Za-z0-9._-]+$ ]] || { echo "error: '$REF' is not an image:tag reference" >&2; exit 1; }
if err="$(docker manifest inspect "$REF" 2>&1 >/dev/null)"; then
  echo "$REF already exists in the registry: no rebuild, no push, pin only"
  echo "exists=true" >> "$OUT"
elif grep -qiE 'no such manifest|manifest unknown|not found' <<<"$err"; then
  echo "$REF does not exist yet"
  echo "exists=false" >> "$OUT"
else
  echo "error: could not tell whether $REF exists: $(printf '%s' "$err" | head -c 200)" >&2
  exit 1
fi
