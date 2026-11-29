#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: $0 <expected-semver-X.Y.Z> [info-plist-path]" >&2
    exit 1
fi

EXPECTED_VERSION="$1"
INFO_PLIST_PATH="${2:-${ROOT_DIR}/Resources/Info.plist}"

if [[ ! "${EXPECTED_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Error: バージョンは 'v' なしの 3 桁 SemVer (X.Y.Z) で指定してください (got: '${EXPECTED_VERSION}')." >&2
    exit 1
fi

if [[ ! -f "${INFO_PLIST_PATH}" ]]; then
    echo "Error: Info.plist が見つかりません: ${INFO_PLIST_PATH}" >&2
    exit 1
fi

PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST_PATH}")"
PLIST_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${INFO_PLIST_PATH}")"

if [[ ! "${PLIST_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Error: Info.plist の CFBundleShortVersionString が 3 桁 SemVer (X.Y.Z) ではありません (got: '${PLIST_VERSION}')." >&2
    exit 1
fi

if [[ ! "${PLIST_BUILD}" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: Info.plist の CFBundleVersion が正の整数ではありません (got: '${PLIST_BUILD}')." >&2
    exit 1
fi

if [[ "${PLIST_VERSION}" != "${EXPECTED_VERSION}" ]]; then
    echo "Error: バージョンが一致しません (expected: '${EXPECTED_VERSION}', Info.plist CFBundleShortVersionString: '${PLIST_VERSION}')." >&2
    exit 1
fi

echo "OK: version=${PLIST_VERSION}, build=${PLIST_BUILD} (${INFO_PLIST_PATH})"
