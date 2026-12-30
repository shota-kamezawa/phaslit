#!/usr/bin/env python3
# MISE description="Verify language policy (English-only zones and README.md / README.en.md parity)"
# USAGE arg "[paths]..." help="Optional file or directory paths to inspect"
"""Static code and script language policy checks for Phaslit (zero external dependencies)."""

from __future__ import annotations

import ast
import io
import re
import sys
import tokenize
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_list

if TYPE_CHECKING:
    from collections.abc import Mapping, Sequence

# Unicode ranges covering Japanese characters (Hiragana, Katakana, Katakana Phonetic
# Extensions, CJK Unified Ideographs Ext A and basic, CJK Symbols/Punctuation,
# Fullwidth ASCII variants, and Halfwidth Katakana).
# Built from code points so this script contains zero literal Japanese characters.
_JAPANESE_CODEPOINT_RANGES: tuple[tuple[int, int], ...] = (
    (0x3000, 0x303F),
    (0x3040, 0x309F),
    (0x30A0, 0x30FF),
    (0x31F0, 0x31FF),
    (0x3400, 0x4DBF),
    (0x4E00, 0x9FFF),
    (0xFF01, 0xFF60),
    (0xFF65, 0xFF9F),
)
JAPANESE_CHAR_PATTERN = re.compile("[" + "".join(f"{chr(lo)}-{chr(hi)}" for lo, hi in _JAPANESE_CODEPOINT_RANGES) + "]")

BACKTICK_SPAN_PATTERN = re.compile(r"(`+)(?!`)([^\n]+?)(?<!`)\1")

C_FAMILY_EXTENSIONS: frozenset[str] = frozenset({".c", ".h", ".m", ".mm"})

BENCHMARK_PREFIX = "Sources/Presentation/PhaslitBenchmark/"

README_JA_REL_PATH = "README.md"
README_EN_REL_PATH = "README.en.md"
README_PAIR_PATHS: frozenset[str] = frozenset({README_JA_REL_PATH, README_EN_REL_PATH})

_FENCE_PATTERN = re.compile(r"^([ \t]*)(`{3,}|~{3,})(.*)$")
_ALERT_PATTERN = re.compile(r"^([ \t]*>[ \t]*)\[!([A-Za-z]+)\][ \t]*$")
_BLOCKQUOTE_PATTERN = re.compile(r"^([ \t]*(?:>[ \t]*)+)")
_ATX_HEADING_PATTERN = re.compile(r"^([ \t]*)(#{1,6})(?:[ \t]+|$)")
_ORDERED_LIST_PATTERN = re.compile(r"^([ \t]*)(\d+)([.)])[ \t]+")
_UNORDERED_LIST_PATTERN = re.compile(r"^([ \t]*)([-*+])[ \t]+")
_THEMATIC_BREAK_PATTERN = re.compile(r"^([ \t]*)(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$")
_TABLE_SEP_CELL_PATTERN = re.compile(r"^:?-{1,}:?$")
_HTML_TAG_PATTERN = re.compile(r"<(/?)([A-Za-z][A-Za-z0-9-]*)((?:[^<>\"']|\"[^\"]*\"|'[^']*')*?)(/?)>")
_HTML_ATTR_PATTERN = re.compile(r"([A-Za-z_:][A-Za-z0-9_.:-]*)\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s\"'=<>`]+))")
_HTML_TRANSLATABLE_ATTRS: frozenset[str] = frozenset({"alt", "title"})
_HTML_LINK_ATTRS: frozenset[str] = frozenset({"href", "src", "srcset"})
_MD_LINK_PATTERN = re.compile(r"!?\[[^\]]*\]\(\s*([^)\s]+)(?:\s+[\"'][^\"']*[\"'])?\s*\)")

ALLOWED_JAPANESE_STRING_FUNCTIONS: dict[str, frozenset[str]] = {
    "mise-tasks/_lib/release_ops.py": frozenset({"render_release_notes"}),
    "mise-tasks/_lib/ci_helpers.py": frozenset(
        {
            "_render_update_pr_body",
            "render_mise_update_pr_body",
            "render_dprint_update_pr_body",
        }
    ),
}


@dataclass(frozen=True)
class LanguageViolation:
    path: str
    line: int
    rule: str
    message: str

    def format(self) -> str:
        return f"{self.path}:{self.line}: [{self.rule}] {self.message}"


@dataclass
class SwiftLexResult:
    comments: list[tuple[int, str]]
    string_chunks: list[tuple[int, str]]
    test_display_names: list[tuple[int, str]]


def strip_backtick_spans(text: str) -> str:
    """Remove matched inline backtick spans on a single line so quoted UI labels are exempted."""
    return BACKTICK_SPAN_PATTERN.sub("", text)


def _find_japanese_excerpt(text: str, *, allow_backtick_quotes: bool) -> str | None:
    candidate = strip_backtick_spans(text) if allow_backtick_quotes else text
    if not JAPANESE_CHAR_PATTERN.search(candidate):
        return None
    excerpt = candidate.strip()
    if len(excerpt) > 80:
        excerpt = excerpt[:77] + "..."
    return excerpt


def _check_multiline_text(
    rel_path: str,
    start_line: int,
    text: str,
    rule: str,
    label: str,
    *,
    allow_backtick_quotes: bool,
) -> list[LanguageViolation]:
    violations: list[LanguageViolation] = []
    for offset, line in enumerate(text.splitlines()):
        excerpt = _find_japanese_excerpt(line, allow_backtick_quotes=allow_backtick_quotes)
        if excerpt is not None:
            violations.append(
                LanguageViolation(
                    path=rel_path,
                    line=start_line + offset,
                    rule=rule,
                    message=f"Unexpected Japanese text in {label}: {excerpt}",
                )
            )
    return violations


def _count_leading_hashes(source: str, idx: int) -> int:
    end = idx
    n = len(source)
    while end < n and source[end] == "#":
        end += 1
    return end - idx


def _lex_swift_line_comment(source: str, idx: int, line: int, result: SwiftLexResult) -> tuple[int, int]:
    start = idx
    n = len(source)
    while idx < n and source[idx] != "\n":
        idx += 1
    result.comments.append((line, source[start:idx]))
    return idx, line


def _lex_swift_block_comment(source: str, idx: int, line: int, result: SwiftLexResult) -> tuple[int, int]:
    start = idx
    start_line = line
    n = len(source)
    idx += 2
    depth = 1
    while idx < n and depth > 0:
        pair = source[idx : idx + 2]
        if pair == "/*":
            depth += 1
            idx += 2
        elif pair == "*/":
            depth -= 1
            idx += 2
        elif source[idx] == "\n":
            line += 1
            idx += 1
        else:
            idx += 1
    result.comments.append((start_line, source[start:idx]))
    return idx, line


def _lex_swift_string_literal(
    source: str,
    idx: int,
    line: int,
    hash_count: int,
    result: SwiftLexResult,
    *,
    is_test_attr: bool,
) -> tuple[int, int, str]:
    n = len(source)
    quote_idx = idx + hash_count
    is_multiline = source[quote_idx : quote_idx + 3] == '"""'
    delimiter = ('"""' if is_multiline else '"') + ("#" * hash_count)
    open_len = hash_count + (3 if is_multiline else 1)
    escape_prefix = "\\" + ("#" * hash_count)
    interp_prefix = escape_prefix + "("

    delim_len = len(delimiter)
    esc_len = len(escape_prefix)
    interp_len = len(interp_prefix)

    idx += open_len
    chunk_start = idx
    chunk_line = line
    collected_chunks: list[str] = []

    def flush_chunk(end_idx: int) -> None:
        if end_idx > chunk_start:
            chunk = source[chunk_start:end_idx]
            result.string_chunks.append((chunk_line, chunk))
            collected_chunks.append(chunk)

    while idx < n:
        if source[idx : idx + interp_len] == interp_prefix:
            flush_chunk(idx)
            idx += interp_len
            idx, line = _lex_swift_region(
                source, idx, line, result, stop_at_close_paren=True, is_test_attr=is_test_attr
            )
            chunk_start = idx
            chunk_line = line
            continue
        if source[idx : idx + esc_len] == escape_prefix:
            step = min(esc_len + 1, n - idx)
            line += source[idx : idx + step].count("\n")
            idx += step
            continue
        if source[idx : idx + delim_len] == delimiter:
            flush_chunk(idx)
            idx += delim_len
            break
        if source[idx] == "\n":
            line += 1
        idx += 1
    else:
        flush_chunk(idx)

    return idx, line, "".join(collected_chunks)


def _skip_swift_ws_and_comments(source: str, idx: int, line: int, result: SwiftLexResult) -> tuple[int, int]:
    n = len(source)
    while idx < n:
        ch = source[idx]
        if ch == "\n":
            line += 1
            idx += 1
        elif ch in " \t\r":
            idx += 1
        elif ch == "/" and idx + 1 < n and source[idx + 1] == "/":
            idx, line = _lex_swift_line_comment(source, idx, line, result)
        elif ch == "/" and idx + 1 < n and source[idx + 1] == "*":
            idx, line = _lex_swift_block_comment(source, idx, line, result)
        else:
            break
    return idx, line


def _is_ident_char(ch: str) -> bool:
    return ch.isalnum() or ch == "_"


def _lex_swift_region(
    source: str,
    idx: int,
    line: int,
    result: SwiftLexResult,
    *,
    stop_at_close_paren: bool,
    is_test_attr: bool,
) -> tuple[int, int]:
    n = len(source)
    paren_depth = 1 if stop_at_close_paren else 0

    while idx < n:
        ch = source[idx]

        if ch == "\n":
            line += 1
            idx += 1
            continue

        if ch == "/" and idx + 1 < n:
            nxt = source[idx + 1]
            if nxt == "/":
                idx, line = _lex_swift_line_comment(source, idx, line, result)
                continue
            if nxt == "*":
                idx, line = _lex_swift_block_comment(source, idx, line, result)
                continue

        if ch == "@" and is_test_attr:
            attr_name: str | None = None
            for candidate in ("Test", "Suite"):
                end = idx + 1 + len(candidate)
                if source[idx + 1 : end] == candidate and (end >= n or not _is_ident_char(source[end])):
                    attr_name = candidate
                    idx = end
                    break
            if attr_name is not None:
                idx, line = _skip_swift_ws_and_comments(source, idx, line, result)
                if idx < n and source[idx] == "(":
                    idx += 1
                    idx, line = _skip_swift_ws_and_comments(source, idx, line, result)
                    str_line = line
                    hash_count = _count_leading_hashes(source, idx)
                    if idx + hash_count < n and source[idx + hash_count] == '"':
                        idx, line, literal_text = _lex_swift_string_literal(
                            source, idx, line, hash_count, result, is_test_attr=is_test_attr
                        )
                        result.test_display_names.append((str_line, literal_text))
                        continue
                    if stop_at_close_paren:
                        paren_depth += 1
                continue

        if ch == "#":
            hash_count = _count_leading_hashes(source, idx)
            if idx + hash_count < n and source[idx + hash_count] == '"':
                idx, line, _ = _lex_swift_string_literal(
                    source, idx, line, hash_count, result, is_test_attr=is_test_attr
                )
                continue
            idx += max(1, hash_count)
            continue

        if ch == '"':
            idx, line, _ = _lex_swift_string_literal(source, idx, line, 0, result, is_test_attr=is_test_attr)
            continue

        if stop_at_close_paren:
            if ch == "(":
                paren_depth += 1
            elif ch == ")":
                paren_depth -= 1
                idx += 1
                if paren_depth == 0:
                    return idx, line
                continue

        idx += 1

    return idx, line


def lex_swift(source: str, *, is_test_file: bool) -> SwiftLexResult:
    result = SwiftLexResult(comments=[], string_chunks=[], test_display_names=[])
    _lex_swift_region(source, 0, 1, result, stop_at_close_paren=False, is_test_attr=is_test_file)
    return result


