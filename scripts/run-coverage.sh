#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

RUN_TESTS=1
TEST_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-tests)
            RUN_TESTS=0
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/run-coverage.sh [--skip-tests] [swift-test-args...]

Runs unit tests with SwiftPM code coverage enabled and summarizes coverage for
production sources under Sources/ (excluding Tests/ and .build/).

Options:
  --skip-tests  Skip running tests and summarize existing coverage data under .build/.
  -h, --help    Show this help message.

Environment:
  GITHUB_ACTIONS       When set to "true", also emits a ::notice workflow annotation.
  GITHUB_STEP_SUMMARY  When set, appends a Markdown coverage summary table to the file.
EOF
            exit 0
            ;;
        --)
            shift
            while [[ $# -gt 0 ]]; do
                TEST_ARGS+=("$1")
                shift
            done
            ;;
        *)
            TEST_ARGS+=("$1")
            shift
            ;;
    esac
done

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required to summarize code coverage." >&2
    exit 1
fi

CODECOV_JSON="$("${SCRIPT_DIR}/run-tests.sh" --show-codecov-path)"
CODECOV_DIR="$(dirname "${CODECOV_JSON}")"
PRODUCTS_DIR="$(dirname "${CODECOV_DIR}")"
PROFDATA_PATH="${CODECOV_DIR}/default.profdata"

if [[ ${RUN_TESTS} -eq 1 ]]; then
    # Remove stale coverage artifacts (e.g. from restored CI caches or previous runs)
    # so old .profraw files are never merged into the current run.
    if [[ -d "${CODECOV_DIR}" ]]; then
        rm -f "${CODECOV_DIR}"/*.profraw "${PROFDATA_PATH}" "${CODECOV_JSON}"
    fi

    if [[ ${#TEST_ARGS[@]} -gt 0 ]]; then
        "${SCRIPT_DIR}/run-tests.sh" --enable-code-coverage "${TEST_ARGS[@]}"
    else
        "${SCRIPT_DIR}/run-tests.sh" --enable-code-coverage
    fi
fi

LLVM_COV_PATH=""
if command -v xcrun >/dev/null 2>&1; then
    LLVM_COV_PATH="$(xcrun --find llvm-cov 2>/dev/null || true)"
fi
if [[ -z "${LLVM_COV_PATH}" ]]; then
    LLVM_COV_PATH="$(command -v llvm-cov || true)"
fi

TEST_BINARIES=()
if [[ -d "${PRODUCTS_DIR}" ]]; then
    while IFS= read -r -d '' bin_path; do
        TEST_BINARIES+=("${bin_path}")
    done < <(find "${PRODUCTS_DIR}" -mindepth 4 -maxdepth 4 -path '*.xctest/Contents/MacOS/*' -type f -print0)
fi

EXPORT_TMP=""
cleanup() {
    if [[ -n "${EXPORT_TMP}" && -f "${EXPORT_TMP}" ]]; then
        rm -f "${EXPORT_TMP}"
    fi
}
trap cleanup EXIT

COVERAGE_INPUT_JSON=""

# Swift 6.4+ (Swift Build) produces one .xctest bundle per test target, while
# SwiftPM's default codecov JSON may only export one bundle (omitting targets
# such as PhaslitBenchmark). Exporting directly from default.profdata across all
# discovered .xctest binaries guarantees complete coverage on both Swift Build
# and native SwiftPM layouts.
if [[ -n "${LLVM_COV_PATH}" && -f "${PROFDATA_PATH}" && ${#TEST_BINARIES[@]} -gt 0 ]]; then
    EXPORT_TMP="$(mktemp "${TMPDIR:-/tmp}/phaslit-coverage.XXXXXX")"
    LLVM_COV_ARGS=(export -summary-only "-instr-profile=${PROFDATA_PATH}" "${TEST_BINARIES[0]}")
    for ((i = 1; i < ${#TEST_BINARIES[@]}; i++)); do
        LLVM_COV_ARGS+=(-object "${TEST_BINARIES[i]}")
    done

    if "${LLVM_COV_PATH}" "${LLVM_COV_ARGS[@]}" > "${EXPORT_TMP}"; then
        COVERAGE_INPUT_JSON="${EXPORT_TMP}"
    else
        echo "Warning: llvm-cov export failed; falling back to ${CODECOV_JSON}" >&2
        rm -f "${EXPORT_TMP}"
        EXPORT_TMP=""
    fi
fi

if [[ -z "${COVERAGE_INPUT_JSON}" ]]; then
    if [[ ! -f "${CODECOV_JSON}" ]]; then
        echo "Error: Coverage JSON not found at ${CODECOV_JSON}" >&2
        exit 1
    fi
    COVERAGE_INPUT_JSON="${CODECOV_JSON}"
fi

python3 - "${ROOT_DIR}" "${COVERAGE_INPUT_JSON}" <<'PY'
import json
import os
import subprocess
import sys

root_dir = os.path.realpath(sys.argv[1])
json_path = sys.argv[2]
sources_dir = os.path.join(root_dir, "Sources")

PREFERRED_TARGET_ORDER = [
    "CPhaslitAtomics",
    "PhaslitDSP",
    "PhaslitCoreAudioHAL",
    "PhaslitLiveCapture",
    "PhaslitFilePlayback",
    "PhaslitInputMonitor",
    "PhaslitApplication",
    "PhaslitApp",
    "PhaslitBenchmark",
]

KNOWN_LAYER_DIRS = {"Core", "Audio", "Application", "Presentation"}


def load_package_target_paths(package_root: str) -> list[tuple[str, str]]:
    """Resolves (real_path, target_name) for non-test targets via `swift package dump-package`."""
    try:
        proc = subprocess.run(
            ["swift", "package", "--package-path", package_root, "dump-package"],
            check=True,
            capture_output=True,
            text=True,
        )
        manifest = json.loads(proc.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        return []

    resolved: list[tuple[str, str]] = []
    for target in manifest.get("targets", []):
        if target.get("type") == "test":
            continue
        name = target.get("name")
        if not name:
            continue
        rel_path = target.get("path") or os.path.join("Sources", name)
        abs_path = os.path.realpath(os.path.join(package_root, rel_path))
        resolved.append((abs_path, name))

    # Match most specific (deepest) target path first.
    resolved.sort(key=lambda item: len(item[0]), reverse=True)
    return resolved


PACKAGE_TARGET_PATHS = load_package_target_paths(root_dir)


def resolve_target_name(file_real: str, parts: list[str]) -> str:
    for target_dir, target_name in PACKAGE_TARGET_PATHS:
        try:
            if os.path.commonpath([target_dir, file_real]) == target_dir:
                return target_name
        except ValueError:
            continue

    # Fallback when `swift package dump-package` is unavailable:
    # support both `Sources/<Layer>/<Target>/...` and legacy `Sources/<Target>/...`.
    if len(parts) >= 3 and parts[0] in KNOWN_LAYER_DIRS:
        return parts[1]
    return parts[0]


def pct(covered: int, count: int) -> float:
    return (covered / count * 100.0) if count > 0 else 0.0


def fmt_metric_plain(covered: int, count: int) -> str:
    return f"{pct(covered, count):5.1f}% ({covered:5d}/{count:5d})"


def fmt_metric_md(covered: int, count: int) -> str:
    return f"{pct(covered, count):.1f}% ({covered}/{count})"


def new_bucket() -> dict:
    return {
        "lines_covered": 0,
        "lines_count": 0,
        "functions_covered": 0,
        "functions_count": 0,
        "regions_covered": 0,
        "regions_count": 0,
    }


def add_to_bucket(bucket: dict, summary: dict) -> None:
    lines = summary.get("lines", {})
    functions = summary.get("functions", {})
    regions = summary.get("regions", {})
    bucket["lines_covered"] += int(lines.get("covered", 0))
    bucket["lines_count"] += int(lines.get("count", 0))
    bucket["functions_covered"] += int(functions.get("covered", 0))
    bucket["functions_count"] += int(functions.get("count", 0))
    bucket["regions_covered"] += int(regions.get("covered", 0))
    bucket["regions_count"] += int(regions.get("count", 0))


with open(json_path, "r", encoding="utf-8") as fh:
    payload = json.load(fh)

data_entries = payload.get("data", [])
if not data_entries:
    print("Error: Coverage JSON contains no data entries.", file=sys.stderr)
    sys.exit(1)

file_buckets: dict[str, dict] = {}
for entry in data_entries:
    for file_item in entry.get("files", []):
        filename = file_item.get("filename", "")
        if not filename:
            continue
        file_real = os.path.realpath(filename)
        try:
            common = os.path.commonpath([sources_dir, file_real])
        except ValueError:
            continue
        if common != sources_dir:
            continue

        rel_from_sources = os.path.relpath(file_real, sources_dir)
        parts = rel_from_sources.split(os.sep)
        if not parts:
            continue
        display_path = os.path.join("Sources", rel_from_sources).replace(os.sep, "/")

        summary = file_item.get("summary", {})
        if display_path not in file_buckets:
            file_buckets[display_path] = {
                "target": resolve_target_name(file_real, parts),
                "metrics": new_bucket(),
            }
        add_to_bucket(file_buckets[display_path]["metrics"], summary)

if not file_buckets:
    print("Error: No production files under Sources/ were found in coverage data.", file=sys.stderr)
    sys.exit(1)

targets: dict[str, dict] = {}
total = new_bucket()

for display_path, info in file_buckets.items():
    target = info["target"]
    m = info["metrics"]
    if target not in targets:
        targets[target] = new_bucket()
    for key in total:
        targets[target][key] += m[key]
        total[key] += m[key]


def target_sort_key(name: str) -> tuple[int, str]:
    try:
        return (PREFERRED_TARGET_ORDER.index(name), name)
    except ValueError:
        return (len(PREFERRED_TARGET_ORDER), name)


ordered_targets = sorted(targets.keys(), key=target_sort_key)
ordered_files = sorted(
    file_buckets.keys(),
    key=lambda p: (target_sort_key(file_buckets[p]["target"]), p),
)

# 1. Plain-text output for local terminal & CI logs
target_col_width = max(len("Target"), *(len(t) for t in ordered_targets))
metric_col_width = 20  # e.g. "100.0% (12799/16622)"
sep_len = target_col_width + 2 + metric_col_width * 3 + 4

print()
print("=== Code Coverage (Sources/) ===")
print()
print(
    f"{'Target':<{target_col_width}}  "
    f"{'Lines':<{metric_col_width}}  "
    f"{'Functions':<{metric_col_width}}  "
    f"Regions"
)
print("-" * sep_len)
for t in ordered_targets:
    m = targets[t]
    print(
        f"{t:<{target_col_width}}  "
        f"{fmt_metric_plain(m['lines_covered'], m['lines_count']):<{metric_col_width}}  "
        f"{fmt_metric_plain(m['functions_covered'], m['functions_count']):<{metric_col_width}}  "
        f"{fmt_metric_plain(m['regions_covered'], m['regions_count'])}"
    )
print("-" * sep_len)
print(
    f"{'Total':<{target_col_width}}  "
    f"{fmt_metric_plain(total['lines_covered'], total['lines_count']):<{metric_col_width}}  "
    f"{fmt_metric_plain(total['functions_covered'], total['functions_count']):<{metric_col_width}}  "
    f"{fmt_metric_plain(total['regions_covered'], total['regions_count'])}"
)

file_col_width = max(len("File"), *(len(p) for p in ordered_files))
file_sep_len = file_col_width + 2 + metric_col_width * 3 + 4
print()
print(f"--- File-by-file Coverage ({len(ordered_files)} files) ---")
print()
print(
    f"{'File':<{file_col_width}}  "
    f"{'Lines':<{metric_col_width}}  "
    f"{'Functions':<{metric_col_width}}  "
    f"Regions"
)
print("-" * file_sep_len)
for p in ordered_files:
    m = file_buckets[p]["metrics"]
    print(
        f"{p:<{file_col_width}}  "
        f"{fmt_metric_plain(m['lines_covered'], m['lines_count']):<{metric_col_width}}  "
        f"{fmt_metric_plain(m['functions_covered'], m['functions_count']):<{metric_col_width}}  "
        f"{fmt_metric_plain(m['regions_covered'], m['regions_count'])}"
    )
print()

# 2. GitHub Actions Workflow Annotation (single ::notice)
if os.environ.get("GITHUB_ACTIONS", "").lower() == "true":
    target_parts = [
        f"{t}: {pct(targets[t]['lines_covered'], targets[t]['lines_count']):.1f}%"
        for t in ordered_targets
    ]
    notice_msg = (
        f"Total: {fmt_metric_md(total['lines_covered'], total['lines_count'])} lines, "
        f"{fmt_metric_md(total['functions_covered'], total['functions_count'])} functions, "
        f"{fmt_metric_md(total['regions_covered'], total['regions_count'])} regions | "
        + " | ".join(target_parts)
    )
    print(f"::notice title=Code Coverage::{notice_msg}")

# 3. GitHub Actions Job Summary ($GITHUB_STEP_SUMMARY)
summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "")
if summary_path:
    lines_out = [
        "## Code Coverage",
        "",
        "| Target | Lines | Functions | Regions |",
        "| :--- | ---: | ---: | ---: |",
    ]
    for t in ordered_targets:
        m = targets[t]
        lines_out.append(
            f"| `{t}` | {fmt_metric_md(m['lines_covered'], m['lines_count'])} "
            f"| {fmt_metric_md(m['functions_covered'], m['functions_count'])} "
            f"| {fmt_metric_md(m['regions_covered'], m['regions_count'])} |"
        )
    lines_out.append(
        f"| **Total** | **{fmt_metric_md(total['lines_covered'], total['lines_count'])}** "
        f"| **{fmt_metric_md(total['functions_covered'], total['functions_count'])}** "
        f"| **{fmt_metric_md(total['regions_covered'], total['regions_count'])}** |"
    )
    lines_out.extend(
        [
            "",
            "<details>",
            f"<summary>File-by-file breakdown ({len(ordered_files)} files)</summary>",
            "",
            "| File | Lines | Functions | Regions |",
            "| :--- | ---: | ---: | ---: |",
        ]
    )
    for p in ordered_files:
        m = file_buckets[p]["metrics"]
        lines_out.append(
            f"| `{p}` | {fmt_metric_md(m['lines_covered'], m['lines_count'])} "
            f"| {fmt_metric_md(m['functions_covered'], m['functions_count'])} "
            f"| {fmt_metric_md(m['regions_covered'], m['regions_count'])} |"
        )
    lines_out.extend(["", "</details>", ""])

    with open(summary_path, "a", encoding="utf-8") as sf:
        sf.write("\n".join(lines_out))
PY
