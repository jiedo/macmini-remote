#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

BASE_PORT=8765
BUILD_ONLY=false
EXPLICIT_PORT="${PORT:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only)
            BUILD_ONLY=true
            shift
            ;;
        --port)
            EXPLICIT_PORT="${2:?--port requires a port number}"
            shift 2
            ;;
        --port=*)
            EXPLICIT_PORT="${1#--port=}"
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            echo "Usage: $0 [--build-only] [--port <PORT>]" >&2
            exit 1
            ;;
    esac
done

is_port_in_use() {
    local p="$1"
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1
        return $?
    fi
    return 1
}

next_available_port() {
    local max_port=0

    # Legacy single-bundle build uses the base port (8765)
    if [[ -d "$SCRIPT_DIR/build/MacMiniRemote.app" ]]; then
        max_port=$BASE_PORT
    fi

    # Scan existing side-by-side build folders: build/MacMiniRemote-<PORT>
    if [[ -d "$SCRIPT_DIR/build" ]]; then
        for entry in "$SCRIPT_DIR/build"/MacMiniRemote-*; do
            [[ -e "$entry" ]] || continue
            local name
            name="$(basename "$entry")"
            local suffix="${name#MacMiniRemote-}"
            local port_part="${suffix%%-*}"
            if [[ "$port_part" =~ ^[0-9]+$ ]]; then
                if (( port_part > max_port )); then
                    max_port=$port_part
                fi
            fi
        done
    fi

    local candidate=$BASE_PORT
    if (( max_port >= BASE_PORT )); then
        candidate=$((max_port + 1))
    fi

    # Also skip any port currently being listened on
    while is_port_in_use "$candidate"; do
        candidate=$((candidate + 1))
    done

    echo "$candidate"
}

if [[ -n "$EXPLICIT_PORT" ]]; then
    if ! [[ "$EXPLICIT_PORT" =~ ^[0-9]+$ ]] || (( EXPLICIT_PORT < 1024 || EXPLICIT_PORT > 65535 )); then
        echo "Invalid port: $EXPLICIT_PORT (must be 1024..65535)" >&2
        exit 1
    fi
    TARGET_PORT="$EXPLICIT_PORT"
else
    TARGET_PORT="$(next_available_port)"
fi

echo "==> Building MacMiniRemote (release) for port $TARGET_PORT..."
swift build -c release

RELEASE_DIR="$SCRIPT_DIR/build/MacMiniRemote-$TARGET_PORT"
if [[ -e "$RELEASE_DIR" ]]; then
    RELEASE_DIR="$SCRIPT_DIR/build/MacMiniRemote-${TARGET_PORT}-$(date +%Y%m%d%H%M%S)"
fi

APP_NAME="MacMiniRemote-${TARGET_PORT}"
BUNDLE_ID="com.example.macminiremote.server.p${TARGET_PORT}"
APP_DIR="$RELEASE_DIR/${APP_NAME}.app"
APP_VERSION="$(sed -n 's/.*appVersion = "\([^"]*\)".*/\1/p' "$SCRIPT_DIR/Sources/MacMiniRemote/RemoteServer.swift" | head -n 1)"
APP_VERSION="${APP_VERSION:-1.0.0}"

mkdir -p "$APP_DIR/Contents/MacOS"
cp "$SCRIPT_DIR/.build/release/MacMiniRemote" "$APP_DIR/Contents/MacOS/MacMiniRemote"

cat > "$APP_DIR/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>MacMiniRemote</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>MacMiniRemote (${TARGET_PORT})</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${TARGET_PORT}</string>
    <key>RemoteServerPort</key>
    <integer>${TARGET_PORT}</integer>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Ad-hoc sign this isolated bundle so TCC permissions are tracked independently per port
codesign --force --deep --sign - "$APP_DIR"

echo "==> Packaged: $APP_DIR"
echo "==> Port:     $TARGET_PORT"
echo "==> BundleID: $BUNDLE_ID"

if [[ "$BUILD_ONLY" == false ]]; then
    echo "==> Launching ${APP_NAME}.app (previous server stays running)..."
    open -n "$APP_DIR"
fi
