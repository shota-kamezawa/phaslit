#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

OUTPUT_DIR="${ROOT_DIR}/docs/images"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output-dir)
            if [[ $# -lt 2 ]]; then
                echo "Error: --output-dir requires a directory path." >&2
                exit 2
            fi
            OUTPUT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/generate-screenshots.sh [--output-dir <dir>]

Generates deterministic Retina (2x) README screenshots by rendering SwiftUI
ContentView offscreen with synthetic 2D stereo spectrum data and mock audio state.

Options:
  --output-dir <dir>  Destination directory for PNG files (default: docs/images).
  -h, --help          Show this help message.
EOF
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            echo "Usage: $0 [--output-dir <dir>]" >&2
            exit 2
            ;;
    esac
done

mkdir -p "${OUTPUT_DIR}"

echo "==> Generating README screenshots into ${OUTPUT_DIR}..."
PHASLIT_SCREENSHOT_OUTPUT_DIR="${OUTPUT_DIR}" \
    "${SCRIPT_DIR}/run-tests.sh" --filter ReadmeScreenshotGeneratorTests

EXPECTED_FILES=(
    "phaslit-main-dark.png"
    "phaslit-main-light.png"
    "phaslit-file-playback-dark.png"
    "phaslit-file-playback-light.png"
)

echo "==> Generated files:"
for file in "${EXPECTED_FILES[@]}"; do
    target="${OUTPUT_DIR}/${file}"
    if [[ ! -f "${target}" ]]; then
        echo "Error: Expected screenshot was not created: ${target}" >&2
        exit 1
    fi
    size_bytes="$(wc -c < "${target}" | tr -d '[:space:]')"
    echo "  - ${target} (${size_bytes} bytes)"
done