def check_swift_source(rel_path: str, source: str) -> list[LanguageViolation]:
    is_test_file = rel_path.startswith("Tests/")
    is_benchmark = rel_path.startswith(BENCHMARK_PREFIX)
    lexed = lex_swift(source, is_test_file=is_test_file)
    violations: list[LanguageViolation] = []

    for line_no, text in lexed.comments:
        violations.extend(
            _check_multiline_text(
                rel_path,
                line_no,
                text,
                "swift-comment",
                "Swift comment",
                allow_backtick_quotes=True,
            )
        )

    if is_test_file:
        for line_no, text in lexed.test_display_names:
            violations.extend(
                _check_multiline_text(
                    rel_path,
                    line_no,
                    text,
                    "swift-test-name",
                    "@Test/@Suite display name",
                    allow_backtick_quotes=True,
                )
            )

    if is_benchmark:
        for line_no, text in lexed.string_chunks:
            violations.extend(
                _check_multiline_text(
                    rel_path,
                    line_no,
                    text,
                    "benchmark-string",
                    "PhaslitBenchmark string literal",
                    allow_backtick_quotes=False,
                )
            )

    return violations


def extract_c_comments(source: str) -> list[tuple[int, str]]:
    comments: list[tuple[int, str]] = []
    n = len(source)
    idx = 0
    line = 1

    while idx < n:
        ch = source[idx]
        if ch == "\n":
            line += 1
            idx += 1
            continue

        if ch in ('"', "'"):
            quote = ch
            idx += 1
            while idx < n:
                curr = source[idx]
                if curr == "\\":
                    step = min(2, n - idx)
                    line += source[idx : idx + step].count("\n")
                    idx += step
                    continue
                if curr == "\n":
                    line += 1
                idx += 1
                if curr == quote:
                    break
            continue

        if ch == "/" and idx + 1 < n and source[idx + 1] == "/":
            start = idx
            while idx < n and source[idx] != "\n":
                idx += 1
            comments.append((line, source[start:idx]))
            continue

        if ch == "/" and idx + 1 < n and source[idx + 1] == "*":
            start = idx
            start_line = line
            idx += 2
            while idx < n:
                if source[idx : idx + 2] == "*/":
                    idx += 2
                    break
                if source[idx] == "\n":
                    line += 1
                idx += 1
            comments.append((start_line, source[start:idx]))
            continue

        idx += 1

    return comments


def check_c_source(rel_path: str, source: str) -> list[LanguageViolation]:
    violations: list[LanguageViolation] = []
    for line_no, text in extract_c_comments(source):
        violations.extend(
            _check_multiline_text(
                rel_path,
                line_no,
                text,
                "c-comment",
                "C/Obj-C comment",
                allow_backtick_quotes=True,
            )
        )
    return violations


def _collect_docstring_nodes(tree: ast.Module) -> dict[int, tuple[int, str]]:
    docstring_nodes: dict[int, tuple[int, str]] = {}
    for node in ast.walk(tree):
        if (
            isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef))
            and node.body
            and isinstance(node.body[0], ast.Expr)
            and isinstance(node.body[0].value, ast.Constant)
            and isinstance(node.body[0].value.value, str)
        ):
            const = node.body[0].value
            docstring_nodes[id(const)] = (const.lineno, const.value)
    return docstring_nodes


def _collect_python_string_violations(
    rel_path: str,
    tree: ast.Module,
    docstring_nodes: dict[int, tuple[int, str]],
    allowed_funcs: frozenset[str],
) -> list[LanguageViolation]:
    violations: list[LanguageViolation] = []

    def visit(node: ast.AST, func_stack: tuple[str, ...]) -> None:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            next_stack = (*func_stack, node.name)
            for child in ast.iter_child_nodes(node):
                visit(child, next_stack)
            return

        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            if id(node) in docstring_nodes:
                return
            if any(fn in allowed_funcs for fn in func_stack):
                return
            violations.extend(
                _check_multiline_text(
                    rel_path,
                    node.lineno,
                    node.value,
                    "python-string",
                    "Python string literal",
                    allow_backtick_quotes=False,
                )
            )
            return

        for child in ast.iter_child_nodes(node):
            visit(child, func_stack)

    visit(tree, ())
    return violations


