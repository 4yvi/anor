#!/usr/bin/env bash
# Builds an ad-hoc signed DBClient.app into ./dist.   Usage: scripts/package.sh [version]
set -euo pipefail

VERSION="${1:-0.1.0}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/dist/DBClient.app"

cd "$ROOT"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/DBClient"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp LICENSE THIRD_PARTY_NOTICES.md Resources/AppIcon.icns "$APP_DIR/Contents/Resources/"
cp "$BIN" "$APP_DIR/Contents/MacOS/DBClient"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>DBClient</string>
    <key>CFBundleIdentifier</key><string>io.github.4yvi.DBClient</string>
    <key>CFBundleExecutable</key><string>DBClient</string>
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP_DIR"
# The disk image and the archive for releases.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP_DIR" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -ov -volname DBClient -srcfolder "$STAGE" -format UDZO "$ROOT/dist/DBClient-$VERSION.dmg"
ditto -c -k --keepParent "$APP_DIR" "$ROOT/dist/DBClient-$VERSION.zip"

echo "Built: $APP_DIR"
