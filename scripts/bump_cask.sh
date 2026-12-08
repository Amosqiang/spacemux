#!/usr/bin/env bash
set -euo pipefail

# Updates Amosqiang/homebrew-tap Casks/spacemux.rb after a new GitHub Release tag (e.g. v0.4.4).
TAG="${1:?Usage: ./scripts/bump_cask.sh vX.Y.Z [path-to-homebrew-tap]}"
VER="${TAG#v}"
DEFAULT_TAP="$(brew --repository Amosqiang/tap 2>/dev/null || echo "../homebrew-tap")"
TAP_DIR="${2:-$DEFAULT_TAP}"
BASE_URL="https://github.com/Amosqiang/spacemux/releases/download/${TAG}"

ARM_SHA="$(curl -fsSL "${BASE_URL}/SHA256SUMS-arm64.txt" | grep "Spacemux-v${VER}-arm64.dmg" | awk '{print $1}')"
UNI_SHA="$(curl -fsSL "${BASE_URL}/SHA256SUMS-universal.txt" | grep "Spacemux-v${VER}-universal.dmg" | awk '{print $1}')"

if [ -z "$ARM_SHA" ] || [ -z "$UNI_SHA" ]; then
  echo "Error: could not read arm64 or universal SHA256 for ${TAG}" >&2
  exit 1
fi

CASK_FILE="$TAP_DIR/Casks/spacemux.rb"
python3 - "$CASK_FILE" "$VER" "$ARM_SHA" "$UNI_SHA" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
ver, arm_sha, uni_sha = sys.argv[2], sys.argv[3], sys.argv[4]
txt = path.read_text(encoding="utf-8")

def replace_block(src: str, block_name: str, new_ver: str, new_sha: str) -> str:
    pattern = re.compile(
        rf'({re.escape(block_name)}\s+do\s*\n\s*version\s+)"[^"]+"(\s*\n\s*sha256\s+)"[^"]+"',
        re.MULTILINE,
    )
    out, n = pattern.subn(rf'\g<1>"{new_ver}"\g<2>"{new_sha}"', src, count=1)
    if n != 1:
        raise RuntimeError(f"Could not update {block_name} block in {path}")
    return out

txt = replace_block(txt, "on_arm", ver, arm_sha)
txt = replace_block(txt, "on_intel", ver, uni_sha)
path.write_text(txt, encoding="utf-8")
PY

ruby -c "$CASK_FILE" >/dev/null
echo "Updated $CASK_FILE -> version ${VER} (arm64=${ARM_SHA}, universal=${UNI_SHA})"
