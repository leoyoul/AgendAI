#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
APP_NAME="AItingjiApp"
BUNDLE_ID="io.github.leoyoul.agendai"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
BUILD_ROOT="${AGEND_AI_BUILD_DIR:-$HOME/Library/Caches/会小纪/Builds}"
APP_BUNDLE="$BUILD_ROOT/$APP_NAME.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_FRAMEWORKS="$APP_CONTENTS/Frameworks"
APP_BINARY="$APP_MACOS/$APP_NAME"
DEV_INFO_PLIST="$ROOT_DIR/Packaging/AItingjiDevelopment-Info.plist"

if [ "$MODE" != "--build-only" ]; then
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
fi
swift build
BUILD_BINARY="$(swift build --show-bin-path)/$APP_NAME"
BUILD_BIN_PATH="$(dirname "$BUILD_BINARY")"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS" "$APP_FRAMEWORKS" "$APP_CONTENTS/Resources"
cp "$BUILD_BINARY" "$APP_BINARY"
chmod +x "$APP_BINARY"

# SwiftPM leaves dynamic package frameworks beside the debug executable. Keep
# the runnable app bundle self-contained so `open` and `--verify` exercise the
# same launch path as a packaged macOS app.
if [ -d "$BUILD_BIN_PATH/Sparkle.framework" ]; then
  ditto --norsrc --noextattr "$BUILD_BIN_PATH/Sparkle.framework" "$APP_FRAMEWORKS/Sparkle.framework"
  install_name_tool -add_rpath '@executable_path/../Frameworks' "$APP_BINARY"
fi

if [ ! -f "$DEV_INFO_PLIST" ]; then
  echo "缺少开发包元数据模板：$DEV_INFO_PLIST" >&2
  exit 1
fi
ICONSET_DIR="$(mktemp -d /tmp/aitingji-icon.XXXXXX)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ROOT_DIR/Packaging/Assets/AgendAIIcon-1024.png" --out "$ICONSET_DIR/icon_${size}x${size}.png" >/dev/null
  double_size=$((size * 2))
  sips -z "$double_size" "$double_size" "$ROOT_DIR/Packaging/Assets/AgendAIIcon-1024.png" --out "$ICONSET_DIR/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$APP_CONTENTS/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET_DIR")"
cp "$DEV_INFO_PLIST" "$APP_CONTENTS/Info.plist"
plutil -replace CFBundleIconFile -string AppIcon "$APP_CONTENTS/Info.plist"
plutil -replace CFBundleExecutable -string "$APP_NAME" "$APP_CONTENTS/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP_CONTENTS/Info.plist"
plutil -replace CFBundleName -string "$APP_NAME" "$APP_CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "0.1.10" "$APP_CONTENTS/Info.plist"
plutil -replace CFBundleVersion -string "20" "$APP_CONTENTS/Info.plist"

# iCloud/File Provider may reattach FinderInfo while a bundle is being signed.
# Build the runnable bundle in local cache; deliver a ZIP in the project.
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null
codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null
mkdir -p "$DIST_DIR"
DELIVERY_ZIP="$DIST_DIR/会小纪-0.1.10-开发版.app.zip"
rm -f "$DELIVERY_ZIP"
ditto --norsrc --noextattr -c -k --keepParent "$APP_BUNDLE" "$DELIVERY_ZIP"

case "$MODE" in
  --build-only) echo "已构建 $APP_BUNDLE" ;;
  run) /usr/bin/open -n "$APP_BUNDLE" ;;
  --verify|verify) /usr/bin/open -n "$APP_BUNDLE"; sleep 1; pgrep -x "$APP_NAME" >/dev/null ;;
  --debug|debug) lldb -- "$APP_BINARY" ;;
  --logs|logs) /usr/bin/open -n "$APP_BUNDLE"; /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\"" ;;
  --telemetry|telemetry) /usr/bin/open -n "$APP_BUNDLE"; /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\"" ;;
  *) echo "usage: $0 [run|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac
