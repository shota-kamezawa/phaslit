#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

MODE="repository"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --staged)
            MODE="staged"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/check-compliance.sh [--staged]

Lightweight compliance checks for Phaslit:
  1. Detects private API references (PrivateFrameworks / dlopen / dlsym) under Sources/ and Resources/.
  2. Detects committed or staged audio asset files (*.mp3, *.wav, *.m4a, *.flac, *.aiff, *.aac).

Options:
  --staged   Inspect git index / staged files (for pre-commit hooks).
  -h, --help Show this help message.
EOF
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            echo "Usage: $0 [--staged]" >&2
            exit 2
            ;;
    esac
done

if ! git -C "${ROOT_DIR}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Error: ${ROOT_DIR} is not inside a git repository." >&2
    exit 1
fi

PRIVATE_API_PATTERN='PrivateFrameworks|(^|[^[:alnum:]_])(dlopen|dlsym)([^[:alnum:]_]|$)'
has_failure=0

# 1. Detect private API / dynamic symbol loading references under Sources/ and Resources/
if [[ "${MODE}" == "staged" ]]; then
    set +e
    api_matches="$(git -C "${ROOT_DIR}" grep --cached -n -I -E "${PRIVATE_API_PATTERN}" -- Sources Resources 2>&1)"
    api_status=$?
    set -e

    if [[ ${api_status} -eq 0 ]]; then
        echo "Error: ステージ済みの Sources/ または Resources/ 内に禁止された非公開 API 参照（PrivateFrameworks / dlopen / dlsym）が検出されました:" >&2
        echo "${api_matches}" >&2
        has_failure=1
    elif [[ ${api_status} -ne 1 ]]; then
        echo "Error: git grep の実行に失敗しました (exit=${api_status}):" >&2
        echo "${api_matches}" >&2
        exit 1
    fi
else
    scan_dirs=()
    if [[ -d "${ROOT_DIR}/Sources" ]]; then
        scan_dirs+=("Sources")
    fi
    if [[ -d "${ROOT_DIR}/Resources" ]]; then
        scan_dirs+=("Resources")
    fi

    if [[ ${#scan_dirs[@]} -gt 0 ]]; then
        set +e
        api_matches="$(cd "${ROOT_DIR}" && grep -rnI -E "${PRIVATE_API_PATTERN}" "${scan_dirs[@]}" 2>&1)"
        api_status=$?
        set -e

        if [[ ${api_status} -eq 0 ]]; then
            echo "Error: Sources/ または Resources/ 内に禁止された非公開 API 参照（PrivateFrameworks / dlopen / dlsym）が検出されました:" >&2
            echo "${api_matches}" >&2
            has_failure=1
        elif [[ ${api_status} -ne 1 ]]; then
            echo "Error: grep の実行に失敗しました (exit=${api_status}):" >&2
            echo "${api_matches}" >&2
            exit 1
        fi
    fi
fi

# 2. Detect tracked (or staged) audio asset files
audio_matches=()
if [[ "${MODE}" == "staged" ]]; then
    while IFS= read -r -d '' file; do
        case "${file}" in
            *.[Mm][Pp]3|*.[Ww][Aa][Vv]|*.[Mm]4[Aa]|*.[Ff][Ll][Aa][Cc]|*.[Aa][Ii][Ff][Ff]|*.[Aa][Aa][Cc])
                audio_matches+=("${file}")
                ;;
        esac
    done < <(git -C "${ROOT_DIR}" diff --cached --name-only --diff-filter=ACMR -z)
else
    while IFS= read -r -d '' file; do
        case "${file}" in
            *.[Mm][Pp]3|*.[Ww][Aa][Vv]|*.[Mm]4[Aa]|*.[Ff][Ll][Aa][Cc]|*.[Aa][Ii][Ff][Ff]|*.[Aa][Aa][Cc])
                audio_matches+=("${file}")
                ;;
        esac
    done < <(git -C "${ROOT_DIR}" ls-files -z)
fi

if [[ ${#audio_matches[@]} -gt 0 ]]; then
    if [[ "${MODE}" == "staged" ]]; then
        echo "Error: 検証用の音声ファイルがステージされています（コミット不可）:" >&2
    else
        echo "Error: 検証用の音声ファイルがリポジトリ追跡対象に含まれています:" >&2
    fi
    for file in "${audio_matches[@]}"; do
        echo "  ${file}" >&2
    done
    has_failure=1
fi

if [[ ${has_failure} -ne 0 ]]; then
    exit 1
fi

echo "OK: compliance checks passed (mode: ${MODE})"
