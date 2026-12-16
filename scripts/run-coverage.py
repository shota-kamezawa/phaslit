#!/usr/bin/env python3
"""Run unit tests with SwiftPM code coverage and summarize Sources/ coverage."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Mapping

PREFERRED_TARGET_ORDER: tuple[str, ...] = (
    "CPhaslitAtomics",
    "PhaslitDSP",
    "PhaslitCoreAudioHAL",
    "PhaslitLiveCapture",
    "PhaslitFilePlayback",
    "PhaslitInputMonitor",
    "PhaslitApplication",
    "PhaslitApp",
    "PhaslitBenchmark",
)

MIN_TOTAL_LINE_COVERAGE: float = 75.0

MIN_TARGET_LINE_COVERAGE: dict[str, float] = {
    "CPhaslitAtomics": 90.0,
    "PhaslitDSP": 90.0,
    "PhaslitCoreAudioHAL": 70.0,
    "PhaslitLiveCapture": 55.0,
    "PhaslitFilePlayback": 80.0,
    "PhaslitInputMonitor": 70.0,
    "PhaslitApplication": 85.0,
    "PhaslitApp": 60.0,
    "PhaslitBenchmark": 90.0,
}

CLANG_COVERAGE_FLAGS: tuple[str, ...] = (
    "-Xcc",
    "-fprofile-instr-generate",
    "-Xcc",
    "-fcoverage-mapping",
)

KNOWN_LAYER_DIRS: frozenset[str] = frozenset(
    {"Core", "Audio", "Application", "Presentation"}
)

USAGE_TEXT = """\
Usage: python3 scripts/run-coverage.py [--skip-tests] [--no-threshold] [swift-test-args...]

Runs unit tests with SwiftPM code coverage enabled, summarizes coverage for
production sources under Sources/ (excluding Tests/ and .build/), and verifies
minimum line coverage thresholds (Total and per-target).

Options:
  --skip-tests    Skip running tests and summarize existing coverage data under .build/.
  --no-threshold  Skip minimum line coverage threshold checks.
  -h, --help      Show this help message.

Notes:
  Threshold checks are automatically skipped when partial test selection flags
  (--filter / --skip) are forwarded to `swift test`.

Environment:
  GITHUB_ACTIONS       When set to "true", also emits ::notice / ::error workflow annotations.
  GITHUB_STEP_SUMMARY  When set, appends a Markdown coverage summary table to the file.
