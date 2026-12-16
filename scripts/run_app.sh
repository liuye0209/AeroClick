#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="AeroClick"
BUNDLE_ID="com.local.aeroclick"
BUILD_CONFIG="debug"
BUILD_ONLY=false

for arg in "$@"; do
  case "$arg" in
    --release)
      BUILD_CONFIG="release"
      ;;
    --build-only)
      BUILD_ONLY=true
      ;;
    -h|--help)
      echo "Usage: $0 [--release] [--build-only]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "==> Building ${APP_NAME} (${BUILD_CONFIG}, ARM64 SwiftPM)..."
cd "$ROOT_DIR"
swift build -c "$BUILD_CONFIG"

BIN_DIR="$(swift build -c "$BUILD_CONFIG" --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: Built executable not found at $BIN_PATH" >&2
  exit 1
fi

APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>AeroClick 需要辅助功能权限以读取当前窗口的精简 UI 树并在你授权时执行点击与输入操作。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>AeroClick 仅在无障碍 UI 树信息不足或你明确要求看图时按需截取目标窗口画面（已排除自身覆盖层）。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>AeroClick 需要麦克风权限以接收你的语音指令并进行中/英/日语音识别。</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>AeroClick 在未配置云端语音转写密钥时，会使用系统原生语音识别作为低功耗兜底方案。</string>
</dict>
</plist>
EOF

echo "==> Ad-hoc codesigning (${BUNDLE_ID})..."
codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Bundle ready: ${APP_BUNDLE}"

if [[ "$BUILD_ONLY" == false ]]; then
  echo "==> Launching ${APP_NAME}.app..."
  pkill -x "$APP_NAME" 2>/dev/null || true
  open "$APP_BUNDLE"
fi
