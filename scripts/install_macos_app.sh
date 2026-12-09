#!/usr/bin/env sh
set -eu

APP_NAME="AgendAI 会小纪"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
APP_VERSION="${AGEND_AI_APP_VERSION:-$(plutil -extract CFBundleShortVersionString raw -o - "$ROOT_DIR/Packaging/AItingjiApp-Info.plist")}"
DMG_PATH="$ROOT_DIR/dist/AgendAI-v${APP_VERSION}-macOS-universal.dmg"
TARGET_APP="/Applications/$APP_NAME.app"
EXECUTABLE_PATTERN="^/Applications/$APP_NAME[.]app/Contents/MacOS/$APP_NAME$"
TMP_DIR="$(mktemp -d "/tmp/agendai-install.XXXXXX")"
MOUNT_ROOT="$TMP_DIR/mount"
MOUNT_POINT="$MOUNT_ROOT/$APP_NAME $APP_VERSION"
MOUNTED_APP="$MOUNT_POINT/$APP_NAME.app"
DEVICE=""
STAGING_DIR=""

cleanup() {
    if [ -n "$DEVICE" ]; then
        hdiutil detach "$DEVICE" -force >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_DIR"
    if [ -n "$STAGING_DIR" ]; then
        if [ -d "$STAGING_DIR/previous.app" ] && [ ! -e "$TARGET_APP" ]; then
            mv "$STAGING_DIR/previous.app" "$TARGET_APP" || return
        fi
        rm -rf "$STAGING_DIR"
    fi
}
trap cleanup EXIT

cd "$ROOT_DIR"

sh "$ROOT_DIR/scripts/package_macos_app.sh"

if [ ! -f "$DMG_PATH" ]; then
    echo "缺少正式 DMG：$DMG_PATH" >&2
    exit 1
fi
mkdir -p "$MOUNT_ROOT"
attach_output="$(hdiutil attach -nobrowse -mountroot "$MOUNT_ROOT" "$DMG_PATH")"
DEVICE="$(printf '%s\n' "$attach_output" | awk '$1 ~ /^\/dev\// && /Apple_HFS/ { print $1; exit }')"
if [ -z "$DEVICE" ] || [ ! -d "$MOUNTED_APP" ]; then
    echo "正式 DMG 挂载失败或缺少 $APP_NAME.app" >&2
    exit 1
fi
if [ ! -L "$MOUNT_POINT/Applications" ] || [ "$(readlink "$MOUNT_POINT/Applications")" != "/Applications" ]; then
    echo "正式 DMG 缺少 /Applications 快捷入口" >&2
    exit 1
fi
bundle_id="$(plutil -extract CFBundleIdentifier raw -o - "$MOUNTED_APP/Contents/Info.plist")"
if [ "$bundle_id" != "com.local.aitingji" ]; then
    echo "安装包 Bundle ID 不正确：$bundle_id" >&2
    exit 1
fi
codesign --verify --deep --strict --verbose=2 "$MOUNTED_APP" >/dev/null
installed_version="$(plutil -extract CFBundleShortVersionString raw -o - "$MOUNTED_APP/Contents/Info.plist")"
if [ "$installed_version" != "$APP_VERSION" ]; then
    echo "安装包版本不正确：$installed_version" >&2
    exit 1
fi

STAGING_DIR="$(mktemp -d "/Applications/.agendai-install.XXXXXX")"
ditto "$MOUNTED_APP" "$STAGING_DIR/new.app"
codesign --verify --deep --strict --verbose=2 "$STAGING_DIR/new.app" >/dev/null
if pgrep -f "$EXECUTABLE_PATTERN" >/dev/null; then
    osascript -e 'tell application id "com.local.aitingji" to quit'
    attempts=0
    while pgrep -f "$EXECUTABLE_PATTERN" >/dev/null; do
        attempts=$((attempts + 1))
        if [ "$attempts" -ge 20 ]; then
            echo "会小纪仍在运行，请确认录音已保存并退出后重试安装。" >&2
            exit 1
        fi
        sleep 1
    done
fi
if [ -d "$TARGET_APP" ]; then
    mv "$TARGET_APP" "$STAGING_DIR/previous.app"
fi
mv "$STAGING_DIR/new.app" "$TARGET_APP"

echo "已安装：$TARGET_APP"
