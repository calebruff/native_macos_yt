#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
    CONFIG="debug"
fi

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
    if [[ "$ACTIVE_DEV_DIR" == "/Library/Developer/CommandLineTools" || -z "$ACTIVE_DEV_DIR" ]]; then
        export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    fi
fi

echo "Building Vela ($CONFIG)..."
cd "$ROOT_DIR"

if [[ -n "${SWIFT_PM_FLAGS:-}" ]]; then
    read -r -a EXTRA_FLAGS <<< "${SWIFT_PM_FLAGS}"
    swift build -c "$CONFIG" "${EXTRA_FLAGS[@]}" --product Vela
    BIN_DIR="$(swift build -c "$CONFIG" "${EXTRA_FLAGS[@]}" --show-bin-path)"
else
    swift build -c "$CONFIG" --product Vela
    BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
fi

EXECUTABLE="$BIN_DIR/Vela"
APP_DIR="$ROOT_DIR/build/Vela.app"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$EXECUTABLE" "$APP_DIR/Contents/MacOS/Vela"
chmod +x "$APP_DIR/Contents/MacOS/Vela"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

echo "Signing Vela.app (ad-hoc)..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Done: $APP_DIR"