def check_python_source(rel_path: str, source: str) -> list[LanguageViolation]:
    violations: list[LanguageViolation] = []

    try:
        for token in tokenize.generate_tokens(io.StringIO(source).readline):
            if token.type == tokenize.COMMENT:
                violations.extend(
                    _check_multiline_text(
                        rel_path,
                        token.start[0],
                        token.string,
                        "python-comment",
                        "Python comment",
                        allow_backtick_quotes=True,
                    )
                )
    except (tokenize.TokenError, IndentationError) as exc:
        line_no = 1
        if isinstance(exc, tokenize.TokenError) and len(exc.args) >= 2 and isinstance(exc.args[1], tuple):
            line_no = int(exc.args[1][0])
        elif isinstance(exc, IndentationError) and exc.lineno is not None:
            line_no = int(exc.lineno)
        violations.append(
            LanguageViolation(
                path=rel_path,
                line=line_no,
                rule="python-parse-error",
                message=f"Failed to tokenize Python file: {exc}",
            )
        )
        return violations

    try:
        tree = ast.parse(source, filename=rel_path)
    except SyntaxError as exc:
        violations.append(
            LanguageViolation(
                path=rel_path,
                line=int(exc.lineno or 1),
                rule="python-parse-error",
                message=f"Failed to parse Python file: {exc.msg}",
            )
        )
        return violations

    docstring_nodes = _collect_docstring_nodes(tree)
    for lineno, value in docstring_nodes.values():
        violations.extend(
            _check_multiline_text(
                rel_path,
                lineno,
                value,
                "python-docstring",
                "Python docstring",
                allow_backtick_quotes=True,
            )
        )

    is_production_script = rel_path.startswith("mise-tasks/") and not rel_path.startswith("mise-tasks/_tests/")
    if is_production_script:
        allowed_funcs = ALLOWED_JAPANESE_STRING_FUNCTIONS.get(rel_path, frozenset())
        violations.extend(_collect_python_string_violations(rel_path, tree, docstring_nodes, allowed_funcs))

    return violations


def extract_shell_comments(source: str) -> list[tuple[int, str]]:
    """Extract `#` comments (including `# MISE` / `# USAGE` directives) from shell scripts."""
    comments: list[tuple[int, str]] = []
    for line_no, line in enumerate(source.splitlines(), start=1):
        in_single = False
        in_double = False
        escaped = False
        for idx, ch in enumerate(line):
            if escaped:
                escaped = False
                continue
            if ch == "\\" and not in_single:
                escaped = True
                continue
            if ch == "'" and not in_double:
                in_single = not in_single
                continue
            if ch == '"' and not in_single:
                in_double = not in_double
                continue
            if ch == "#" and not in_single and not in_double and (idx == 0 or line[idx - 1] in " \t;(&|"):
                comments.append((line_no, line[idx:]))
                break
    return comments


def check_shell_source(rel_path: str, source: str) -> list[LanguageViolation]:
    violations: list[LanguageViolation] = []
    for line_no, text in extract_shell_comments(source):
        violations.extend(
            _check_multiline_text(
                rel_path,
                line_no,
                text,
                "shell-comment",
                "Shell comment",
                allow_backtick_quotes=True,
            )
        )
    return violations


def is_supported_file(rel_path: str) -> bool:
    path = Path(rel_path)
    if "__pycache__" in path.parts:
        return False
    suffix = path.suffix.lower()
    if rel_path.startswith(("Sources/", "Tests/")):
        return suffix == ".swift" or (rel_path.startswith("Sources/") and suffix in C_FAMILY_EXTENSIONS)
    if rel_path.startswith("mise-tasks/"):
        return suffix in {".py", ".sh"}
    return False


def check_file(rel_path: str, source: str) -> list[LanguageViolation]:
    suffix = Path(rel_path).suffix.lower()
    if suffix == ".swift":
        return check_swift_source(rel_path, source)
    if suffix in C_FAMILY_EXTENSIONS:
        return check_c_source(rel_path, source)
    if suffix == ".py":
        return check_python_source(rel_path, source)
    if suffix == ".sh":
        return check_shell_source(rel_path, source)
    return []


def collect_target_files(root_dir: Path, requested_paths: Sequence[str]) -> list[Path]:
    resolved_root = root_dir.resolve()
    if not requested_paths:
        collected: list[Path] = []
        for root_name in ("Sources", "Tests", "mise-tasks"):
            base = resolved_root / root_name
            if not base.is_dir():
                continue
            for file_path in sorted(base.rglob("*")):
                if not file_path.is_file():
                    continue
                rel_path = file_path.relative_to(resolved_root).as_posix()
                if is_supported_file(rel_path):
                    collected.append(file_path)
        return collected

    seen: dict[Path, None] = {}
    for raw in requested_paths:
        candidate = Path(raw)
        resolved = (candidate if candidate.is_absolute() else (resolved_root / candidate)).resolve()
        if not resolved.exists():
            raise FileNotFoundError(f"Path not found: {raw}")

        if resolved.is_dir():
            for file_path in sorted(resolved.rglob("*")):
                if not file_path.is_file() or not file_path.is_relative_to(resolved_root):
                    continue
                rel_path = file_path.relative_to(resolved_root).as_posix()
                if is_supported_file(rel_path):
                    seen[file_path] = None
        elif resolved.is_relative_to(resolved_root):
            rel_path = resolved.relative_to(resolved_root).as_posix()
            if is_supported_file(rel_path):
                seen[resolved] = None

    return sorted(seen.keys())


def _leading_indent(line: str) -> str:
    return line[: len(line) - len(line.lstrip(" \t"))]


def _strip_readme_switcher_link(line: str, target: str) -> tuple[str, bool]:
    """Remove HTML or Markdown links targeting the paired README file."""
    escaped = re.escape(target)
    html_pattern = re.compile(
        rf"<a\s+[^>]*\bhref\s*=\s*(?:\"{escaped}\"|'{escaped}')[^>]*>.*?</a>",
        re.IGNORECASE,
    )
    md_pattern = re.compile(rf"\[[^\]]*\]\(\s*{escaped}\s*\)")
    updated, html_count = html_pattern.subn("", line)
    updated, md_count = md_pattern.subn("", updated)
    return updated, (html_count + md_count) > 0


def _match_fence(
    line: str,
    active_fence: tuple[str, int] | None,
) -> tuple[str, tuple[str, int] | None, tuple[object, ...]]:
    match = _FENCE_PATTERN.match(line)
    if match:
        indent, marker, rest = match.groups()
        char = marker[0]
        length = len(marker)
        if active_fence is None:
            return "open", (char, length), ("fence-open", indent, char, length, rest.strip())
        if char == active_fence[0] and length >= active_fence[1] and not rest.strip():
            return "close", None, ("fence-close", indent, char, length)
    if active_fence is not None:
        return "inside", active_fence, ("code-blank",) if not line.strip() else ("code-line",)
    return "outside", None, ()


def _parse_html_attrs(attrs_raw: str) -> list[tuple[str, str]]:
    attrs: list[tuple[str, str]] = []
    for match in _HTML_ATTR_PATTERN.finditer(attrs_raw):
        name = match.group(1).lower()
        value = match.group(2) if match.group(2) is not None else match.group(3)
        if value is None:
            value = match.group(4) or ""
        attrs.append((name, value))
    return attrs


def _normalize_html_tag_line(line: str) -> tuple[tuple[object, ...], ...] | None:
    stripped = line.strip()
    if not (stripped.startswith("<") and stripped.endswith(">")):
        return None
    tags: list[tuple[object, ...]] = []
    for match in _HTML_TAG_PATTERN.finditer(stripped):
        closing, tag_name, attrs_raw, self_closing = match.groups()
        kept_attrs = tuple(
            sorted(
                (name, value) for name, value in _parse_html_attrs(attrs_raw) if name not in _HTML_TRANSLATABLE_ATTRS
            )
        )
        tags.append((closing, tag_name.lower(), self_closing, kept_attrs))
    return tuple(tags) if tags else None


