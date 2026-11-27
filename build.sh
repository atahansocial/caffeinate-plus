#!/usr/bin/env zsh
# Builds Caffeinate+.app and installs it to /Applications.
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="CaffeinatePlus"
DISPLAY_NAME="Caffeinate+"
APP_PATH="/Applications/$DISPLAY_NAME.app"
OLD_APP="/Applications/MacPower.app"
BUILD_DIR="$(mktemp -d)"
STAGE="$BUILD_DIR/$DISPLAY_NAME.app"
trap 'rm -rf "$BUILD_DIR"' EXIT

echo "→ Building $DISPLAY_NAME…"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$PROJ_DIR/Info.plist" "$STAGE/Contents/Info.plist"

swiftc -O -parse-as-library \
  -target arm64-apple-macosx14.0 \
  "$PROJ_DIR/CaffeinatePlusApp.swift" \
  -o "$STAGE/Contents/MacOS/$APP_NAME"

echo "→ Rendering app icon…"
swift "$PROJ_DIR/make_icon.swift" "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$STAGE/Contents/Resources/AppIcon.icns"

codesign --force --deep --sign - "$STAGE"

# Only replace the installed app once the build has fully succeeded.
pkill -x "$APP_NAME" 2>/dev/null && sleep 0.5 || true
pkill -x MacPower 2>/dev/null && sleep 0.5 || true
rm -rf "$APP_PATH" "$OLD_APP"   # also remove the pre-rename build
ditto "$STAGE" "$APP_PATH"
touch "$APP_PATH"

echo "✓ Installed $APP_PATH"
if [[ "${1:-}" != "--no-launch" ]]; then
  open "$APP_PATH"
fi
