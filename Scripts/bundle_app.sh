#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="release"
for arg in "$@"; do
    case "$arg" in
        --debug)
            CONFIG="debug"
            ;;
        --release)
            CONFIG="release"
            ;;
        -h|--help)
            echo "Usage: Scripts/bundle_app.sh [--debug|--release]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
    if [[ "$ACTIVE_DEV_DIR" == "/Library/Developer/CommandLineTools" || -z "$ACTIVE_DEV_DIR" ]]; then
        export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    fi
fi

echo "Building Vela ($CONFIG)..."
cd "$ROOT_DIR"

EXTRA_FLAGS=()
if [[ -n "${SWIFT_PM_FLAGS:-}" ]]; then
    read -r -a EXTRA_FLAGS <<< "${SWIFT_PM_FLAGS}" || true
fi

if (( ${#EXTRA_FLAGS[@]} > 0 )); then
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
xattr -cr "$APP_DIR"
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Done: $APP_DIR"