def _line_structure_signature(line: str) -> tuple[object, ...]:
    if not line.strip():
        return ("blank",)
    alert_match = _ALERT_PATTERN.match(line)
    if alert_match:
        return ("alert", alert_match.group(2).upper())
    quote_match = _BLOCKQUOTE_PATTERN.match(line)
    if quote_match:
        return ("blockquote", quote_match.group(1).count(">"))
    heading_match = _ATX_HEADING_PATTERN.match(line)
    if heading_match:
        return ("heading", heading_match.group(1), len(heading_match.group(2)))
    ordered_match = _ORDERED_LIST_PATTERN.match(line)
    if ordered_match:
        return ("ordered-list", ordered_match.group(1), ordered_match.group(2), ordered_match.group(3))
    unordered_match = _UNORDERED_LIST_PATTERN.match(line)
    if unordered_match:
        return ("unordered-list", unordered_match.group(1), unordered_match.group(2))
    if _THEMATIC_BREAK_PATTERN.match(line):
        return ("thematic-break",)
    stripped = line.strip()
    if stripped.startswith("|"):
        cells = [cell.strip() for cell in stripped.strip("|").split("|")]
        if cells and all(_TABLE_SEP_CELL_PATTERN.match(cell) for cell in cells):
            return ("table-sep", len(cells))
        return ("table-row", len(cells))
    html_tags = _normalize_html_tag_line(line)
    if html_tags is not None:
        return ("html", _leading_indent(line), html_tags)
    return ("text", _leading_indent(line))


def _extract_line_link_targets(line: str) -> list[str]:
    without_backticks = strip_backtick_spans(line)
    targets = [match.group(1).strip() for match in _MD_LINK_PATTERN.finditer(without_backticks)]
    for tag_match in _HTML_TAG_PATTERN.finditer(without_backticks):
        for name, value in _parse_html_attrs(tag_match.group(3)):
            if name in _HTML_LINK_ATTRS:
                targets.append(value.strip())
    return sorted(targets)


def check_readme_pair(
    ja_source: str,
    en_source: str,
    ja_path: str = README_JA_REL_PATH,
    en_path: str = README_EN_REL_PATH,
) -> list[LanguageViolation]:
    """Verify line-by-line structural parity, link parity, and English-only text for README pairs."""
    violations: list[LanguageViolation] = []
    ja_lines = ja_source.splitlines()
    en_lines = en_source.splitlines()

    length_mismatch = len(ja_lines) != len(en_lines)
    if length_mismatch:
        violations.append(
            LanguageViolation(
                path=en_path,
                line=min(len(ja_lines), len(en_lines)) + 1,
                rule="readme-line-count",
                message=f"Line count mismatch ({ja_path}: {len(ja_lines)}, {en_path}: {len(en_lines)})",
            )
        )

    ja_fence: tuple[str, int] | None = None
    en_fence: tuple[str, int] | None = None
    for line_no, (ja_line, en_line) in enumerate(zip(ja_lines, en_lines, strict=False), start=1):
        ja_state, ja_fence, ja_fence_sig = _match_fence(ja_line, ja_fence)
        en_state, en_fence, en_fence_sig = _match_fence(en_line, en_fence)

        if ja_state == "outside" and en_state == "outside":
            _, ja_is_switcher = _strip_readme_switcher_link(ja_line, README_EN_REL_PATH)
            _, en_is_switcher = _strip_readme_switcher_link(en_line, README_JA_REL_PATH)
            if ja_is_switcher and en_is_switcher:
                if _leading_indent(ja_line) != _leading_indent(en_line):
                    violations.append(
                        LanguageViolation(
                            path=en_path,
                            line=line_no,
                            rule="readme-structure",
                            message=f"Language switcher indentation mismatch against {ja_path}:{line_no}",
                        )
                    )
                    if length_mismatch:
                        break
                continue

            ja_sig = _line_structure_signature(ja_line)
            en_sig = _line_structure_signature(en_line)
            if ja_sig != en_sig:
                violations.append(
                    LanguageViolation(
                        path=en_path,
                        line=line_no,
                        rule="readme-structure",
                        message=f"Structure mismatch against {ja_path}:{line_no} (expected {ja_sig}, got {en_sig})",
                    )
                )
                if length_mismatch:
                    break
                continue

            ja_links = _extract_line_link_targets(ja_line)
            en_links = _extract_line_link_targets(en_line)
            if ja_links != en_links:
                violations.append(
                    LanguageViolation(
                        path=en_path,
                        line=line_no,
                        rule="readme-links",
                        message=f"Link/image target mismatch against {ja_path}:{line_no} ({ja_links} vs {en_links})",
                    )
                )
                if length_mismatch:
                    break
        elif ja_fence_sig != en_fence_sig:
            violations.append(
                LanguageViolation(
                    path=en_path,
                    line=line_no,
                    rule="readme-structure",
                    message=(
                        f"Code fence mismatch against {ja_path}:{line_no} (expected {ja_fence_sig}, got {en_fence_sig})"
                    ),
                )
            )
            if length_mismatch:
                break

    for line_no, en_line in enumerate(en_lines, start=1):
        candidate, _ = _strip_readme_switcher_link(en_line, README_JA_REL_PATH)
        excerpt = _find_japanese_excerpt(candidate, allow_backtick_quotes=False)
        if excerpt is not None:
            violations.append(
                LanguageViolation(
                    path=en_path,
                    line=line_no,
                    rule="readme-en-japanese",
                    message=f"Unexpected Japanese text in {en_path}: {excerpt}",
                )
            )

    return violations