"""


class CoverageError(Exception):
    pass


@dataclass(frozen=True)
class CoverageOptions:
    run_tests: bool = True
    enforce_thresholds: bool = True
    test_args: tuple[str, ...] = ()


@dataclass(frozen=True)
class ThresholdViolation:
    scope: str
    actual_pct: float | None
    covered: int | None
    count: int | None
    minimum_pct: float

    def format_message(self) -> str:
        if self.actual_pct is None or self.covered is None or self.count is None:
            return (
                f"{self.scope}: missing from coverage data "
                f"(minimum {self.minimum_pct:.1f}%)"
            )
        return (
            f"{self.scope}: {self.actual_pct:.2f}% "
            f"({self.covered}/{self.count}) < minimum {self.minimum_pct:.1f}%"
        )


def parse_args(argv: list[str] | None = None) -> CoverageOptions:
    raw = list(sys.argv[1:] if argv is None else argv)
    run_tests = True
    enforce_thresholds = True
    test_args: list[str] = []

    i = 0
    while i < len(raw):
        arg = raw[i]
        if arg == "--skip-tests":
            run_tests = False
            i += 1
        elif arg == "--no-threshold":
            enforce_thresholds = False
            i += 1
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        elif arg == "--":
            test_args.extend(raw[i + 1 :])
            break
        else:
            test_args.append(arg)
            i += 1

    return CoverageOptions(
        run_tests=run_tests,
        enforce_thresholds=enforce_thresholds,
        test_args=tuple(test_args),
    )


def has_partial_test_filter(test_args: tuple[str, ...] | list[str]) -> bool:
    """Return True when swift test arguments restrict which tests run."""
    for arg in test_args:
        if arg in ("--filter", "--skip") or arg.startswith(("--filter=", "--skip=")):
            return True
    return False


def find_llvm_cov() -> str | None:
    if shutil.which("xcrun"):
        try:
            proc = subprocess.run(
                ["xcrun", "--find", "llvm-cov"],
                check=True,
                capture_output=True,
                text=True,
            )
            found = proc.stdout.strip()
            if found:
                return found
        except (OSError, subprocess.SubprocessError):
            pass
    return shutil.which("llvm-cov")


def discover_test_binaries(products_dir: Path) -> list[Path]:
    if not products_dir.is_dir():
        return []
    return sorted(
        path
        for path in products_dir.glob("*.xctest/Contents/MacOS/*")
        if path.is_file()
    )


def remove_stale_coverage_artifacts(
    codecov_dir: Path, profdata_path: Path, codecov_json: Path
) -> None:
    """Remove stale coverage artifacts so old .profraw files are never merged."""
    if not codecov_dir.is_dir():
        return
    for profraw in codecov_dir.glob("*.profraw"):
        profraw.unlink(missing_ok=True)
    profdata_path.unlink(missing_ok=True)
    codecov_json.unlink(missing_ok=True)


def load_coverage_payload(
    llvm_cov_path: str | None,
    profdata_path: Path,
    test_binaries: list[Path],
    codecov_json: Path,
) -> dict[str, Any]:
    """Export coverage directly from default.profdata across all .xctest bundles,
    falling back to SwiftPM's default codecov JSON when unavailable.

    Swift 6.4+ (Swift Build) produces one .xctest bundle per test target, while
    SwiftPM's default codecov JSON may only export one bundle (omitting targets
    such as PhaslitBenchmark). Exporting across all discovered .xctest binaries
    guarantees complete coverage on both Swift Build and native SwiftPM layouts.
    """
    if llvm_cov_path and profdata_path.is_file() and test_binaries:
        cmd = [
            llvm_cov_path,
            "export",
            "-summary-only",
            f"-instr-profile={profdata_path}",
            str(test_binaries[0]),
        ]
        for binary in test_binaries[1:]:
            cmd.extend(["-object", str(binary)])

        try:
            proc = subprocess.run(
                cmd,
                check=True,
                capture_output=True,
                text=True,
            )
            return json.loads(proc.stdout)
        except (OSError, subprocess.SubprocessError, ValueError):
            print(
                f"Warning: llvm-cov export failed; falling back to {codecov_json}",
                file=sys.stderr,
            )

    if not codecov_json.is_file():
        raise CoverageError(f"Coverage JSON not found at {codecov_json}")

    try:
        with codecov_json.open("r", encoding="utf-8") as fh:
            return json.load(fh)
    except ValueError as exc:
        raise CoverageError(
            f"Invalid coverage JSON at {codecov_json}: {exc}"
        ) from exc


def load_package_target_paths(package_root: str) -> list[tuple[str, str]]:
    """Resolve (real_path, target_name) for non-test targets via `swift package dump-package`."""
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
        resolved.append((abs_path, str(name)))

    # Match most specific (deepest) target path first.
    resolved.sort(key=lambda item: len(item[0]), reverse=True)
    return resolved


def resolve_target_name(
    file_real: str,
    parts: list[str],
    package_target_paths: list[tuple[str, str]],
) -> str:
    for target_dir, target_name in package_target_paths:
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


def new_bucket() -> dict[str, int]:
    return {
        "lines_covered": 0,
        "lines_count": 0,
        "functions_covered": 0,
        "functions_count": 0,
        "regions_covered": 0,
        "regions_count": 0,
    }


def add_to_bucket(bucket: dict[str, int], summary: dict[str, Any]) -> None:
    lines = summary.get("lines", {})
    functions = summary.get("functions", {})
    regions = summary.get("regions", {})
    bucket["lines_covered"] += int(lines.get("covered", 0))
    bucket["lines_count"] += int(lines.get("count", 0))
    bucket["functions_covered"] += int(functions.get("covered", 0))
    bucket["functions_count"] += int(functions.get("count", 0))
    bucket["regions_covered"] += int(regions.get("covered", 0))
    bucket["regions_count"] += int(regions.get("count", 0))


def target_sort_key(name: str) -> tuple[int, str]:
    try:
        return (PREFERRED_TARGET_ORDER.index(name), name)
    except ValueError:
        return (len(PREFERRED_TARGET_ORDER), name)


def aggregate_coverage(
    payload: dict[str, Any],
    root_dir: str,
    package_target_paths: list[tuple[str, str]],
) -> tuple[dict[str, dict[str, int]], dict[str, dict[str, Any]], dict[str, int]]:
    real_root = os.path.realpath(root_dir)
    sources_dir = os.path.join(real_root, "Sources")

    data_entries = payload.get("data", [])
    if not data_entries:
        raise CoverageError("Coverage JSON contains no data entries.")

    file_buckets: dict[str, dict[str, Any]] = {}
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
            display_path = os.path.join("Sources", rel_from_sources).replace(
                os.sep, "/"
            )

            summary = file_item.get("summary", {})
            if display_path not in file_buckets:
                file_buckets[display_path] = {
                    "target": resolve_target_name(
                        file_real, parts, package_target_paths
                    ),
                    "metrics": new_bucket(),
                }
            add_to_bucket(file_buckets[display_path]["metrics"], summary)

    if not file_buckets:
        raise CoverageError(
            "No production files under Sources/ were found in coverage data."
        )

    targets: dict[str, dict[str, int]] = {}
    total = new_bucket()

    for info in file_buckets.values():
        target = info["target"]
        metrics = info["metrics"]
        if target not in targets:
            targets[target] = new_bucket()
        for key in total:
            targets[target][key] += metrics[key]
            total[key] += metrics[key]

    return targets, file_buckets, total


def evaluate_thresholds(
    targets: Mapping[str, Mapping[str, int]],
    total: Mapping[str, int],
    *,
    min_total: float | None = MIN_TOTAL_LINE_COVERAGE,
    min_targets: Mapping[str, float] | None = None,
) -> list[ThresholdViolation]:
    """Evaluate minimum line coverage thresholds for Total and each configured target."""
    resolved_target_mins = (
        MIN_TARGET_LINE_COVERAGE if min_targets is None else min_targets
    )
    violations: list[ThresholdViolation] = []

    if min_total is not None:
        total_covered = total["lines_covered"]
        total_count = total["lines_count"]
        total_pct = pct(total_covered, total_count)
        if total_pct < min_total:
            violations.append(
                ThresholdViolation(
                    scope="Total",
                    actual_pct=total_pct,
                    covered=total_covered,
                    count=total_count,
                    minimum_pct=min_total,
                )
            )

    for target_name in sorted(resolved_target_mins.keys(), key=target_sort_key):
        minimum_pct = resolved_target_mins[target_name]
        if target_name not in targets:
            violations.append(
                ThresholdViolation(
                    scope=target_name,
                    actual_pct=None,
                    covered=None,
                    count=None,
                    minimum_pct=minimum_pct,
                )
            )
            continue

        metrics = targets[target_name]
        covered = metrics["lines_covered"]
        count = metrics["lines_count"]
        actual_pct = pct(covered, count)
        if actual_pct < minimum_pct:
            violations.append(
                ThresholdViolation(
                    scope=target_name,
                    actual_pct=actual_pct,
                    covered=covered,
                    count=count,
                    minimum_pct=minimum_pct,
                )
            )

    return violations


def fmt_threshold_plain(actual_pct: float, minimum_pct: float | None) -> str:
    if minimum_pct is None:
        return "-"
    status = "PASS" if actual_pct >= minimum_pct else "FAIL"
    return f">={minimum_pct:5.1f}% [{status}]"


def fmt_threshold_md(actual_pct: float, minimum_pct: float | None) -> str:
    if minimum_pct is None:
        return "-"
    status = "PASS" if actual_pct >= minimum_pct else "FAIL"
    return f">={minimum_pct:.1f}% ({status})"


def format_plain_report(
    targets: dict[str, dict[str, int]],
    file_buckets: dict[str, dict[str, Any]],
    total: dict[str, int],
    *,
    min_total: float | None = None,
    min_targets: Mapping[str, float] | None = None,
) -> str:
    ordered_targets = sorted(targets.keys(), key=target_sort_key)
    ordered_files = sorted(
        file_buckets.keys(),
        key=lambda p: (target_sort_key(file_buckets[p]["target"]), p),
    )

    show_thresholds = min_total is not None or bool(min_targets)
    target_mins = min_targets or {}

    target_col_width = max(len("Target"), *(len(t) for t in ordered_targets))
    metric_col_width = 20  # e.g. "100.0% (12799/16622)"
    threshold_col_width = 15  # e.g. ">=100.0% [PASS]"

    if show_thresholds:
        header = (
            f"{'Target':<{target_col_width}}  "
            f"{'Lines':<{metric_col_width}}  "
            f"{'Min Lines':<{threshold_col_width}}  "
            f"{'Functions':<{metric_col_width}}  "
            "Regions"
        )
        sep_len = (
            target_col_width + 2 + metric_col_width * 3 + threshold_col_width + 6
        )
    else:
        header = (
            f"{'Target':<{target_col_width}}  "
            f"{'Lines':<{metric_col_width}}  "
            f"{'Functions':<{metric_col_width}}  "
            "Regions"
        )
        sep_len = target_col_width + 2 + metric_col_width * 3 + 4

    lines: list[str] = [
        "",
        "=== Code Coverage (Sources/) ===",
        "",
        header,
        "-" * sep_len,
    ]
    for t in ordered_targets:
        m = targets[t]
        if show_thresholds:
            min_str = fmt_threshold_plain(
                pct(m["lines_covered"], m["lines_count"]), target_mins.get(t)
            )
            lines.append(
                f"{t:<{target_col_width}}  "
                f"{fmt_metric_plain(m['lines_covered'], m['lines_count']):<{metric_col_width}}  "
                f"{min_str:<{threshold_col_width}}  "
                f"{fmt_metric_plain(m['functions_covered'], m['functions_count']):<{metric_col_width}}  "
                f"{fmt_metric_plain(m['regions_covered'], m['regions_count'])}"
            )
        else:
            lines.append(
                f"{t:<{target_col_width}}  "
                f"{fmt_metric_plain(m['lines_covered'], m['lines_count']):<{metric_col_width}}  "
                f"{fmt_metric_plain(m['functions_covered'], m['functions_count']):<{metric_col_width}}  "
                f"{fmt_metric_plain(m['regions_covered'], m['regions_count'])}"
            )

    if show_thresholds:
        total_min_str = fmt_threshold_plain(
            pct(total["lines_covered"], total["lines_count"]), min_total
        )
        total_row = (
            f"{'Total':<{target_col_width}}  "
            f"{fmt_metric_plain(total['lines_covered'], total['lines_count']):<{metric_col_width}}  "
            f"{total_min_str:<{threshold_col_width}}  "
            f"{fmt_metric_plain(total['functions_covered'], total['functions_count']):<{metric_col_width}}  "
            f"{fmt_metric_plain(total['regions_covered'], total['regions_count'])}"
        )
    else:
        total_row = (
            f"{'Total':<{target_col_width}}  "
            f"{fmt_metric_plain(total['lines_covered'], total['lines_count']):<{metric_col_width}}  "
            f"{fmt_metric_plain(total['functions_covered'], total['functions_count']):<{metric_col_width}}  "
            f"{fmt_metric_plain(total['regions_covered'], total['regions_count'])}"
        )

    lines.extend(["-" * sep_len, total_row])

    file_col_width = max(len("File"), *(len(p) for p in ordered_files))
    file_sep_len = file_col_width + 2 + metric_col_width * 3 + 4
    lines.extend(
        [
            "",
            f"--- File-by-file Coverage ({len(ordered_files)} files) ---",
            "",
            (
                f"{'File':<{file_col_width}}  "
                f"{'Lines':<{metric_col_width}}  "
                f"{'Functions':<{metric_col_width}}  "
                "Regions"
            ),
            "-" * file_sep_len,
        ]
    )
    for p in ordered_files:
        m = file_buckets[p]["metrics"]
        lines.append(
            f"{p:<{file_col_width}}  "
            f"{fmt_metric_plain(m['lines_covered'], m['lines_count']):<{metric_col_width}}  "
            f"{fmt_metric_plain(m['functions_covered'], m['functions_count']):<{metric_col_width}}  "
            f"{fmt_metric_plain(m['regions_covered'], m['regions_count'])}"
        )
    lines.append("")
    return "\n".join(lines)


def format_github_notice(
    targets: dict[str, dict[str, int]],
    total: dict[str, int],
) -> str:
    ordered_targets = sorted(targets.keys(), key=target_sort_key)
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
    return f"::notice title=Code Coverage::{notice_msg}"


def format_github_threshold_error(violations: list[ThresholdViolation]) -> str:
    details = "; ".join(v.format_message() for v in violations)
    return f"::error title=Code Coverage Threshold::{details}"


def format_github_step_summary(
    targets: dict[str, dict[str, int]],
    file_buckets: dict[str, dict[str, Any]],
    total: dict[str, int],
    *,
    min_total: float | None = None,
    min_targets: Mapping[str, float] | None = None,
    violations: list[ThresholdViolation] | None = None,
) -> str:
    ordered_targets = sorted(targets.keys(), key=target_sort_key)
    ordered_files = sorted(
        file_buckets.keys(),
        key=lambda p: (target_sort_key(file_buckets[p]["target"]), p),
    )

    show_thresholds = min_total is not None or bool(min_targets)
    target_mins = min_targets or {}

    lines_out = ["## Code Coverage", ""]
    if show_thresholds:
        lines_out.extend(
            [
                "| Target | Lines | Min Lines | Functions | Regions |",
                "| :--- | ---: | ---: | ---: | ---: |",
            ]
        )
        for t in ordered_targets:
            m = targets[t]
            min_md = fmt_threshold_md(
                pct(m["lines_covered"], m["lines_count"]), target_mins.get(t)
            )
            lines_out.append(
                f"| `{t}` | {fmt_metric_md(m['lines_covered'], m['lines_count'])} "
                f"| {min_md} "
                f"| {fmt_metric_md(m['functions_covered'], m['functions_count'])} "
                f"| {fmt_metric_md(m['regions_covered'], m['regions_count'])} |"
            )
        total_min_md = fmt_threshold_md(
            pct(total["lines_covered"], total["lines_count"]), min_total
        )
        lines_out.append(
            f"| **Total** | **{fmt_metric_md(total['lines_covered'], total['lines_count'])}** "
            f"| **{total_min_md}** "
            f"| **{fmt_metric_md(total['functions_covered'], total['functions_count'])}** "
            f"| **{fmt_metric_md(total['regions_covered'], total['regions_count'])}** |"
        )
    else:
        lines_out.extend(
            [
                "| Target | Lines | Functions | Regions |",
                "| :--- | ---: | ---: | ---: |",
            ]
        )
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

    if violations:
        lines_out.extend(
            [
                "",
                "### Threshold Violations",
                "",
                *(f"- {v.format_message()}" for v in violations),
            ]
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
    return "\n".join(lines_out)


def main(
    argv: list[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    min_total: float | None = MIN_TOTAL_LINE_COVERAGE,
    min_targets: Mapping[str, float] | None = None,
) -> int:
    options = parse_args(argv)
    env = os.environ if environ is None else environ
    resolved_target_mins = (
        MIN_TARGET_LINE_COVERAGE if min_targets is None else min_targets
    )

    resolved_root = (
        Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    )
    run_tests_script = resolved_root / "scripts" / "run-tests.py"

    try:
        proc = subprocess.run(
            [sys.executable, str(run_tests_script), "--show-codecov-path"],
            check=True,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"Error: Failed to resolve codecov path: {exc}", file=sys.stderr)
        return 1

    codecov_json = Path(proc.stdout.strip())
    codecov_dir = codecov_json.parent
    products_dir = codecov_dir.parent
    profdata_path = codecov_dir / "default.profdata"

    if options.run_tests:
        remove_stale_coverage_artifacts(codecov_dir, profdata_path, codecov_json)
        # Swift 6.3 and earlier (native SwiftPM) do not pass coverage instrumentation
        # flags to C/Clang targets such as CPhaslitAtomics under --enable-code-coverage.
        test_cmd = [
            sys.executable,
            str(run_tests_script),
            "--enable-code-coverage",
            *CLANG_COVERAGE_FLAGS,
            *options.test_args,
        ]
        result = subprocess.run(test_cmd)
        if result.returncode != 0:
            return result.returncode

    llvm_cov_path = find_llvm_cov()
    test_binaries = discover_test_binaries(products_dir)

    try:
        payload = load_coverage_payload(
            llvm_cov_path, profdata_path, test_binaries, codecov_json
        )
        package_target_paths = load_package_target_paths(str(resolved_root))
        targets, file_buckets, total = aggregate_coverage(
            payload, str(resolved_root), package_target_paths
        )
    except CoverageError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    check_thresholds = options.enforce_thresholds
    skipped_due_to_filter = False
    if check_thresholds and has_partial_test_filter(options.test_args):
        check_thresholds = False
        skipped_due_to_filter = True

    violations: list[ThresholdViolation] = []
    report_min_total: float | None = None
    report_min_targets: Mapping[str, float] | None = None
    if check_thresholds:
        report_min_total = min_total
        report_min_targets = resolved_target_mins
        violations = evaluate_thresholds(
            targets,
            total,
            min_total=min_total,
            min_targets=resolved_target_mins,
        )

    print(
        format_plain_report(
            targets,
            file_buckets,
            total,
            min_total=report_min_total,
            min_targets=report_min_targets,
        )
    )

    is_github_actions = env.get("GITHUB_ACTIONS", "").lower() == "true"
    if is_github_actions:
        print(format_github_notice(targets, total))

    summary_path = env.get("GITHUB_STEP_SUMMARY", "")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as sf:
            sf.write(
                format_github_step_summary(
                    targets,
                    file_buckets,
                    total,
                    min_total=report_min_total,
                    min_targets=report_min_targets,
                    violations=violations,
                )
            )

    if skipped_due_to_filter:
        print(
            "Note: Skipping coverage threshold checks because partial test "
            "selection arguments (--filter/--skip) were provided.",
            file=sys.stderr,
        )

    if violations:
        print("Error: Code coverage threshold check failed:", file=sys.stderr)
        for violation in violations:
            print(f"  - {violation.format_message()}", file=sys.stderr)
        if is_github_actions:
            print(format_github_threshold_error(violations))
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
