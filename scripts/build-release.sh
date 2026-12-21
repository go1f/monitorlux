#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0}"
DIST="$ROOT/dist"
APP="$DIST/LumaBar.app"

rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> Building LumaBar v${VERSION} (Release, arm64)..."
swift build --package-path "$ROOT" -c release

BIN_DIR="$(swift build --package-path "$ROOT" -c release --show-bin-path)"
cp "$BIN_DIR/LumaBar" "$APP/Contents/MacOS/LumaBar"
cp "$BIN_DIR/luma-cli" "$DIST/luma-cli"
chmod +x "$APP/Contents/MacOS/LumaBar" "$DIST/luma-cli"

echo "==> Generating macOS app icon..."
ICONSET="$DIST/AppIcon.iconset"
swift "$ROOT/scripts/make-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>LumaBar</string>
    <key>CFBundleExecutable</key>
    <string>LumaBar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.go1f.lumabar</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LumaBar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing LumaBar.app..."
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

ZIP_PATH="$DIST/LumaBar-v${VERSION}-arm64.zip"
(cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent "LumaBar.app" "$ZIP_PATH")

echo "==> Build complete:"
echo "    App: $APP"
echo "    CLI: $DIST/luma-cli"
echo "    Zip: $ZIP_PATH"
