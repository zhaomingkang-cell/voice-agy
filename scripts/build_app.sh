#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/VoiceAgy.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
BIN_SRC="$ROOT_DIR/.build/release/VoiceAgy"
CLI_SRC="$ROOT_DIR/.build/release/VoiceAgyCLI"
LOCAL_BIN_DIR="$HOME/.local/bin"

echo "Building VoiceAgy and VoiceAgyCLI (release)..."
cd "$ROOT_DIR"
swift build -c release --product VoiceAgy --product VoiceAgyCLI

mkdir -p "$MACOS_DIR" "$LOCAL_BIN_DIR"
rm -f "$MACOS_DIR/VoiceAgy" "$MACOS_DIR/voice-agy-cli"
cp "$BIN_SRC" "$MACOS_DIR/VoiceAgy"
cp "$CLI_SRC" "$MACOS_DIR/voice-agy-cli"
chmod +x "$MACOS_DIR/VoiceAgy" "$MACOS_DIR/voice-agy-cli"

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

codesign --force --sign - "$MACOS_DIR/voice-agy-cli"
codesign --force --sign - "$APP_DIR"
ln -sf "$MACOS_DIR/voice-agy-cli" "$LOCAL_BIN_DIR/voice-agy"
echo "Built $APP_DIR"
echo "Built $MACOS_DIR/voice-agy-cli"
echo "Linked $LOCAL_BIN_DIR/voice-agy -> $MACOS_DIR/voice-agy-cli"
