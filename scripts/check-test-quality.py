#!/usr/bin/env python3
"""Static Swift test quality checks for Phaslit (zero external dependencies)."""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Sequence

ASSERTION_PATTERN = re.compile(r"#expect\s*\(|#require\s*\(|Issue\.record\s*\(")
TAUTOLOGICAL_EXPECT_PATTERN = re.compile(r"#expect\s*\(\s*(true|false)\s*[,)]")
TEST_ATTR_PATTERN = re.compile(r"@Test\b")
SUITE_ATTR_PATTERN = re.compile(r"@Suite\b")
FUNC_DECL_PATTERN = re.compile(r"\bfunc\s+([A-Za-z_]\w*)\s*\(")
TYPE_DECL_PATTERN = re.compile(r"\b(?:struct|class|actor|enum|extension)\b")
ENV_ACCESS_PATTERN = re.compile(r"ProcessInfo\.processInfo\.environment\s*\[")
CONDITION_TRAIT_PATTERN = re.compile(r"\.(?:enabled|disabled)\s*\(\s*if\s*:")
WEAK_ERROR_DESC_PATTERN = re.compile(
    r"errorDescription\?\.\s*isEmpty\s*==\s*false|!\s*\(\s*[^()\n]*\berrorDescription\s*\?\?\s+\)\s*\.isEmpty"
)
ERROR_DESC_BINDING_PATTERN = re.compile(r"\blet\s+([A-Za-z_]\w*)\s*=\s*[^\n]*\berrorDescription\b")
STRONG_ERROR_CHECK_PATTERN = re.compile(
    r"\.contains\s*\(|Set\s*\(|errorDescription\s*(?:==|!=)\s*(?!nil\b)|errorDescription\?\.(?!isEmpty\b)"
)
CONCURRENCY_SUPPORT_PREFIX = "Tests/PhaslitConcurrencyTestSupport/"
RAW_THREAD_LAUNCH_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"\bThread\.detachNewThread\s*(?:\(|\{)"),
    re.compile(r"(?<!\.)\bThread\s*(?:\(|\{)"),
    re.compile(r"\bDispatchQueue\.global\s*\([^)]*\)\s*\.async(?:After)?\b"),
)

USAGE_TEXT = """\
Usage: python3 scripts/check-test-quality.py [paths...]

Static Swift test quality checks for Phaslit under Tests/:
  1. assertion-free-test         Forbids @Test functions without #expect / #require / Issue.record.
  2. tautological-expect         Forbids #expect(true) and #expect(false) (use Issue.record instead).
  3. missing-target-import       Requires importing the corresponding production target in @Test files.
  4. unconditioned-env-test      Requires .enabled(if:) / .disabled(if:) on env-var-driven @Test functions.
  5. weak-error-description-only Forbids errorDescription?.isEmpty == false without substantive content checks.
  6. raw-test-thread             Forbids direct Thread / DispatchQueue.global().async launches in tests.

Options:
  -h, --help  Show this help message.
"""


@dataclass(frozen=True)
class TestQualityViolation:
    path: str
    line: int
    rule: str
    message: str

    def format(self) -> str:
        return f"{self.path}:{self.line}: [{self.rule}] {self.message}"


@dataclass(frozen=True)
class TestFunction:
    name: str
    line: int
    attr_text: str
    body: str
    body_start_offset: int


def parse_args(argv: Sequence[str]) -> list[str]:
    paths: list[str] = []
    for arg in argv:
        if arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        if arg.startswith("-"):
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            print("Usage: python3 scripts/check-test-quality.py [paths...]", file=sys.stderr)
            raise SystemExit(2)
        paths.append(arg)
    return paths


