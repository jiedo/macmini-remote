#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

BUILD_ONLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only)
            BUILD_ONLY=true
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            echo "Usage: $0 [--build-only]" >&2
            exit 1
            ;;
    esac
done

echo "==> Building MacMiniClient (release)..."
swift build -c release

APP_NAME="MacMiniClient"
BUNDLE_ID="com.example.macminiremote.client"
APP_DIR="$SCRIPT_DIR/build/${APP_NAME}.app"
APP_VERSION="$(sed -n 's/.*appVersion = "\([^"]*\)".*/\1/p' "$SCRIPT_DIR/Sources/MacMiniClient/Protocol.swift" | head -n 1)"
APP_VERSION="${APP_VERSION:-2.0.0}"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
cp "$SCRIPT_DIR/.build/release/MacMiniClient" "$APP_DIR/Contents/MacOS/MacMiniClient"

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>MacMiniClient</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>Mac mini Remote</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>用于将 MacBook 麦克风语音转发到远端 Mac mini（BlackHole 2ch）。</string>
</dict>
</plist>
EOF

ENTITLEMENTS_FILE="$SCRIPT_DIR/build/${APP_NAME}.entitlements"
cat > "$ENTITLEMENTS_FILE" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - --entitlements "$ENTITLEMENTS_FILE" "$APP_DIR"
rm -f "$ENTITLEMENTS_FILE"

RELEASE_DIR="$SCRIPT_DIR/../release"
RELEASE_APP_DIR="${RELEASE_DIR}/${APP_NAME}.app"
mkdir -p "$RELEASE_DIR"
rm -rf "$RELEASE_APP_DIR"
cp -R "$APP_DIR" "$RELEASE_APP_DIR"

echo "==> Packaged: $APP_DIR"
echo "==> Released: $RELEASE_APP_DIR"
echo "==> BundleID: $BUNDLE_ID"

if [[ "$BUILD_ONLY" == false ]]; then
    echo "==> Launching ${APP_NAME}.app..."
    open "$APP_DIR"
fi
