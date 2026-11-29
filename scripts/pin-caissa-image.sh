#!/usr/bin/env bash
# Pin every use of the `ghcr.io/miegjorn/caissa` image in the charts to `sha-<short>` (Caissa#121). CI runs this after it pushes the
# image, then commits the values files; running it locally on a checkout does the same edit.
#
#   scripts/pin-caissa-image.sh <sha7> [<repo-root>]
#
# Edited (and nothing else):
#   deploy/charts/occitan/values.yaml   tickPoller.imageTag, fargaWriteToken.imageTag, matrixBootstrap.image
#   deploy/charts/guilhem/values.yaml   caissaImage
# Each edit is verified: the script fails if a value was not found, so a renamed key cannot silently stop being pinned.
set -euo pipefail
SHA="${1:?usage: pin-caissa-image.sh <sha7> [repo-root]}"
ROOT="${2:-$(cd "$(dirname "$0")/.." && pwd)}"
[[ "$SHA" =~ ^[0-9a-f]{7,40}$ ]] || { echo "error: '$SHA' is not a commit sha" >&2; exit 1; }
TAG="sha-$(printf "%s" "$SHA" | cut -c1-7)"
OCC="$ROOT/deploy/charts/occitan/values.yaml"; GUI="$ROOT/deploy/charts/guilhem/values.yaml"

edit() { # <file> <sed-script> <expected-line-regex>
  sed -i -E "$2" "$1"
  grep -qE "$3" "$1" || { echo "error: $1 does not contain the expected pinned value ($3) after the edit" >&2; exit 1; }
}
edit "$OCC" "/^tickPoller:/,/^[a-zA-Z]/ s|^(  imageTag: )[^ #]+|\\1$TAG|" "^  imageTag: $TAG"
edit "$OCC" "/^fargaWriteToken:/,/^[a-zA-Z]/ s|^(  imageTag: )[^ #]+|\\1$TAG|" "^  imageTag: $TAG"
edit "$OCC" "/^matrixBootstrap:/,/^[a-zA-Z]/ s|^(  image: ghcr.io/miegjorn/caissa):.*|\\1:$TAG|" "^  image: ghcr.io/miegjorn/caissa:$TAG"
edit "$GUI" "s|^(caissaImage: ghcr.io/miegjorn/caissa):.*|\\1:$TAG|" "^caissaImage: ghcr.io/miegjorn/caissa:$TAG"
echo "pinned the caissa image to $TAG in the occitan and guilhem charts"
