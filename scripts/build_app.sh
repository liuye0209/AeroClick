#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="AeroClick"
BUNDLE_ID="com.local.aeroclick"
BUILD_CONFIG="debug"
SIGN_IDENTITY="${SIGN_IDENTITY:-AeroClick Dev}"
INFO_PLIST_SRC="${ROOT_DIR}/Info.plist"
ENTITLEMENTS_SRC="${ROOT_DIR}/AeroClick.entitlements"
INSTALL_DIR="${HOME}/Applications"
APP_BUNDLE="${INSTALL_DIR}/${APP_NAME}.app"
LEGACY_DIST_APP="${ROOT_DIR}/dist/${APP_NAME}.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

for arg in "$@"; do
  case "$arg" in
    --release)
      BUILD_CONFIG="release"
      ;;
    --debug)
      BUILD_CONFIG="debug"
      ;;
    -h|--help)
      echo "Usage: $0 [--debug|--release]"
      echo "Env:   SIGN_IDENTITY=\"AeroClick Dev\" (default, or explicit 40-char SHA-1)"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

print_cert_instructions() {
  cat >&2 <<EOF

[ERROR] 未在钥匙串中找到有效的代码签名证书: "${SIGN_IDENTITY}"
禁止使用 ad-hoc (-) 签名（会导致每次重编 cdhash 漂移并丢失 TCC 权限）。

请按以下步骤创建并信任自签名代码签名证书：
  1. 打开「钥匙串访问」(Keychain Access.app)
  2. 顶部菜单选择：钥匙串访问 -> 证书助理 -> 创建证书...
  3. 名称填写：${SIGN_IDENTITY}
  4. 身份类型选择：自签名根证书
  5. 证书类型选择：代码签名
  6. 勾选「让我覆盖这些默认值」并在保存位置选择「登录」钥匙串（或直接创建到「登录」钥匙串）
  7. 创建完成后，在「登录」钥匙串中找到 "${SIGN_IDENTITY}" 证书并双击打开
  8. 展开「信任」，将「代码签名」(或「使用此证书时」) 设为「始终信任」
  9. 关闭弹窗并输入系统密码保存，确认执行：
       security find-identity -v -p codesigning
     能看到 "${SIGN_IDENTITY}" 后，再重新运行：
       ./scripts/build_app.sh

（如使用其他有效证书，可通过 SIGN_IDENTITY="你的证书名" 或 SIGN_IDENTITY="<40位SHA-1>" ./scripts/build_app.sh 覆盖）
EOF
}

print_duplicate_cert_error() {
  cat >&2 <<EOF

[ERROR] 钥匙串中存在多张匹配 "${SIGN_IDENTITY}" 的有效代码签名证书（共 ${#MATCH_LINES[@]} 张）：
EOF
  for match_line in "${MATCH_LINES[@]}"; do
    local dup_sha=""
    local dup_name=""
    IFS=$'\t' read -r dup_sha dup_name <<<"$match_line"
    echo "  - ${dup_sha}  \"${dup_name}\"" >&2
  done
  cat >&2 <<EOF

同名多证书会导致 codesign 随机选错证书并引发 TCC 权限漂移。
请二选一处理：
  1. 在「钥匙串访问」中删除多余的同名证书，仅保留 1 张有效的 "${SIGN_IDENTITY}"；
  2. 或显式传入唯一 40 位 SHA-1 哈希执行打包：
       SIGN_IDENTITY="<40位SHA-1>" ./scripts/build_app.sh
EOF
}

resolve_signing_matches() {
  local target="$1"
  local identities_output="$2"
  awk -v target="$target" '
    {
      sub(/\r$/, "")
      if ($1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[0-9A-Fa-f]+$/) {
        sha = toupper($2)
        q1 = index($0, "\"")
        if (q1 > 0) {
          rest = substr($0, q1 + 1)
          last_q = 0
          for (i = length(rest); i >= 1; i--) {
            if (substr(rest, i, 1) == "\"") {
              last_q = i
              break
            }
          }
          if (last_q > 0) {
            name = substr(rest, 1, last_q - 1)
            if (name == target || sha == toupper(target)) {
              print sha "\t" name
            }
          }
        }
      }
    }
  ' <<<"$identities_output"
}

if [[ ! -f "$INFO_PLIST_SRC" ]]; then
  echo "[ERROR] Missing Info.plist at ${INFO_PLIST_SRC}" >&2
  exit 1
fi

if [[ ! -f "$ENTITLEMENTS_SRC" ]]; then
  echo "[ERROR] Missing AeroClick.entitlements at ${ENTITLEMENTS_SRC}" >&2
  exit 1
fi

if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "-" ]]; then
  echo "[ERROR] 禁止空证书名或 ad-hoc (-) 签名，请提供有效的代码签名证书名或 40 位 SHA-1。" >&2
  exit 1
