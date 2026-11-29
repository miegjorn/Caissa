#!/usr/bin/env bash
# Pin every use of the `ghcr.io/miegjorn/caissa` image in the charts to `sha-<short>` (Caissa#121). CI runs this after it pushes the
# image, then commits the values files; running it locally on a checkout does the same edit.
#
#   scripts/pin-caissa-image.sh <sha7> [<repo-root>]
#
# Edited (and nothing else):
#   deploy/charts/occitan/values.yaml     tickPoller.imageTag, fargaWriteToken.imageTag, matrixBootstrap.image (no template consumes the
#                                         last one today; pinned anyway so a future consumer cannot float)
#   deploy/charts/guilhem/values.yaml     caissaImage
#   deploy/charts/dispatcher/values.yaml  image.tag
# Each edit is verified INSIDE its own block (not file-wide): the script fails if the value was not found in that block, so a renamed key
# cannot silently stop being pinned just because another block happens to contain the same text.
set -euo pipefail
SHA="${1:?usage: pin-caissa-image.sh <sha7> [repo-root]}"
ROOT="${2:-$(cd "$(dirname "$0")/.." && pwd)}"
[[ "$SHA" =~ ^[0-9a-f]{7,40}$ ]] || { echo "error: '$SHA' is not a commit sha" >&2; exit 1; }
TAG="sha-$(printf '%s' "$SHA" | cut -c1-7)"
OCC="$ROOT/deploy/charts/occitan/values.yaml"; GUI="$ROOT/deploy/charts/guilhem/values.yaml"; DSP="$ROOT/deploy/charts/dispatcher/values.yaml"

# edit <file> <block-start-regex> <sed-substitution inside the block> <expected-line-regex inside the block>
edit() {
  local file="$1" start="$2" subst="$3" expect="$4" tmp
  tmp="$(mktemp)"
  # BSD- and GNU-safe: no `sed -i`; the substitution is confined to the block that starts at <start> and ends at the next top-level key.
  sed -E "/$start/,/^[a-zA-Z]/ $subst" "$file" > "$tmp" && cat "$tmp" > "$file"; rm -f "$tmp"
  awk -v start="$start" -v expect="$expect" '
    $0 ~ start {inb=1; next}
    inb && /^[a-zA-Z]/ {inb=0}
    inb && $0 ~ expect {found++}
    END {exit(found==1 ? 0 : 1)}' "$file" \
    || { echo "error: $file: expected exactly one '$expect' inside the block '$start' after the edit" >&2; exit 1; }
}
edit "$OCC" '^tickPoller:' "s|^(  imageTag: )[^ #]+|\\1$TAG|" "^  imageTag: $TAG"
edit "$OCC" '^fargaWriteToken:' "s|^(  imageTag: )[^ #]+|\\1$TAG|" "^  imageTag: $TAG"
edit "$OCC" '^matrixBootstrap:' "s|^(  image: ghcr.io/miegjorn/caissa):.*|\\1:$TAG|" "^  image: ghcr.io/miegjorn/caissa:$TAG"
edit "$DSP" '^image:' "s|^(  tag: )[^ #]+|\\1$TAG|" "^  tag: $TAG"
# guilhem: a single top-level key (no block)
sed -E "s|^(caissaImage: ghcr.io/miegjorn/caissa):.*|\\1:$TAG|" "$GUI" > "$GUI.tmp" && cat "$GUI.tmp" > "$GUI"; rm -f "$GUI.tmp"
[[ "$(grep -cE "^caissaImage: ghcr.io/miegjorn/caissa:$TAG\$" "$GUI")" -eq 1 ]] || { echo "error: $GUI: caissaImage was not pinned" >&2; exit 1; }
echo "pinned the caissa image to $TAG in the occitan, guilhem and dispatcher charts"