def _line_number(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def _skip_line_comment(source: str, idx: int, out: list[str]) -> int:
    n = len(source)
    while idx < n and source[idx] != "\n":
        out.append(" ")
        idx += 1
    return idx


def _skip_block_comment(source: str, idx: int, out: list[str]) -> int:
    n = len(source)
    out.extend((" ", " "))
    idx += 2
    depth = 1
    while idx < n and depth > 0:
        if source[idx : idx + 2] == "/*":
            out.extend((" ", " "))
            idx += 2
            depth += 1
        elif source[idx : idx + 2] == "*/":
            out.extend((" ", " "))
            idx += 2
            depth -= 1
        elif source[idx] == "\n":
            out.append("\n")
            idx += 1
        else:
            out.append(" ")
            idx += 1
    return idx


def _skip_string_interpolation(source: str, idx: int, out: list[str]) -> int:
    """Mask a Swift string interpolation body starting right after `\\(` until its matching `)`."""
    n = len(source)
    depth = 1
    while idx < n and depth > 0:
        ch = source[idx]
        if ch == "/" and idx + 1 < n:
            nxt = source[idx + 1]
            if nxt == "/":
                idx = _skip_line_comment(source, idx, out)
                continue
            if nxt == "*":
                idx = _skip_block_comment(source, idx, out)
                continue

        if ch == "#":
            hash_end = idx
            while hash_end < n and source[hash_end] == "#":
                hash_end += 1
            if hash_end < n and source[hash_end] == '"':
                idx = _skip_string_literal(source, hash_end, out, hash_count=hash_end - idx)
                continue

        if ch == '"':
            idx = _skip_string_literal(source, idx, out, hash_count=0)
            continue

        if ch == "(":
            depth += 1
            out.append(" ")
            idx += 1
            continue
        if ch == ")":
            depth -= 1
            out.append(" ")
            idx += 1
            continue

        out.append("\n" if ch == "\n" else " ")
        idx += 1
    return idx


def _skip_string_literal(source: str, idx: int, out: list[str], *, hash_count: int) -> int:
    n = len(source)
    is_multiline = source[idx : idx + 3] == '"""'
    delimiter = ('"""' if is_multiline else '"') + ("#" * hash_count)
    open_len = hash_count + (3 if is_multiline else 1)
    escape_prefix = "\\" + ("#" * hash_count)
    interp_prefix = escape_prefix + "("

    out.extend(" " * open_len)
    idx += open_len - hash_count
    delim_len = len(delimiter)
    esc_len = len(escape_prefix)
    interp_len = len(interp_prefix)

    while idx < n:
        if source[idx : idx + interp_len] == interp_prefix:
            out.extend(" " * interp_len)
            idx = _skip_string_interpolation(source, idx + interp_len, out)
            continue
        if source[idx : idx + esc_len] == escape_prefix:
            step = min(esc_len + 1, n - idx)
            out.extend("\n" if source[idx + j] == "\n" else " " for j in range(step))
            idx += step
            continue
        if source[idx : idx + delim_len] == delimiter:
            out.extend(" " * delim_len)
            idx += delim_len
            break
        out.append("\n" if source[idx] == "\n" else " ")
        idx += 1
    return idx


def mask_swift_non_code(source: str) -> str:
    """Replace Swift comments and string literals with spaces while preserving newlines."""
    out: list[str] = []
    n = len(source)
    idx = 0

    while idx < n:
        ch = source[idx]
        if ch == "/" and idx + 1 < n:
            nxt = source[idx + 1]
            if nxt == "/":
                idx = _skip_line_comment(source, idx, out)
                continue
            if nxt == "*":
                idx = _skip_block_comment(source, idx, out)
                continue

        if ch == "#":
            hash_end = idx
            while hash_end < n and source[hash_end] == "#":
                hash_end += 1
            if hash_end < n and source[hash_end] == '"':
                idx = _skip_string_literal(source, hash_end, out, hash_count=hash_end - idx)
                continue

        if ch == '"':
            idx = _skip_string_literal(source, idx, out, hash_count=0)
            continue

        out.append(ch)
        idx += 1

    return "".join(out)


def _find_matching_delimiter(text: str, start: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    for idx in range(start, len(text)):
        ch = text[idx]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return idx
    return -1


def extract_test_functions(masked: str) -> list[TestFunction]:
    """Extract @Test declarations and their brace-balanced function bodies from masked Swift code."""
    results: list[TestFunction] = []
    n = len(masked)

    for match in TEST_ATTR_PATTERN.finditer(masked):
        pos = match.end()
        attr_text = ""

        # Skip optional attribute argument list: @Test(...)
        while pos < n and masked[pos].isspace():
            pos += 1
        if pos < n and masked[pos] == "(":
            close_paren = _find_matching_delimiter(masked, pos, "(", ")")
            if close_paren == -1:
                continue
            attr_text = masked[pos : close_paren + 1]
            pos = close_paren + 1

        # Find `func <name>(` before hitting an unrelated block boundary.
        func_match = FUNC_DECL_PATTERN.search(masked, pos)
        if func_match is None:
            continue
        intervening = masked[pos : func_match.start()]
        if "{" in intervening or "}" in intervening:
            continue

        # Skip parameter list `(...)` to avoid mistaking default-argument braces for body start.
        param_open = func_match.end() - 1
        param_close = _find_matching_delimiter(masked, param_open, "(", ")")
        if param_close == -1:
            continue

        brace_start = masked.find("{", param_close + 1)
        if brace_start == -1:
            continue
        if ";" in masked[param_close + 1 : brace_start]:
            continue

        brace_end = _find_matching_delimiter(masked, brace_start, "{", "}")
        if brace_end == -1:
            continue

        results.append(
            TestFunction(
                name=func_match.group(1),
                line=_line_number(masked, match.start()),
                attr_text=attr_text,
                body=masked[brace_start : brace_end + 1],
                body_start_offset=brace_start,
            )
        )

    return results


def extract_conditioned_suite_ranges(masked: str) -> list[tuple[int, int]]:
    """Return `(body_start, body_end)` spans for `@Suite` types with `.enabled(if:)` / `.disabled(if:)`."""
    ranges: list[tuple[int, int]] = []
    n = len(masked)

    for match in SUITE_ATTR_PATTERN.finditer(masked):
        pos = match.end()
        while pos < n and masked[pos].isspace():
            pos += 1
        if pos >= n or masked[pos] != "(":
            continue
        close_paren = _find_matching_delimiter(masked, pos, "(", ")")
        if close_paren == -1:
            continue
        attr_text = masked[pos : close_paren + 1]
        if not CONDITION_TRAIT_PATTERN.search(attr_text):
            continue

        type_match = TYPE_DECL_PATTERN.search(masked, close_paren + 1)
        if type_match is None:
            continue
        intervening = masked[close_paren + 1 : type_match.start()]
        if "{" in intervening or "}" in intervening:
            continue

        brace_start = masked.find("{", type_match.end())
        if brace_start == -1:
            continue
        brace_end = _find_matching_delimiter(masked, brace_start, "{", "}")
        if brace_end == -1:
            continue
        ranges.append((brace_start, brace_end))

    return ranges


def find_weak_error_description_line(masked: str, test_fn: TestFunction) -> int | None:
    """Return the line number of a standalone weak errorDescription non-empty check, if any."""
    body = test_fn.body
    has_global_strong_check = STRONG_ERROR_CHECK_PATTERN.search(body) is not None

    direct_match = WEAK_ERROR_DESC_PATTERN.search(body)
    if direct_match and not has_global_strong_check:
        return _line_number(masked, test_fn.body_start_offset + direct_match.start())

    if has_global_strong_check:
        return None

    for bind_match in ERROR_DESC_BINDING_PATTERN.finditer(body):
        var_name = bind_match.group(1)
        escaped = re.escape(var_name)
        weak_var_pattern = re.compile(rf"!\s*\b{escaped}\.isEmpty\b|\b{escaped}\.isEmpty\s*==\s*false")
        weak_var_match = weak_var_pattern.search(body)
        if weak_var_match is None:
            continue
        strong_var_pattern = re.compile(rf"\b{escaped}\s*(?:==|!=)\s*(?!nil\b)|\b{escaped}\.(?!isEmpty\b)")
        if strong_var_pattern.search(body) is None:
            return _line_number(masked, test_fn.body_start_offset + weak_var_match.start())

    return None


def expected_production_module(rel_path: str) -> str | None:
    parts = Path(rel_path).parts
    if len(parts) < 3 or parts[0] != "Tests":
        return None
    target_dir = parts[1]
    if target_dir.endswith("Tests") and len(target_dir) > len("Tests"):
        return target_dir[:-5]
    return None


def check_swift_source(rel_path: str, source: str) -> tuple[list[TestQualityViolation], int]:
    """Run all test quality rules against one Swift test file."""
    masked = mask_swift_non_code(source)
    violations: list[TestQualityViolation] = []

    # Rule 2: forbid #expect(true) and #expect(false)
    for match in TAUTOLOGICAL_EXPECT_PATTERN.finditer(masked):
        value = match.group(1)
        violations.append(
            TestQualityViolation(
                path=rel_path,
                line=_line_number(masked, match.start()),
                rule="tautological-expect",
                message=f"#expect({value}) is forbidden; use Issue.record(...) for failure paths.",
            )
        )

    # Rule 3: require importing the corresponding production module in files containing @Test
    prod_module = expected_production_module(rel_path)
    if prod_module is not None and TEST_ATTR_PATTERN.search(masked):
        import_pattern = re.compile(rf"(?:@testable\s+)?import\s+{re.escape(prod_module)}\b")
        if not import_pattern.search(masked):
            violations.append(
                TestQualityViolation(
                    path=rel_path,
                    line=1,
                    rule="missing-target-import",
                    message=(
                        f"File contains @Test but does not import the corresponding production module '{prod_module}'."
                    ),
                )
            )

    conditioned_suite_ranges = extract_conditioned_suite_ranges(masked)
    tests = extract_test_functions(masked)
    for test_fn in tests:
        # Rule 1: forbid assertion-free @Test functions
        if not ASSERTION_PATTERN.search(test_fn.body):
            violations.append(
                TestQualityViolation(
                    path=rel_path,
                    line=test_fn.line,
                    rule="assertion-free-test",
                    message=(f"@Test '{test_fn.name}' has no assertions (#expect / #require / Issue.record)."),
                )
            )

        # Rule 4: require .enabled(if:) / .disabled(if:) on @Test or enclosing @Suite when reading env vars
        is_conditioned = CONDITION_TRAIT_PATTERN.search(test_fn.attr_text) is not None or any(
            start < test_fn.body_start_offset < end for start, end in conditioned_suite_ranges
        )
        if ENV_ACCESS_PATTERN.search(test_fn.body) and not is_conditioned:
            violations.append(
                TestQualityViolation(
                    path=rel_path,
                    line=test_fn.line,
                    rule="unconditioned-env-test",
                    message=(
                        f"@Test '{test_fn.name}' reads ProcessInfo.processInfo.environment. "
                        "Guard it with .enabled(if:) or .disabled(if:) to separate it from standard tests."
                    ),
                )
            )

        # Rule 5: forbid standalone errorDescription non-empty checks without content checks
        weak_line = find_weak_error_description_line(masked, test_fn)
        if weak_line is not None:
            violations.append(
                TestQualityViolation(
                    path=rel_path,
                    line=weak_line,
                    rule="weak-error-description-only",
                    message=(
                        f"@Test '{test_fn.name}' only checks that errorDescription is non-empty. "
                        "Also verify embedded values or case differences (.contains / Set / == / !=)."
                    ),
                )
            )

    # Rule 6: forbid direct Thread / DispatchQueue.global().async launches outside the concurrency support target
    if not rel_path.startswith(CONCURRENCY_SUPPORT_PREFIX):
        matches: list[tuple[int, str]] = []
        seen_spans: set[tuple[int, int]] = set()
        for pattern in RAW_THREAD_LAUNCH_PATTERNS:
            for match in pattern.finditer(masked):
                span = match.span()
                if span in seen_spans:
                    continue
                seen_spans.add(span)
                matches.append((match.start(), match.group(0).strip()))
        for start, matched_text in sorted(matches, key=lambda item: item[0]):
            violations.append(
                TestQualityViolation(
                    path=rel_path,
                    line=_line_number(masked, start),
                    rule="raw-test-thread",
                    message=(
                        f"Direct background thread/queue launch ('{matched_text}') is forbidden in tests; "
                        "use ManagedTestThreadGroup from PhaslitConcurrencyTestSupport "
                        "to guarantee closure release and thread join."
                    ),
                )
            )

    return violations, len(tests)


def collect_target_files(root_dir: Path, requested_paths: Sequence[str]) -> list[Path]:
    tests_root = (root_dir / "Tests").resolve()
    if not requested_paths:
        if not tests_root.is_dir():
            return []
        return sorted(tests_root.rglob("*.swift"))

    collected: dict[Path, None] = {}
    for raw in requested_paths:
        candidate = Path(raw)
        resolved = (candidate if candidate.is_absolute() else (root_dir / candidate)).resolve()
        if not resolved.exists():
            raise FileNotFoundError(f"Path not found: {raw}")

        if resolved.is_dir():
            for swift_file in sorted(resolved.rglob("*.swift")):
                if swift_file.is_relative_to(tests_root):
                    collected[swift_file] = None
        elif resolved.suffix == ".swift" and resolved.is_relative_to(tests_root):
            collected[resolved] = None

    return sorted(collected.keys())


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
) -> int:
    try:
        requested_paths = parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir.resolve()

    try:
        files = collect_target_files(resolved_root, requested_paths)
    except FileNotFoundError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2

    all_violations: list[TestQualityViolation] = []
    total_tests = 0

    for file_path in files:
        rel_path = file_path.relative_to(resolved_root).as_posix()
        source = file_path.read_text(encoding="utf-8")
        violations, test_count = check_swift_source(rel_path, source)
        all_violations.extend(violations)
        total_tests += test_count

    if all_violations:
        print("Error: Swift test quality check failed:", file=sys.stderr)
        for violation in all_violations:
            print(f"  {violation.format()}", file=sys.stderr)
        return 1

    print(f"OK: test quality checks passed ({len(files)} files, {total_tests} tests)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
