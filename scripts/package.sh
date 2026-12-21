#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-0.5.4}"
ARCH_LABEL="${2:-universal}"
BIN_PATH="${3:-target/release/spacemux}"

APP_NAME="Spacemux.app"
DIST_DIR="$ROOT/dist"
APP_DIR="$DIST_DIR/$APP_NAME"
DMG_STAGE="$DIST_DIR/_dmg_stage"

rm -rf "$APP_DIR" "$DMG_STAGE"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

if [ ! -f "$ROOT/assets/AppIcon.icns" ]; then
  swift "$ROOT/scripts/generate_icon.swift" "$ROOT/assets/AppIcon.icns"
fi

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/spacemux"
chmod +x "$APP_DIR/Contents/MacOS/spacemux"
cp "$ROOT/assets/Info.plist" "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "$APP_DIR/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${VERSION}" "$APP_DIR/Contents/Info.plist"
cp "$ROOT/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# Prefer a stable code-signing identity so macOS 27.3+ TCC (System & App Protection Override)
# does not reset permissions on every rebuild. Set CODESIGN_IDENTITY or create a self-signed
# "Spacemux Local Dev" certificate in Keychain Access; falls back to ad-hoc "-" otherwise.
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"Spacemux Local Dev"'; then
    SIGN_ID="Spacemux Local Dev"
  elif security find-identity -v -p codesigning 2>/dev/null | grep -q '"Spacemux Dev"'; then
    SIGN_ID="Spacemux Dev"
  else
    SIGN_ID="-"
    echo "NOTE: Using ad-hoc signing (-). On macOS 27.3+, create a self-signed 'Spacemux Local Dev' certificate in Keychain Access (or set CODESIGN_IDENTITY) to avoid re-granting System & App Protection Override after every rebuild."
  fi
fi
codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"

ZIP_NAME="Spacemux-v${VERSION}-${ARCH_LABEL}.zip"
DMG_NAME="Spacemux-v${VERSION}-${ARCH_LABEL}.dmg"

rm -f "$DIST_DIR/$ZIP_NAME" "$DIST_DIR/$DMG_NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$DIST_DIR/$ZIP_NAME"

mkdir -p "$DMG_STAGE"
cp -R "$APP_DIR" "$DMG_STAGE/$APP_NAME"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "Spacemux" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DIST_DIR/$DMG_NAME" >/dev/null

rm -rf "$DMG_STAGE"

(
  cd "$DIST_DIR"
  shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > "SHA256SUMS-${ARCH_LABEL}.txt"
)

echo "=== Packaged Spacemux v${VERSION} (${ARCH_LABEL}) ==="
ls -lh "$APP_DIR/Contents/MacOS/spacemux" "$DIST_DIR/$ZIP_NAME" "$DIST_DIR/$DMG_NAME"
cat "$DIST_DIR/SHA256SUMS-${ARCH_LABEL}.txt"
