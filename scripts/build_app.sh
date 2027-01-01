#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/VoiceAgy.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
BIN_SRC="$ROOT_DIR/.build/release/VoiceAgy"
LOCAL_BIN_DIR="$HOME/.local/bin"

echo "Building VoiceAgy (release)..."
cd "$ROOT_DIR"
swift build -c release

mkdir -p "$MACOS_DIR" "$LOCAL_BIN_DIR"
rm -f "$MACOS_DIR/VoiceAgy"
cp "$BIN_SRC" "$MACOS_DIR/VoiceAgy"
chmod +x "$MACOS_DIR/VoiceAgy"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>VoiceAgy</string>
    <key>CFBundleDisplayName</key>
    <string>Voice AGY</string>
    <key>CFBundleIdentifier</key>
    <string>com.voice-agy.menubar</string>
    <key>CFBundleVersion</key>
    <string>1.0.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleExecutable</key>
    <string>VoiceAgy</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP_DIR"
ln -sf "$MACOS_DIR/VoiceAgy" "$LOCAL_BIN_DIR/voice-agy"
echo "Built $APP_DIR"
echo "Linked $LOCAL_BIN_DIR/voice-agy -> $MACOS_DIR/VoiceAgy"
