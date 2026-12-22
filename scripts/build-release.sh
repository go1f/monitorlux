#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-2.1.1}"
DIST="$ROOT/dist"
APP="$DIST/MonitorLux.app"

rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Profiles" "$APP/Contents/Resources/bin" "$APP/Contents/Resources/AudioDriver"

echo "==> Building MonitorLuxAudio.driver (CoreAudio HAL virtual volume plug-in)..."
"$ROOT/scripts/build-audio-driver.sh" "$APP/Contents/Resources/AudioDriver"

echo "==> Building MonitorLux v${VERSION} (Release, arm64)..."
swift build --package-path "$ROOT" -c release

BIN_DIR="$(swift build --package-path "$ROOT" -c release --show-bin-path)"
cp "$BIN_DIR/MonitorLux" "$APP/Contents/MacOS/MonitorLux"
# 独立放在 Resources/bin/monitorlux，彻底避免 APFS 大小写不敏感与 MacOS/MonitorLux 冲突，并供 Homebrew Cask 自动软链 /opt/homebrew/bin/monitorlux
cp "$BIN_DIR/monitorlux-cli" "$APP/Contents/Resources/bin/monitorlux"
cp "$BIN_DIR/monitorlux-cli" "$DIST/monitorlux"
chmod +x "$APP/Contents/MacOS/MonitorLux" "$APP/Contents/Resources/bin/monitorlux" "$DIST/monitorlux"

# 复制社区 JSON 显示器配置档到 App Bundle
if compgen -G "$ROOT/profiles/*.json" > /dev/null; then
  cp "$ROOT/profiles/"*.json "$APP/Contents/Resources/Profiles/"
fi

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
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>MonitorLux</string>
    <key>CFBundleExecutable</key>
    <string>MonitorLux</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.go1f.monitorlux</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MonitorLux</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>211</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing MonitorLux.app..."
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

ZIP_PATH="$DIST/MonitorLux-v${VERSION}-arm64.zip"
(cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent "MonitorLux.app" "$ZIP_PATH")
(cd "$DIST" && shasum -a 256 "$(basename "$ZIP_PATH")" > "$(basename "$ZIP_PATH").sha256")

CLI_TAR="$DIST/monitorlux-cli-v${VERSION}-arm64.tar.gz"
(cd "$DIST" && tar -czf "$CLI_TAR" "monitorlux")
(cd "$DIST" && shasum -a 256 "$(basename "$CLI_TAR")" > "$(basename "$CLI_TAR").sha256")

echo "==> Build complete:"
echo "    App: $APP"
echo "    CLI: $DIST/monitorlux"
echo "    Zip: $ZIP_PATH ($(cat "$ZIP_PATH.sha256"))"
echo "    CLI Tar: $CLI_TAR ($(cat "$CLI_TAR.sha256"))"
