#!/usr/bin/env python3
"""Run Python script unit tests with line coverage reporting and threshold checks."""

from __future__ import annotations

import ast
import os
import re
import sys
import tokenize
import trace
import unittest
from dataclasses import dataclass
from io import StringIO
from pathlib import Path
from typing import Callable, Iterable, Mapping, Sequence, TextIO, TypeVar

MIN_TOTAL_LINE_COVERAGE: float = 85.0
MIN_FILE_LINE_COVERAGE: float = 80.0
MIN_FILE_LINE_COVERAGE_OVERRIDES: dict[str, float] = {}

DEFAULT_TEST_PATTERN: str = "test_*.py"
PRAGMA_NO_COVER_PATTERN = re.compile(r"#\s*pragma:\s*no\s+cover\b", re.IGNORECASE)

USAGE_TEXT = """\
Usage: python3 scripts/run-script-coverage.py [options]

Runs unit tests under scripts/tests/ with Python standard library line coverage
tracking, summarizes line coverage for production scripts under scripts/*.py,
and verifies minimum line coverage thresholds (Total and per-file).

Options:
  --no-threshold              Skip minimum line coverage threshold checks.
  --show-missing              Show uncovered line number ranges for each script.
  -v, --verbose               Verbose unittest output (default).
  -q, --quiet                 Quiet unittest output.
  -p, --pattern PATTERN       Test file discovery pattern (default: test_*.py).
  -k, --test-name-pattern PAT Only run tests matching the substring/wildcard pattern.
  -h, --help                  Show this help message.

Notes:
  Threshold checks are automatically skipped when partial test selection flags
  (-p/--pattern with a non-default value, or -k/--test-name-pattern) are provided.

Environment:
  GITHUB_ACTIONS       When set to "true", also emits ::notice / ::error annotations.
  GITHUB_STEP_SUMMARY  When set, appends a Markdown coverage summary table to the file.
"""

T = TypeVar("T")


class CoverageError(Exception):
    pass


@dataclass(frozen=True)
class ScriptCoverageOptions:
    enforce_thresholds: bool = True
    show_missing: bool = False
    verbosity: int = 2
    pattern: str = DEFAULT_TEST_PATTERN
    test_name_pattern: str | None = None


@dataclass(frozen=True)
class FileCoverage:
    rel_path: str
    executable_lines: frozenset[int]
    covered_lines: frozenset[int]
    missing_lines: tuple[int, ...]

    @property
    def covered(self) -> int:
        return len(self.covered_lines)

    @property
    def count(self) -> int:
        return len(self.executable_lines)

    @property
    def percentage(self) -> float:
        return pct(self.covered, self.count)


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


def pct(covered: int, count: int) -> float:
    return (covered / count * 100.0) if count else 100.0


def fmt_metric_plain(covered: int, count: int) -> str:
    return f"{pct(covered, count):5.1f}% ({covered}/{count})"


def fmt_metric_md(covered: int, count: int) -> str:
    return f"{pct(covered, count):.1f}% ({covered}/{count})"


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


def parse_args(argv: Sequence[str] | None = None) -> ScriptCoverageOptions:
    raw = list(sys.argv[1:] if argv is None else argv)
    enforce_thresholds = True
    show_missing = False
    verbosity = 2
    pattern = DEFAULT_TEST_PATTERN
    test_name_pattern: str | None = None

    i = 0
    while i < len(raw):
        arg = raw[i]
        if arg == "--no-threshold":
            enforce_thresholds = False
            i += 1
        elif arg == "--show-missing":
            show_missing = True
            i += 1
        elif arg in ("-v", "--verbose"):
            verbosity = 2
            i += 1
        elif arg in ("-q", "--quiet"):
            verbosity = 0
            i += 1
        elif arg in ("-p", "--pattern"):
            if i + 1 >= len(raw):
                print(f"Error: {arg} requires a value.", file=sys.stderr)
                raise SystemExit(2)
            pattern = raw[i + 1]
            i += 2
        elif arg.startswith("--pattern="):
            pattern = arg.split("=", 1)[1]
            i += 1
        elif arg in ("-k", "--test-name-pattern"):
            if i + 1 >= len(raw):
                print(f"Error: {arg} requires a value.", file=sys.stderr)
                raise SystemExit(2)
            test_name_pattern = raw[i + 1]
            i += 2
        elif arg.startswith("--test-name-pattern="):
            test_name_pattern = arg.split("=", 1)[1]
            i += 1
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        else:
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            raise SystemExit(2)

    return ScriptCoverageOptions(
        enforce_thresholds=enforce_thresholds,
        show_missing=show_missing,
        verbosity=verbosity,
        pattern=pattern,
        test_name_pattern=test_name_pattern,
    )


