#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

SWIFTC_PATH=""
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC_PATH="$(xcrun --find swiftc 2>/dev/null || true)"
fi
if [[ -z "${SWIFTC_PATH}" ]]; then
    SWIFTC_PATH="$(command -v swiftc || true)"
fi

SWIFT_TEST_ARGS=(--package-path "${ROOT_DIR}")

# Work around a Swift 6.4+ Swift Build bug on macOS Command Line Tools where
# TOOLCHAINS non-deterministically resolves to com.apple.dt.toolchain.XcodeDefault
# instead of org.swift.CommandLineTools, omitting the TestingMacros plugin path.
if [[ -n "${SWIFTC_PATH}" ]]; then
    TOOLCHAIN_USR="$(cd "$(dirname "${SWIFTC_PATH}")/.." && pwd)"
    TESTING_PLUGIN_DIR="${TOOLCHAIN_USR}/lib/swift/host/plugins/testing"
    PLUGIN_SERVER="${TOOLCHAIN_USR}/bin/swift-plugin-server"

    if [[ -d "${TESTING_PLUGIN_DIR}" ]]; then
        if [[ -x "${PLUGIN_SERVER}" ]]; then
            SWIFT_TEST_ARGS+=(
                -Xswiftc -external-plugin-path
                -Xswiftc "${TESTING_PLUGIN_DIR}#${PLUGIN_SERVER}"
            )
        else
            SWIFT_TEST_ARGS+=(
                -Xswiftc -plugin-path
                -Xswiftc "${TESTING_PLUGIN_DIR}"
            )
        fi
    fi
fi

if [[ $# -gt 0 ]]; then
    exec swift test "${SWIFT_TEST_ARGS[@]}" "$@"
else
    exec swift test "${SWIFT_TEST_ARGS[@]}"
fi
