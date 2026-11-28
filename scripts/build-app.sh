#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONFIGURATION="${1:-release}"
case "${CONFIGURATION}" in
    debug|release)
        ;;
    *)
        echo "Usage: $0 [debug|release]" >&2
        exit 1
        ;;
esac

APP_NAME="Phaslit"
PRODUCT_NAME="PhaslitApp"
BUILD_ROOT="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_ROOT}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
INFO_PLIST_SRC="${ROOT_DIR}/Resources/Info.plist"

if [[ ! -f "${INFO_PLIST_SRC}" ]]; then
    echo "Error: Info.plist not found at ${INFO_PLIST_SRC}" >&2
    exit 1
fi

echo "==> Building ${PRODUCT_NAME} (${CONFIGURATION})..."
swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --product "${PRODUCT_NAME}"

BIN_DIR="$(swift build --package-path "${ROOT_DIR}" -c "${CONFIGURATION}" --show-bin-path)"
EXECUTABLE_SRC="${BIN_DIR}/${PRODUCT_NAME}"

if [[ ! -x "${EXECUTABLE_SRC}" ]]; then
    echo "Error: Built executable not found at ${EXECUTABLE_SRC}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${EXECUTABLE_SRC}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${INFO_PLIST_SRC}" "${CONTENTS_DIR}/Info.plist"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

echo "==> Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --strict --verbose=2 "${APP_BUNDLE}"

echo "==> Done: ${APP_BUNDLE}"