def is_partial_test_run(options: ScriptCoverageOptions) -> bool:
    return (
        options.pattern != DEFAULT_TEST_PATTERN
        or options.test_name_pattern is not None
    )


def discover_script_files(scripts_dir: Path) -> list[Path]:
    if not scripts_dir.is_dir():
        return []
    return sorted(p for p in scripts_dir.glob("*.py") if p.is_file())


def _is_main_guard(node: ast.If) -> bool:
    test = node.test
    if not isinstance(test, ast.Compare) or len(test.ops) != 1 or len(test.comparators) != 1:
        return False
    if not isinstance(test.ops[0], ast.Eq):
        return False
    left, right = test.left, test.comparators[0]
    return (
        isinstance(left, ast.Name)
        and left.id == "__name__"
        and isinstance(right, ast.Constant)
        and right.value == "__main__"
    ) or (
        isinstance(right, ast.Name)
        and right.id == "__name__"
        and isinstance(left, ast.Constant)
        and left.value == "__main__"
    )


def _is_type_checking_guard(node: ast.If) -> bool:
    test = node.test
    if isinstance(test, ast.Name) and test.id == "TYPE_CHECKING":
        return True
    if (
        isinstance(test, ast.Attribute)
        and test.attr == "TYPE_CHECKING"
        and isinstance(test.value, ast.Name)
        and test.value.id == "typing"
    ):
        return True
    return False


def _add_stmt_range(excluded: set[int], stmt: ast.stmt) -> None:
    start = stmt.lineno
    end = stmt.end_lineno or start
    excluded.update(range(start, end + 1))


def collect_excluded_lines(source: str) -> set[int]:
    """Return line numbers excluded from executable coverage denominators.

    Excludes:
    - Body statements of top-level `if __name__ == "__main__":` blocks.
    - Body statements of `if TYPE_CHECKING:` blocks.
    - Lines (or AST blocks whose header line is) annotated with `# pragma: no cover`.
    """
    excluded: set[int] = set()
    tree = ast.parse(source)

    pragma_lines: set[int] = set()
    for tok in tokenize.generate_tokens(StringIO(source).readline):
        if tok.type == tokenize.COMMENT and PRAGMA_NO_COVER_PATTERN.search(tok.string):
            pragma_lines.add(tok.start[0])
    excluded.update(pragma_lines)

    for top_node in tree.body:
        if isinstance(top_node, ast.If) and _is_main_guard(top_node):
            for stmt in top_node.body:
                _add_stmt_range(excluded, stmt)

    for node in ast.walk(tree):
        if isinstance(node, ast.If) and _is_type_checking_guard(node):
            for stmt in node.body:
                _add_stmt_range(excluded, stmt)
        if isinstance(node, ast.stmt) and node.lineno in pragma_lines:
            _add_stmt_range(excluded, node)

    return excluded


def collect_executable_lines(source: str, filename: str) -> set[int]:
    """Collect executable line numbers from compiled bytecode, excluding non-runtime lines."""
    code = compile(source, filename, "exec")
    exec_lines: set[int] = set()
    stack = [code]
    while stack:
        co = stack.pop()
        if co.co_name == "__annotate__" or co.co_name.startswith("__annotate"):
            continue
        for _, _, line in co.co_lines():
            if line is not None and line > 0:
                exec_lines.add(line)
        for const in co.co_consts:
            if isinstance(const, type(code)):
                stack.append(const)

    exec_lines -= collect_excluded_lines(source)
    return exec_lines