fi

echo "==> Resolving codesigning identity SHA-1 for: ${SIGN_IDENTITY}"
VALID_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
RESOLVED_OUTPUT="$(resolve_signing_matches "$SIGN_IDENTITY" "$VALID_IDENTITIES")"
MATCH_LINES=()
while IFS= read -r line; do
  if [[ -n "$line" ]]; then
    MATCH_LINES+=("$line")
  fi
done <<<"$RESOLVED_OUTPUT"

if [[ "${#MATCH_LINES[@]}" -eq 0 ]]; then
  print_cert_instructions
  exit 1
elif [[ "${#MATCH_LINES[@]}" -gt 1 ]]; then
  print_duplicate_cert_error
  exit 1
fi

IFS=$'\t' read -r SIGN_SHA1 SIGN_COMMON_NAME <<<"${MATCH_LINES[0]}"
if [[ ! "$SIGN_SHA1" =~ ^[0-9A-Fa-f]{40}$ ]]; then
  echo "[ERROR] 解析到的签名哈希格式非法: \"${SIGN_SHA1}\"" >&2
  exit 1
fi
echo "==> Using signing identity: ${SIGN_SHA1} (\"${SIGN_COMMON_NAME}\")"

echo "==> Building ${APP_NAME} (${BUILD_CONFIG}, ARM64 SwiftPM)..."
cd "$ROOT_DIR"
swift build -c "$BUILD_CONFIG"

BIN_DIR="$(swift build -c "$BUILD_CONFIG" --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "$BIN_PATH" ]]; then
  echo "[ERROR] Built executable not found at ${BIN_PATH}" >&2
  exit 1
fi

if [[ -d "$LEGACY_DIST_APP" ]]; then
  echo "==> Cleaning legacy dist bundle to prevent LaunchServices hijacking: ${LEGACY_DIST_APP}"
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$LEGACY_DIST_APP" 2>/dev/null || true
  fi
  rm -rf "$LEGACY_DIST_APP"
fi

CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
FRAMEWORKS_DIR="${CONTENTS_DIR}/Frameworks"

echo "==> Assembling ${APP_BUNDLE}..."
mkdir -p "$INSTALL_DIR"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"
cp "$BIN_PATH" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "$INFO_PLIST_SRC" "${CONTENTS_DIR}/Info.plist"

if compgen -G "${FRAMEWORKS_DIR}/*.dylib" >/dev/null; then
  echo "==> Signing embedded dylibs..."
  for dylib in "${FRAMEWORKS_DIR}"/*.dylib; do
    codesign --force --options runtime --timestamp=none --sign "$SIGN_SHA1" "$dylib"
  done
fi

echo "==> Signing ${APP_BUNDLE} (Hardened Runtime + Entitlements, SHA-1: ${SIGN_SHA1})..."
codesign \
  --force \
  --options runtime \
  --entitlements "$ENTITLEMENTS_SRC" \
  --timestamp=none \
  --sign "$SIGN_SHA1" \
  "$APP_BUNDLE"

echo "==> Clearing com.apple.quarantine..."
xattr -dr com.apple.quarantine "$APP_BUNDLE" 2>/dev/null || true

if [[ -x "$LSREGISTER" ]]; then
  echo "==> Refreshing LaunchServices registration..."
  "$LSREGISTER" -f "$APP_BUNDLE"
fi

echo "==> Verifying signature (--verify --deep --strict)..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Verifying designated requirement (must NOT contain cdhash)..."
DR_OUTPUT="$(codesign -dr - "$APP_BUNDLE" 2>&1)"
echo "$DR_OUTPUT"
if grep -qi "cdhash" <<<"$DR_OUTPUT"; then
  echo "[ERROR] Designated requirement contains cdhash (ad-hoc drift detected)! Aborting." >&2
  exit 1
fi

echo "==> Verifying embedded entitlements (must include com.apple.security.device.audio-input)..."
ENTITLEMENTS_OUTPUT="$(codesign -d --entitlements :- "$APP_BUNDLE" 2>&1)"
echo "$ENTITLEMENTS_OUTPUT"
if ! grep -Fq "com.apple.security.device.audio-input" <<<"$ENTITLEMENTS_OUTPUT"; then
  echo "[ERROR] Signed bundle entitlements missing com.apple.security.device.audio-input! Aborting." >&2
  exit 1
fi

echo "==> Bundle ready: ${APP_BUNDLE}"
