#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="AeroClick"
APP_BUNDLE="${HOME}/Applications/${APP_NAME}.app"
BUILD_ARGS=()
BUILD_ONLY=false

for arg in "$@"; do
  case "$arg" in
    --release|--debug)
      BUILD_ARGS+=("$arg")
      ;;
    --build-only)
      BUILD_ONLY=true
      ;;
    -h|--help)
      echo "Usage: $0 [--debug|--release] [--build-only]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if (( ${#BUILD_ARGS[@]} > 0 )); then
  "${ROOT_DIR}/scripts/build_app.sh" "${BUILD_ARGS[@]}"
else
  "${ROOT_DIR}/scripts/build_app.sh"
fi

if [[ "$BUILD_ONLY" == true ]]; then
  exit 0
fi

echo "==> Launching ${APP_BUNDLE}..."
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  pkill -x "$APP_NAME" 2>/dev/null || true
  for _ in {1..20}; do
    pgrep -x "$APP_NAME" >/dev/null 2>&1 || break
    sleep 0.1
  done
fi

open "$APP_BUNDLE"

APP_PID=""
for _ in {1..30}; do
  APP_PID="$(pgrep -x "$APP_NAME" | head -n 1 || true)"
  if [[ -n "$APP_PID" ]]; then
    break
  fi
  sleep 0.1
done

if [[ -z "$APP_PID" ]]; then
  echo "[ERROR] ${APP_NAME}.app failed to start or exited immediately." >&2
  exit 1
fi

echo "==> ${APP_NAME}.app running (PID: ${APP_PID})"