def check_readme_pair_in_repo(root_dir: Path) -> list[LanguageViolation]:
    """Validate README.md and README.en.md under the repository root."""
    ja_file = root_dir / README_JA_REL_PATH
    en_file = root_dir / README_EN_REL_PATH
    missing: list[LanguageViolation] = []
    if not ja_file.is_file():
        missing.append(
            LanguageViolation(
                path=README_JA_REL_PATH,
                line=1,
                rule="readme-missing",
                message=f"Missing required file: {README_JA_REL_PATH}",
            )
        )
    if not en_file.is_file():
        missing.append(
            LanguageViolation(
                path=README_EN_REL_PATH,
                line=1,
                rule="readme-missing",
                message=f"Missing required file: {README_EN_REL_PATH}",
            )
        )
    if missing:
        return missing
    return check_readme_pair(ja_file.read_text(encoding="utf-8"), en_file.read_text(encoding="utf-8"))


def should_check_readme_pair(root_dir: Path, requested_paths: Sequence[str]) -> bool:
    """Return True when README parity should be checked for the requested paths."""
    if not requested_paths:
        return True
    resolved_root = root_dir.resolve()
    for raw in requested_paths:
        candidate = Path(raw)
        resolved = (candidate if candidate.is_absolute() else (resolved_root / candidate)).resolve()
        if resolved == resolved_root:
            return True
        if (
            resolved.is_relative_to(resolved_root)
            and resolved.relative_to(resolved_root).as_posix() in README_PAIR_PATHS
        ):
            return True
    return False


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
) -> int:
    requested_paths = usage_list("paths", environ=environ)

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir.resolve()

    try:
        files = collect_target_files(resolved_root, requested_paths)
    except FileNotFoundError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2

    all_violations: list[LanguageViolation] = []
    for file_path in files:
        rel_path = file_path.relative_to(resolved_root).as_posix()
        source = file_path.read_text(encoding="utf-8")
        all_violations.extend(check_file(rel_path, source))

    check_readme = should_check_readme_pair(resolved_root, requested_paths)
    if check_readme:
        all_violations.extend(check_readme_pair_in_repo(resolved_root))

    if all_violations:
        print("Error: Language policy check failed:", file=sys.stderr)
        for violation in all_violations:
            print(f"  {violation.format()}", file=sys.stderr)
        return 1

    suffix = ", README pair verified" if check_readme else ""
    print(f"OK: language policy checks passed ({len(files)} files{suffix})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