def format_line_ranges(lines: Iterable[int]) -> str:
    sorted_lines = sorted(set(lines))
    if not sorted_lines:
        return "-"
    ranges: list[str] = []
    start = prev = sorted_lines[0]
    for ln in sorted_lines[1:]:
        if ln == prev + 1:
            prev = ln
        else:
            ranges.append(f"{start}" if start == prev else f"{start}-{prev}")
            start = prev = ln
    ranges.append(f"{start}" if start == prev else f"{start}-{prev}")
    return ", ".join(ranges)


def _acquire_monitoring_tool_id() -> int | None:
    mon = getattr(sys, "monitoring", None)
    if mon is None:
        return None
    candidate_ids = (mon.COVERAGE_ID, 5, 4, 3, 2, 1)
    for tool_id in candidate_ids:
        if mon.get_tool(tool_id) is None:
            try:
                mon.use_tool_id(tool_id, "phaslit-script-coverage")
                return tool_id
            except ValueError:
                continue
    return None


def _run_with_sys_monitoring(
    tool_id: int,
    target_files: set[str],
    fn: Callable[[], T],
) -> tuple[T, dict[str, set[int]]]:
    mon = sys.monitoring
    hits: dict[str, set[int]] = {path: set() for path in target_files}
    filename_cache: dict[str, set[int] | None] = {}

    def on_line(code: object, lineno: int) -> object:
        co_filename = getattr(code, "co_filename")
        bucket = filename_cache.get(co_filename, False)
        if bucket is False:
            resolved = os.path.realpath(co_filename)
            bucket = hits.get(resolved)
            filename_cache[co_filename] = bucket
        if bucket is None:
            return mon.DISABLE
        bucket.add(lineno)
        return mon.DISABLE

    mon.register_callback(tool_id, mon.events.LINE, on_line)
    mon.set_events(tool_id, mon.events.LINE)
    try:
        result = fn()
    finally:
        mon.set_events(tool_id, 0)
        mon.register_callback(tool_id, mon.events.LINE, None)
        mon.free_tool_id(tool_id)
    return result, hits


def _run_with_trace(
    target_files: set[str],
    fn: Callable[[], T],
) -> tuple[T, dict[str, set[int]]]:
    tracer = trace.Trace(count=True, trace=False)
    result = tracer.runfunc(fn)
    hits: dict[str, set[int]] = {path: set() for path in target_files}
    filename_cache: dict[str, str] = {}
    for (fname, lineno), count in tracer.results().counts.items():
        if count <= 0:
            continue
        resolved = filename_cache.get(fname)
        if resolved is None:
            resolved = os.path.realpath(fname)
            filename_cache[fname] = resolved
        bucket = hits.get(resolved)
        if bucket is not None:
            bucket.add(lineno)
    return result, hits


def run_with_line_tracing(
    target_files: set[str],
    fn: Callable[[], T],
    *,
    prefer_monitoring: bool = True,
) -> tuple[T, dict[str, set[int]]]:
    """Execute `fn` while recording executed line numbers for `target_files`."""
    normalized = {os.path.realpath(path) for path in target_files}
    if prefer_monitoring:
        tool_id = _acquire_monitoring_tool_id()
        if tool_id is not None:
            return _run_with_sys_monitoring(tool_id, normalized, fn)
    return _run_with_trace(normalized, fn)


def normalize_test_name_pattern(pattern: str) -> str:
    if "*" in pattern or "?" in pattern or "[" in pattern:
        return pattern
    return f"*{pattern}*"


