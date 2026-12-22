#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$ROOT/dist/AudioDriver}"
DRIVER="$OUT_DIR/MonitorLuxAudio.driver"

rm -rf "$DRIVER"
mkdir -p "$DRIVER/Contents/MacOS"

cp "$ROOT/AudioDriver/Info.plist" "$DRIVER/Contents/Info.plist"

clang \
  -arch arm64 \
  -mmacosx-version-min=14.0 \
  -bundle \
  -O2 \
  -fvisibility=hidden \
  -Wall -Wextra -Werror \
  -framework CoreAudio \
  -framework CoreFoundation \
  "$ROOT/AudioDriver/MonitorLuxAudio.c" \
  -o "$DRIVER/Contents/MacOS/MonitorLuxAudio"

codesign --force --deep --sign - "$DRIVER"
codesign --verify --deep --strict "$DRIVER"

echo "Built & verified: $DRIVER"
