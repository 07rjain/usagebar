#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
APP_NAME="UsageBar.app"
DIST_DIR="$ROOT/dist"
STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/usagebar-release.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT

cd "$ROOT"

echo "==> Running unit tests"
swift run UsageBarTestRunner

echo "==> Building release binary"
swift build -c release --product UsageBar
BIN_PATH="$(swift build -c release --show-bin-path)/UsageBar"

echo "==> Generating AppIcon.icns"
ICONSET="$STAGING_DIR/AppIcon.iconset"
swift "$ROOT/scripts/generate-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$STAGING_DIR/AppIcon.icns"

echo "==> Assembling $APP_NAME"
STAGE_APP="$STAGING_DIR/$APP_NAME"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/UsageBar"
cp "$ROOT/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
if [[ "${RELEASE_VERSION:-}" =~ ^v?[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  CLEAN_VER="${RELEASE_VERSION#v}"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${CLEAN_VER}" "$STAGE_APP/Contents/Info.plist"
fi
cp "$STAGING_DIR/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
chmod 755 "$STAGE_APP/Contents/MacOS/UsageBar"

SIGN_ID="${CODESIGN_IDENTITY:--}"
echo "==> Signing bundle (identity: $SIGN_ID)"
codesign --force --deep --sign "$SIGN_ID" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
cp -R "$STAGE_APP" "$DIST_DIR/$APP_NAME"

echo "==> Packaging ZIP"
ZIP_PATH="$DIST_DIR/UsageBar-macOS-arm64.zip"
ditto -c -k --sequesterRsrc --keepParent "$STAGE_APP" "$ZIP_PATH"

echo "==> Packaging DMG"
DMG_ROOT="$STAGING_DIR/dmg-root"
mkdir -p "$DMG_ROOT"
cp -R "$STAGE_APP" "$DMG_ROOT/$APP_NAME"
ln -s /Applications "$DMG_ROOT/Applications"
DMG_PATH="$DIST_DIR/UsageBar-macOS-arm64.dmg"
hdiutil create -volname "UsageBar" -srcfolder "$DMG_ROOT" -ov -format UDZO "$DMG_PATH" >/dev/null

echo "==> Writing SHA256SUMS.txt"
(cd "$DIST_DIR" && shasum -a 256 UsageBar-macOS-arm64.dmg UsageBar-macOS-arm64.zip > SHA256SUMS.txt)
cat "$DIST_DIR/SHA256SUMS.txt"

echo "==> Done! Artifacts in $DIST_DIR"