def discover_and_run_tests(
    tests_dir: Path,
    *,
    pattern: str = DEFAULT_TEST_PATTERN,
    test_name_pattern: str | None = None,
    verbosity: int = 2,
    stream: TextIO | None = None,
) -> unittest.TestResult:
    """Discover and execute unittest suites under `tests_dir`."""
    if not tests_dir.is_dir():
        raise CoverageError(f"Tests directory not found: {tests_dir}")

    tests_dir_str = str(tests_dir.resolve())
    inserted = False
    if tests_dir_str not in sys.path:
        sys.path.insert(0, tests_dir_str)
        inserted = True

    try:
        loader = unittest.TestLoader()
        if test_name_pattern is not None:
            loader.testNamePatterns = [normalize_test_name_pattern(test_name_pattern)]
        suite = loader.discover(
            start_dir=tests_dir_str,
            top_level_dir=tests_dir_str,
            pattern=pattern,
        )
        runner = unittest.TextTestRunner(
            stream=stream,
            verbosity=verbosity,
        )
        return runner.run(suite)
    finally:
        if inserted and tests_dir_str in sys.path:
            sys.path.remove(tests_dir_str)


def build_coverage_report(
    script_files: Sequence[Path],
    hits_by_realpath: Mapping[str, set[int]],
    root_dir: Path,
) -> tuple[list[FileCoverage], int, int]:
    """Compute per-file and total line coverage metrics."""
    if not script_files:
        raise CoverageError("No Python scripts found under scripts/.")

    root_real = os.path.realpath(root_dir)
    reports: list[FileCoverage] = []
    total_covered = 0
    total_count = 0

    for script_path in sorted(script_files, key=lambda p: p.name):
        script_real = os.path.realpath(script_path)
        source = script_path.read_text(encoding="utf-8")
        exec_lines = frozenset(collect_executable_lines(source, script_real))
        hit_lines = hits_by_realpath.get(script_real, set())
        covered_lines = frozenset(exec_lines & hit_lines)
        missing_lines = tuple(sorted(exec_lines - covered_lines))
        rel_path = os.path.relpath(script_real, root_real).replace(os.sep, "/")

        reports.append(
            FileCoverage(
                rel_path=rel_path,
                executable_lines=exec_lines,
                covered_lines=covered_lines,
                missing_lines=missing_lines,
            )
        )
        total_covered += len(covered_lines)
        total_count += len(exec_lines)

    return reports, total_covered, total_count


def resolve_file_minimum(
    rel_path: str,
    *,
    min_file: float | None,
    min_files: Mapping[str, float] | None,
) -> float | None:
    if min_files is not None:
        if rel_path in min_files:
            return min_files[rel_path]
        basename = Path(rel_path).name
        if basename in min_files:
            return min_files[basename]
    return min_file


def evaluate_thresholds(
    files: Sequence[FileCoverage],
    total_covered: int,
    total_count: int,
    *,
    min_total: float | None = MIN_TOTAL_LINE_COVERAGE,
    min_file: float | None = MIN_FILE_LINE_COVERAGE,
    min_files: Mapping[str, float] | None = None,
) -> list[ThresholdViolation]:
    """Evaluate minimum line coverage thresholds for Total and each script file."""
    overrides = (
        MIN_FILE_LINE_COVERAGE_OVERRIDES if min_files is None else min_files
    )
    violations: list[ThresholdViolation] = []

    if min_total is not None:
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

    seen_paths = {f.rel_path for f in files}
    seen_basenames = {Path(f.rel_path).name for f in files}

    for f in files:
        minimum_pct = resolve_file_minimum(
            f.rel_path,
            min_file=min_file,
            min_files=overrides,
        )
        if minimum_pct is not None and f.percentage < minimum_pct:
            violations.append(
                ThresholdViolation(
                    scope=f.rel_path,
                    actual_pct=f.percentage,
                    covered=f.covered,
                    count=f.count,
                    minimum_pct=minimum_pct,
                )
            )

    for configured_key in sorted(overrides.keys()):
        if configured_key not in seen_paths and configured_key not in seen_basenames:
            violations.append(
                ThresholdViolation(
                    scope=configured_key,
                    actual_pct=None,
                    covered=None,
                    count=None,
                    minimum_pct=overrides[configured_key],
                )
            )

    return violations


