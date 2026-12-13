#!/usr/bin/env bash
set -euo pipefail

# Updates Amosqiang/homebrew-tap Casks/spacemux.rb after a new GitHub Release tag (e.g. v0.5.0).
TAG="${1:?Usage: ./scripts/bump_cask.sh vX.Y.Z [path-to-homebrew-tap]}"
VER="${TAG#v}"
DEFAULT_TAP="$(brew --repository Amosqiang/tap 2>/dev/null || echo "../homebrew-tap")"
TAP_DIR="${2:-$DEFAULT_TAP}"
BASE_URL="https://github.com/Amosqiang/spacemux/releases/download/${TAG}"

UNI_SHA="$(curl -fsSL "${BASE_URL}/SHA256SUMS-universal.txt" | grep "Spacemux-v${VER}-universal.dmg" | awk '{print $1}')"

if [ -z "$UNI_SHA" ]; then
  echo "Error: could not read universal SHA256 for ${TAG}" >&2
  exit 1
fi

CASK_FILE="$TAP_DIR/Casks/spacemux.rb"
python3 - "$CASK_FILE" "$VER" "$UNI_SHA" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
ver, uni_sha = sys.argv[2], sys.argv[3]
txt = path.read_text(encoding="utf-8")

txt, n1 = re.subn(r'^(\s*version\s+)"[^"]+"', rf'\g<1>"{ver}"', txt, count=1, flags=re.MULTILINE)
txt, n2 = re.subn(r'^(\s*sha256\s+)"[^"]+"', rf'\g<1>"{uni_sha}"', txt, count=1, flags=re.MULTILINE)
if n1 != 1 or n2 != 1:
    raise RuntimeError(f"Could not update universal version/sha256 in {path} (n1={n1}, n2={n2})")

path.write_text(txt, encoding="utf-8")
PY

ruby -c "$CASK_FILE" >/dev/null
echo "Updated $CASK_FILE -> version ${VER} (universal=${UNI_SHA})"
