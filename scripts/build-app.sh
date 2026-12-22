#!/usr/bin/env bash
set -euo pipefail

APP_NAME="ScreenSwitch"
BUNDLE_ID="com.mlhiter.ScreenSwitch"
APP_VERSION="1.0.0"
BUILD_NUMBER="1"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
INSTALL_PATH="/Applications/$APP_NAME.app"

DO_INSTALL=false
DO_OPEN=false
DO_UNIVERSAL=false

for arg in "$@"; do
  case "$arg" in
    --install)
      DO_INSTALL=true
      ;;
    --open)
      DO_OPEN=true
      ;;
    --universal)
      DO_UNIVERSAL=true
      ;;
    -h|--help)
      cat <<EOF
用法: $0 [--install] [--open] [--universal]

选项:
  --install     编译打包后安装到 /Applications/$APP_NAME.app
  --open        完成后立即启动 $APP_NAME.app
  --universal   构建 arm64 + x86_64 通用二进制（默认仅构建当前架构）
EOF
      exit 0
      ;;
    *)
      echo "未知参数: $arg" >&2
      exit 1
      ;;
  esac
done

cd "$ROOT_DIR"

echo "==> [1/4] 编译 $APP_NAME (release)..."
if [[ "$DO_UNIVERSAL" == "true" ]]; then
  swift build -c release --arch arm64 --arch x86_64
  BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/$APP_NAME"
else
  swift build -c release
  BIN_PATH="$(swift build -c release --show-bin-path)/$APP_NAME"
fi

if [[ ! -f "$BIN_PATH" ]]; then
  echo "错误：未找到编译产物 $BIN_PATH" >&2
  exit 1
fi

echo "==> [2/4] 组装 $APP_BUNDLE ..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_NAME</string>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF

echo "==> [3/4] 生成应用图标 AppIcon.icns ..."
TMP_ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
swift "$ROOT_DIR/scripts/generate-icon.swift" "$TMP_ICONSET_DIR"
iconutil -c icns "$TMP_ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$TMP_ICONSET_DIR")"

echo "==> [4/4] 执行本地 ad-hoc 签名..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "✅ 打包完成: $APP_BUNDLE"

if [[ "$DO_INSTALL" == "true" ]]; then
  echo "==> 安装到 $INSTALL_PATH ..."
  # 若旧版本正在运行，先温和退出避免二进制占用
  pkill -x "$APP_NAME" >/dev/null 2>&1 || true
  sleep 0.3
  rm -rf "$INSTALL_PATH"
  cp -R "$APP_BUNDLE" "$INSTALL_PATH"
  echo "✅ 已安装到: $INSTALL_PATH"
fi

if [[ "$DO_OPEN" == "true" ]]; then
  TARGET_TO_OPEN="$APP_BUNDLE"
  if [[ "$DO_INSTALL" == "true" ]]; then
    TARGET_TO_OPEN="$INSTALL_PATH"
  fi
  echo "==> 启动 $TARGET_TO_OPEN ..."
  open "$TARGET_TO_OPEN"
fi