def format_plain_report(
    files: Sequence[FileCoverage],
    total_covered: int,
    total_count: int,
    *,
    min_total: float | None = None,
    min_file: float | None = None,
    min_files: Mapping[str, float] | None = None,
    show_missing: bool = False,
) -> str:
    show_thresholds = (
        min_total is not None or min_file is not None or bool(min_files)
    )
    file_col_width = max(len("File"), len("Total"), *(len(f.rel_path) for f in files))
    metric_col_width = 20  # e.g. "100.0% (1817/2105)"
    threshold_col_width = 15  # e.g. ">=100.0% [PASS]"

    header_parts = [f"{'File':<{file_col_width}}", f"{'Lines':<{metric_col_width}}"]
    if show_thresholds:
        header_parts.append(f"{'Min Lines':<{threshold_col_width}}")
    if show_missing:
        header_parts.append("Missing")
    header = "  ".join(header_parts).rstrip()
    sep_len = max(
        len(header),
        file_col_width
        + 2
        + metric_col_width
        + (2 + threshold_col_width if show_thresholds else 0),
    )

    lines: list[str] = [
        "",
        f"=== Python Script Coverage (scripts/, {len(files)} files) ===",
        "",
        header,
        "-" * sep_len,
    ]

    for f in files:
        row_parts = [
            f"{f.rel_path:<{file_col_width}}",
            f"{fmt_metric_plain(f.covered, f.count):<{metric_col_width}}",
        ]
        if show_thresholds:
            file_min = resolve_file_minimum(
                f.rel_path,
                min_file=min_file,
                min_files=min_files,
            )
            min_str = fmt_threshold_plain(f.percentage, file_min)
            row_parts.append(f"{min_str:<{threshold_col_width}}")
        if show_missing:
            row_parts.append(format_line_ranges(f.missing_lines))
        lines.append("  ".join(row_parts).rstrip())

    total_parts = [
        f"{'Total':<{file_col_width}}",
        f"{fmt_metric_plain(total_covered, total_count):<{metric_col_width}}",
    ]
    if show_thresholds:
        total_min_str = fmt_threshold_plain(
            pct(total_covered, total_count), min_total
        )
        total_parts.append(f"{total_min_str:<{threshold_col_width}}")
    if show_missing:
        total_parts.append("-")

    lines.extend(["-" * sep_len, "  ".join(total_parts).rstrip(), ""])
    return "\n".join(lines)


def format_github_notice(
    files: Sequence[FileCoverage],
    total_covered: int,
    total_count: int,
) -> str:
    file_parts = [f"{Path(f.rel_path).name}: {f.percentage:.1f}%" for f in files]
    notice_msg = (
        f"Total: {fmt_metric_md(total_covered, total_count)} lines | "
        + " | ".join(file_parts)
    )
    return f"::notice title=Python Script Coverage::{notice_msg}"


def format_github_threshold_error(violations: Sequence[ThresholdViolation]) -> str:
    details = "; ".join(v.format_message() for v in violations)
    return f"::error title=Python Script Coverage Threshold::{details}"


