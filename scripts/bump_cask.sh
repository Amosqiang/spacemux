#!/usr/bin/env bash
set -euo pipefail

# Updates Amosqiang/homebrew-tap Casks/spacemux.rb after a new GitHub Release tag (e.g. v0.2.0).
TAG="${1:?Usage: ./scripts/bump_cask.sh vX.Y.Z [path-to-homebrew-tap]}"
VER="${TAG#v}"
TAP_DIR="${2:-../homebrew-tap}"

SUM_LINE="$(gh release download "$TAG" --repo Amosqiang/spacemux -p "SHA256SUMS-universal.txt" -O - | grep "Spacemux-v${VER}-universal.dmg")"
SHA="$(echo "$SUM_LINE" | awk '{print $1}')"

if [ -z "$SHA" ]; then
  echo "Error: could not read SHA256 for Spacemux-v${VER}-universal.dmg" >&2
  exit 1
fi

CASK_FILE="$TAP_DIR/Casks/spacemux.rb"
sed -i '' -E "s/version \"[^\"]+\"/version \"${VER}\"/" "$CASK_FILE"
sed -i '' -E "s/sha256 \"[^\"]+\"/sha256 \"${SHA}\"/" "$CASK_FILE"

echo "Updated $CASK_FILE -> version ${VER} (${SHA})"
