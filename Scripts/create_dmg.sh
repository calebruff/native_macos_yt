#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKIP_BUILD=0
CONFIG_FLAG=""

for arg in "$@"; do
    case "$arg" in
        --skip-build)
            SKIP_BUILD=1
            ;;
        --debug)
            CONFIG_FLAG="--debug"
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    if [[ -n "$CONFIG_FLAG" ]]; then
        "$ROOT_DIR/Scripts/bundle_app.sh" "$CONFIG_FLAG"
    else
        "$ROOT_DIR/Scripts/bundle_app.sh"
    fi
fi

APP_DIR="$ROOT_DIR/build/Vela.app"
if [[ ! -d "$APP_DIR" ]]; then
    echo "Error: $APP_DIR not found. Run Scripts/bundle_app.sh first." >&2
    exit 1
fi

if [[ "$SKIP_BUILD" -eq 1 ]]; then
    echo "Verifying existing Vela.app signature..."
    if ! codesign --verify --deep --strict "$APP_DIR"; then
        echo "Error: $APP_DIR failed codesign verification. Rebuild without --skip-build or re-sign first." >&2
        exit 1
    fi
fi

VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP_DIR/Contents/Info.plist")"
EXECUTABLE_NAME="$(plutil -extract CFBundleExecutable raw "$APP_DIR/Contents/Info.plist")"
ARCHS="$(lipo -archs "$APP_DIR/Contents/MacOS/$EXECUTABLE_NAME" 2>/dev/null || uname -m)"
if [[ "$ARCHS" == *"arm64"* && "$ARCHS" == *"x86_64"* ]]; then
    ARCH_SUFFIX="universal"
elif [[ "$ARCHS" == *"arm64"* ]]; then
    ARCH_SUFFIX="arm64"
elif [[ "$ARCHS" == *"x86_64"* ]]; then
    ARCH_SUFFIX="x86_64"
else
    ARCH_SUFFIX="$(uname -m)"
fi
DMG_PATH="$ROOT_DIR/build/Vela-${VERSION}-${ARCH_SUFFIX}.dmg"
TMP_DMG="$ROOT_DIR/build/.Vela-${VERSION}-${ARCH_SUFFIX}.tmp.$$.dmg"

TMP_BASE="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
WORK_DIR="$(mktemp -d "$TMP_BASE/vela-dmg.XXXXXX")"
STAGING_DIR="$WORK_DIR/staging"
RW_DMG="$WORK_DIR/Vela-rw.dmg"
MOUNT_DIR="$WORK_DIR/mnt"
IS_MOUNTED=0

detach_mount() {
    local target="$1"
    local attempt=0
    while [[ "$attempt" -lt 5 ]]; do
        if hdiutil detach "$target" -quiet 2>/dev/null; then
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 0.5
    done
    hdiutil detach "$target" -force -quiet
}

cleanup() {
    if [[ "$IS_MOUNTED" -eq 1 ]]; then
        detach_mount "$MOUNT_DIR" || true
    fi
    rm -f "$TMP_DMG"
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGING_DIR" "$MOUNT_DIR" "$(dirname "$DMG_PATH")"
ditto "$APP_DIR" "$STAGING_DIR/Vela.app"
ln -s /Applications "$STAGING_DIR/Applications"

ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$STAGING_DIR/.VolumeIcon.icns"
fi

echo "Creating temporary read/write disk image..."
hdiutil create -volname "Vela" -srcfolder "$STAGING_DIR" -fs HFS+ -format UDRW -ov "$RW_DMG"

if [[ -f "$STAGING_DIR/.VolumeIcon.icns" ]] && command -v SetFile >/dev/null 2>&1; then
    echo "Setting custom volume icon..."
    hdiutil attach "$RW_DMG" -readwrite -noverify -noautoopen -nobrowse -mountpoint "$MOUNT_DIR" >/dev/null
    IS_MOUNTED=1
    SetFile -a C "$MOUNT_DIR"
    rm -rf "$MOUNT_DIR/.fseventsd" 2>/dev/null || true
    sync
    detach_mount "$MOUNT_DIR"
    IS_MOUNTED=0
fi

rm -f "$TMP_DMG"
echo "Converting to compressed DMG..."
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$TMP_DMG"

echo "Verifying DMG..."
hdiutil verify "$TMP_DMG"

mv -f "$TMP_DMG" "$DMG_PATH"

echo "Done: $DMG_PATH"