def format_github_step_summary(
    files: Sequence[FileCoverage],
    total_covered: int,
    total_count: int,
    *,
    min_total: float | None = None,
    min_file: float | None = None,
    min_files: Mapping[str, float] | None = None,
    violations: Sequence[ThresholdViolation] | None = None,
) -> str:
    show_thresholds = (
        min_total is not None or min_file is not None or bool(min_files)
    )
    lines_out = ["## Python Script Coverage", ""]

    if show_thresholds:
        lines_out.extend(
            [
                "| File | Lines | Min Lines |",
                "| :--- | ---: | ---: |",
            ]
        )
        for f in files:
            file_min = resolve_file_minimum(
                f.rel_path,
                min_file=min_file,
                min_files=min_files,
            )
            min_md = fmt_threshold_md(f.percentage, file_min)
            lines_out.append(
                f"| `{f.rel_path}` | {fmt_metric_md(f.covered, f.count)} | {min_md} |"
            )
        total_min_md = fmt_threshold_md(pct(total_covered, total_count), min_total)
        lines_out.append(
            f"| **Total** | **{fmt_metric_md(total_covered, total_count)}** | **{total_min_md}** |"
        )
    else:
        lines_out.extend(
            [
                "| File | Lines |",
                "| :--- | ---: |",
            ]
        )
        for f in files:
            lines_out.append(
                f"| `{f.rel_path}` | {fmt_metric_md(f.covered, f.count)} |"
            )
        lines_out.append(
            f"| **Total** | **{fmt_metric_md(total_covered, total_count)}** |"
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

    lines_out.append("")
    return "\n".join(lines_out)


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    min_total: float | None = MIN_TOTAL_LINE_COVERAGE,
    min_file: float | None = MIN_FILE_LINE_COVERAGE,
    min_files: Mapping[str, float] | None = None,
    test_stream: TextIO | None = None,
) -> int:
    options = parse_args(argv)
    env = os.environ if environ is None else environ
    resolved_root = (
        Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    )
    scripts_dir = resolved_root / "scripts"
    tests_dir = scripts_dir / "tests"

    script_files = discover_script_files(scripts_dir)
    if not script_files:
        print(f"Error: No Python scripts found under {scripts_dir}.", file=sys.stderr)
        return 1

    target_paths = {os.path.realpath(p) for p in script_files}

    try:
        test_result, hits_by_realpath = run_with_line_tracing(
            target_paths,
            lambda: discover_and_run_tests(
                tests_dir,
                pattern=options.pattern,
                test_name_pattern=options.test_name_pattern,
                verbosity=options.verbosity,
                stream=test_stream,
            ),
        )
    except CoverageError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    if not test_result.wasSuccessful():
        return 1

    if test_result.testsRun == 0:
        print("Error: No tests were discovered or executed.", file=sys.stderr)
        return 1

    try:
        file_reports, total_covered, total_count = build_coverage_report(
            script_files, hits_by_realpath, resolved_root
        )
    except CoverageError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    check_thresholds = options.enforce_thresholds
    skipped_due_to_partial = False
    if check_thresholds and is_partial_test_run(options):
        check_thresholds = False
        skipped_due_to_partial = True

    resolved_overrides = (
        MIN_FILE_LINE_COVERAGE_OVERRIDES if min_files is None else min_files
    )

    violations: list[ThresholdViolation] = []
    report_min_total: float | None = None
    report_min_file: float | None = None
    report_min_files: Mapping[str, float] | None = None
    if check_thresholds:
        report_min_total = min_total
        report_min_file = min_file
        report_min_files = resolved_overrides
        violations = evaluate_thresholds(
            file_reports,
            total_covered,
            total_count,
            min_total=min_total,
            min_file=min_file,
            min_files=resolved_overrides,
        )

    print(
        format_plain_report(
            file_reports,
            total_covered,
            total_count,
            min_total=report_min_total,
            min_file=report_min_file,
            min_files=report_min_files,
            show_missing=options.show_missing,
        )
    )

    is_github_actions = env.get("GITHUB_ACTIONS", "").lower() == "true"
    if is_github_actions:
        print(format_github_notice(file_reports, total_covered, total_count))

    summary_path = env.get("GITHUB_STEP_SUMMARY", "")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as sf:
            sf.write(
                format_github_step_summary(
                    file_reports,
                    total_covered,
                    total_count,
                    min_total=report_min_total,
                    min_file=report_min_file,
                    min_files=report_min_files,
                    violations=violations,
                )
            )

    if skipped_due_to_partial:
        print(
            "Note: Skipping coverage threshold checks because partial test "
            "selection arguments (-p/--pattern or -k/--test-name-pattern) were provided.",
            file=sys.stderr,
        )

    if violations:
        print("Error: Python script coverage threshold check failed:", file=sys.stderr)
        for violation in violations:
            print(f"  - {violation.format_message()}", file=sys.stderr)
        if is_github_actions:
            print(format_github_threshold_error(violations))
        return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
