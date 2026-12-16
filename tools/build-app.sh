#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds a launchable macOS TripleLindy.app bundle under dist/TripleLindy.app.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/TripleLindy.app"
BIN_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"

echo "Building TripleLindyApp (release)..."
swift build --package-path "$ROOT_DIR" -c release --product TripleLindyApp
BIN_PATH="$(swift build --package-path "$ROOT_DIR" -c release --show-bin-path)/TripleLindyApp"

rm -rf "$APP_DIR"
mkdir -p "$BIN_DIR" "$RES_DIR"
cp "$BIN_PATH" "$BIN_DIR/TripleLindyApp"

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>TripleLindy</string>
    <key>CFBundleExecutable</key>
    <string>TripleLindyApp</string>
    <key>CFBundleIdentifier</key>
    <string>ai.enntity.triplelindy</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TripleLindy</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>TripleLindy listens to your spoken commands so you can control your Mac by voice.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>TripleLindy transcribes your voice locally on macOS so actions can start while you are still speaking.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>TripleLindy captures your active display so your local Glitter server (sparkscore and q435b) can see the screen.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>TripleLindy opens apps and interacts with macOS windows on your behalf.</string>
</dict>
</plist>
EOF

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
codesign --force --deep --sign "$CODESIGN_IDENTITY" --identifier ai.enntity.triplelindy "$APP_DIR"

echo "Built bundle: $APP_DIR (signed with: $CODESIGN_IDENTITY)"
echo "Launch with:  open \"$APP_DIR\""
