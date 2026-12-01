#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-0.1.0}"
ARCH_LABEL="${2:-arm64}"
BIN_PATH="${3:-target/release/spacesnap}"

APP_NAME="SpaceSnap.app"
DIST_DIR="$ROOT/dist"
APP_DIR="$DIST_DIR/$APP_NAME"
DMG_STAGE="$DIST_DIR/_dmg_stage"

rm -rf "$APP_DIR" "$DMG_STAGE"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

if [ ! -f "$ROOT/assets/AppIcon.icns" ]; then
  swift "$ROOT/scripts/generate_icon.swift" "$ROOT/assets/AppIcon.icns"
fi

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/spacesnap"
chmod +x "$APP_DIR/Contents/MacOS/spacesnap"
cp "$ROOT/assets/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$ROOT/assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# Ad-hoc sign bundle so macOS Accessibility TCC tracks a stable CDHash/Identifier
codesign --force --deep --sign - "$APP_DIR"

ZIP_NAME="SpaceSnap-v${VERSION}-${ARCH_LABEL}.zip"
DMG_NAME="SpaceSnap-v${VERSION}-${ARCH_LABEL}.dmg"

rm -f "$DIST_DIR/$ZIP_NAME" "$DIST_DIR/$DMG_NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$DIST_DIR/$ZIP_NAME"

mkdir -p "$DMG_STAGE"
cp -R "$APP_DIR" "$DMG_STAGE/$APP_NAME"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "SpaceSnap" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DIST_DIR/$DMG_NAME" >/dev/null

rm -rf "$DMG_STAGE"

(
  cd "$DIST_DIR"
  shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > "SHA256SUMS-${ARCH_LABEL}.txt"
)

echo "=== Packaged SpaceSnap v${VERSION} (${ARCH_LABEL}) ==="
ls -lh "$APP_DIR/Contents/MacOS/spacesnap" "$DIST_DIR/$ZIP_NAME" "$DIST_DIR/$DMG_NAME"
cat "$DIST_DIR/SHA256SUMS-${ARCH_LABEL}.txt"
