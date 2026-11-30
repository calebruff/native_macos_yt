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

TMP_BASE="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
WORK_DIR="$(mktemp -d "$TMP_BASE/vela-dmg.XXXXXX")"
STAGING_DIR="$WORK_DIR/staging"
RW_DMG="$WORK_DIR/Vela-rw.dmg"
MOUNT_DIR="$WORK_DIR/mnt"
IS_MOUNTED=0

cleanup() {
    if [[ "$IS_MOUNTED" -eq 1 ]]; then
        hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet || true
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGING_DIR" "$MOUNT_DIR"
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
    IS_MOUNTED=1
    hdiutil attach "$RW_DMG" -readwrite -noverify -noautoopen -nobrowse -mountpoint "$MOUNT_DIR" >/dev/null
    SetFile -a C "$MOUNT_DIR"
    rm -rf "$MOUNT_DIR/.fseventsd" 2>/dev/null || true
    sync
    hdiutil detach "$MOUNT_DIR" -quiet
    IS_MOUNTED=0
fi

rm -f "$DMG_PATH"
echo "Converting to compressed DMG..."
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH"

echo "Verifying DMG..."
hdiutil verify "$DMG_PATH"

echo "Done: $DMG_PATH"
