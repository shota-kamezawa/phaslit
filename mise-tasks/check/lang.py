#!/usr/bin/env python3
# MISE description="Verify language policy (English-only zones, README parity, and .strings integrity)"
# USAGE arg "[paths]..." help="Optional file or directory paths to inspect"
"""Static code, script, README, and .strings language policy checks for Phaslit (zero external dependencies)."""

from __future__ import annotations

import ast
import io
import re
import subprocess
import sys
import tokenize
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_list

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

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

README_JA_REL_PATH = "README.md"
README_EN_REL_PATH = "README.en.md"
README_PAIR_PATHS: frozenset[str] = frozenset({README_JA_REL_PATH, README_EN_REL_PATH})
README_LOCALIZED_IMAGES_PREFIX = "docs/images/"
_README_LOCALIZED_IMAGE_PLACEHOLDER = "docs/images/<locale>/"

STRINGS_BASE_LOCALE = "en"
STRINGS_BUNDLE_SPECS: tuple[tuple[str, str], ...] = (
    ("Sources/Core/PhaslitLocalization/Resources", "Localizable.strings"),
    ("Resources", "InfoPlist.strings"),
)

_FORMAT_SPECIFIER_PATTERN = re.compile(
    r"%(?:%|"
    r"(?:(?P<pos>[1-9]\d*)\$)?"
    r"(?P<flags>[-+ #0']*)"
    r"(?P<width>\d+|\*)?"
    r"(?:\.(?P<prec>\d+|\*))?"
    r"(?P<length>hh|h|ll|l|q|L|z|t|j)?"
    r"(?P<conv>[@dDiuUxXoOeEfFgGcCsSpPaA])"
    r")"
)
_UNQUOTED_STRINGS_KEY_PATTERN = re.compile(r"[A-Za-z0-9_.-]+")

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
    is_source_file = rel_path.startswith("Sources/")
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

    if is_source_file:
        for line_no, text in lexed.string_chunks:
            violations.extend(
                _check_multiline_text(
                    rel_path,
                    line_no,
                    text,
                    "swift-string",
                    "Swift string literal under Sources/",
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


def _normalize_readme_link_target(target: str, locale: str | None) -> str:
    """Normalize `docs/images/<locale>/<filename>` for the matching README locale while preserving all other paths."""
    if locale is None:
        return target
    prefix = f"{README_LOCALIZED_IMAGES_PREFIX}{locale}/"
    if target.startswith(prefix) and len(target) > len(prefix):
        return _README_LOCALIZED_IMAGE_PLACEHOLDER + target[len(prefix) :]
    return target


def _normalize_html_tag_line(line: str, *, locale: str | None = None) -> tuple[tuple[object, ...], ...] | None:
    stripped = line.strip()
    if not (stripped.startswith("<") and stripped.endswith(">")):
        return None
    tags: list[tuple[object, ...]] = []
    for match in _HTML_TAG_PATTERN.finditer(stripped):
        closing, tag_name, attrs_raw, self_closing = match.groups()
        kept_attrs = tuple(
            sorted(
                (
                    name,
                    _normalize_readme_link_target(value.strip(), locale) if name in _HTML_LINK_ATTRS else value,
                )
                for name, value in _parse_html_attrs(attrs_raw)
                if name not in _HTML_TRANSLATABLE_ATTRS
            )
        )
        tags.append((closing, tag_name.lower(), self_closing, kept_attrs))
    return tuple(tags) if tags else None


def _line_structure_signature(line: str, *, locale: str | None = None) -> tuple[object, ...]:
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
    html_tags = _normalize_html_tag_line(line, locale=locale)
    if html_tags is not None:
        return ("html", _leading_indent(line), html_tags)
    return ("text", _leading_indent(line))


def _extract_line_link_targets(line: str, *, locale: str | None = None) -> list[str]:
    without_backticks = strip_backtick_spans(line)
    targets = [
        _normalize_readme_link_target(match.group(1).strip(), locale)
        for match in _MD_LINK_PATTERN.finditer(without_backticks)
    ]
    for tag_match in _HTML_TAG_PATTERN.finditer(without_backticks):
        for name, value in _parse_html_attrs(tag_match.group(3)):
            if name in _HTML_LINK_ATTRS:
                targets.append(_normalize_readme_link_target(value.strip(), locale))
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

            ja_sig = _line_structure_signature(ja_line, locale="ja")
            en_sig = _line_structure_signature(en_line, locale="en")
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

            ja_links = _extract_line_link_targets(ja_line, locale="ja")
            en_links = _extract_line_link_targets(en_line, locale="en")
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


def _collect_visible_relative_files(base_dir: Path) -> set[str]:
    if not base_dir.is_dir():
        return set()
    return {
        path.relative_to(base_dir).as_posix()
        for path in base_dir.rglob("*")
        if path.is_file() and not any(part.startswith(".") for part in path.relative_to(base_dir).parts)
    }


def _check_localized_readme_images_in_repo(
    root_dir: Path,
    ja_source: str,
    en_source: str,
    ja_path: str = README_JA_REL_PATH,
    en_path: str = README_EN_REL_PATH,
) -> list[LanguageViolation]:
    """Verify referenced localized README images exist on disk and ja/en directories stay paired."""
    violations: list[LanguageViolation] = []
    for rel_path, source, locale in ((ja_path, ja_source, "ja"), (en_path, en_source, "en")):
        prefix = f"{README_LOCALIZED_IMAGES_PREFIX}{locale}/"
        active_fence: tuple[str, int] | None = None
        for line_no, line in enumerate(source.splitlines(), start=1):
            state, active_fence, _ = _match_fence(line, active_fence)
            if state != "outside":
                continue
            violations.extend(
                LanguageViolation(
                    path=rel_path,
                    line=line_no,
                    rule="readme-missing-image",
                    message=f"Referenced localized image not found: {target}",
                )
                for target in _extract_line_link_targets(line, locale=None)
                if target.startswith(prefix) and len(target) > len(prefix) and not (root_dir / target).is_file()
            )

    ja_dir = root_dir / README_LOCALIZED_IMAGES_PREFIX / "ja"
    en_dir = root_dir / README_LOCALIZED_IMAGES_PREFIX / "en"
    if ja_dir.is_dir() or en_dir.is_dir():
        ja_files = _collect_visible_relative_files(ja_dir)
        en_files = _collect_visible_relative_files(en_dir)
        violations.extend(
            LanguageViolation(
                path=f"{README_LOCALIZED_IMAGES_PREFIX}en/{rel}",
                line=1,
                rule="readme-image-pair",
                message=f"Missing English counterpart for {README_LOCALIZED_IMAGES_PREFIX}ja/{rel}",
            )
            for rel in sorted(ja_files - en_files)
        )
        violations.extend(
            LanguageViolation(
                path=f"{README_LOCALIZED_IMAGES_PREFIX}ja/{rel}",
                line=1,
                rule="readme-image-pair",
                message=f"Missing Japanese counterpart for {README_LOCALIZED_IMAGES_PREFIX}en/{rel}",
            )
            for rel in sorted(en_files - ja_files)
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
    ja_source = ja_file.read_text(encoding="utf-8")
    en_source = en_file.read_text(encoding="utf-8")
    return [
        *check_readme_pair(ja_source, en_source),
        *_check_localized_readme_images_in_repo(root_dir, ja_source, en_source),
    ]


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


def _unescape_strings_literal(raw: str) -> str:
    out: list[str] = []
    i = 0
    n = len(raw)
    simple_escapes = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "a": "\a", "b": "\b", "f": "\f", "v": "\v"}
    while i < n:
        ch = raw[i]
        if ch != "\\" or i + 1 >= n:
            out.append(ch)
            i += 1
            continue
        nxt = raw[i + 1]
        if nxt in simple_escapes:
            out.append(simple_escapes[nxt])
            i += 2
            continue
        if nxt in ("U", "u") and i + 6 <= n:
            hex_part = raw[i + 2 : i + 6]
            try:
                out.append(chr(int(hex_part, 16)))
                i += 6
                continue
            except ValueError:
                pass
        if nxt in "01234567":
            end = i + 2
            while end < min(n, i + 4) and raw[end] in "01234567":
                end += 1
            out.append(chr(int(raw[i + 1 : end], 8)))
            i = end
            continue
        out.append(nxt)
        i += 2
    return "".join(out)


def _skip_strings_ws_and_comments(source: str, idx: int, line: int) -> tuple[int, int]:
    n = len(source)
    while idx < n:
        ch = source[idx]
        if ch == "\n":
            line += 1
            idx += 1
        elif ch in " \t\r\ufeff":
            idx += 1
        elif ch == "/" and idx + 1 < n and source[idx + 1] == "/":
            idx += 2
            while idx < n and source[idx] != "\n":
                idx += 1
        elif ch == "/" and idx + 1 < n and source[idx + 1] == "*":
            comment_start_line = line
            idx += 2
            closed = False
            while idx + 1 < n:
                if source[idx] == "*" and source[idx + 1] == "/":
                    idx += 2
                    closed = True
                    break
                if source[idx] == "\n":
                    line += 1
                idx += 1
            if not closed:
                raise ValueError(f"Unclosed block comment starting at line {comment_start_line}")
        else:
            break
    return idx, line


def _read_strings_token(source: str, idx: int, line: int) -> tuple[str, int, int, int]:
    n = len(source)
    start_line = line
    if source[idx] == '"':
        idx += 1
        start = idx
        while idx < n:
            ch = source[idx]
            if ch == "\\":
                if idx + 1 >= n:
                    raise ValueError(f"Unterminated escape sequence at line {line}")
                if source[idx + 1] == "\n":
                    line += 1
                idx += 2
                continue
            if ch == '"':
                raw = source[start:idx]
                return _unescape_strings_literal(raw), start_line, idx + 1, line
            if ch == "\n":
                line += 1
            idx += 1
        raise ValueError(f"Unclosed string literal starting at line {start_line}")

    match = _UNQUOTED_STRINGS_KEY_PATTERN.match(source, idx)
    if match is None:
        raise ValueError(f"Unexpected character {source[idx]!r} at line {line}")
    return match.group(0), start_line, match.end(), line


def parse_strings_file(source: str) -> list[tuple[int, str, str]]:
    """Parse an Apple UTF-8 `.strings` file into `(line_no, key, value)` entries."""
    entries: list[tuple[int, str, str]] = []
    n = len(source)
    idx, line = _skip_strings_ws_and_comments(source, 0, 1)
    while idx < n:
        key, key_line, idx, line = _read_strings_token(source, idx, line)
        idx, line = _skip_strings_ws_and_comments(source, idx, line)
        if idx >= n or source[idx] != "=":
            raise ValueError(f"Expected '=' after key {key!r} at line {line}")
        idx += 1
        idx, line = _skip_strings_ws_and_comments(source, idx, line)
        if idx >= n:
            raise ValueError(f"Expected value for key {key!r} at line {line}")
        value, _, idx, line = _read_strings_token(source, idx, line)
        idx, line = _skip_strings_ws_and_comments(source, idx, line)
        if idx >= n or source[idx] != ";":
            raise ValueError(f"Expected ';' after value for key {key!r} at line {line}")
        idx += 1
        entries.append((key_line, key, value))
        idx, line = _skip_strings_ws_and_comments(source, idx, line)
    return entries


def extract_format_specifiers(text: str) -> dict[int, frozenset[str]]:
    """Extract positional-normalized Foundation/printf format specifiers keyed by 1-based argument index."""
    specifiers: dict[int, set[str]] = {}
    next_sequential_index = 1
    for match in _FORMAT_SPECIFIER_PATTERN.finditer(text):
        if match.group(0) == "%%":
            continue
        pos = match.group("pos")
        if pos is not None:
            arg_index = int(pos)
        else:
            arg_index = next_sequential_index
            next_sequential_index += 1
        flags = match.group("flags") or ""
        width = match.group("width") or ""
        prec = match.group("prec")
        prec_part = f".{prec}" if prec is not None else ""
        length = match.group("length") or ""
        conv = match.group("conv")
        spec = f"{flags}{width}{prec_part}{length}{conv}"
        specifiers.setdefault(arg_index, set()).add(spec)
    return {idx: frozenset(specs) for idx, specs in sorted(specifiers.items())}


def run_plutil_lint(
    file_path: Path,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    platform: str | None = None,
) -> str | None:
    """Run `plutil -lint` on a `.strings` file; fall back to pure-Python parsing when absent off macOS."""
    effective_platform = sys.platform if platform is None else platform
    try:
        proc = runner(
            ["plutil", "-lint", "--", str(file_path)],
            capture_output=True,
            text=True,
        )
    except FileNotFoundError:
        if effective_platform != "darwin":
            return None
        return "Failed to invoke plutil: plutil not found"
    except OSError as exc:
        return f"Failed to invoke plutil: {exc}"
    if proc.returncode == 0:
        return None
    detail = (proc.stderr or proc.stdout or f"plutil exited with code {proc.returncode}").strip()
    return detail.splitlines()[0] if detail else f"plutil exited with code {proc.returncode}"


def check_strings_locale_parity(root_dir: Path) -> list[LanguageViolation]:
    """Verify every configured `.strings` bundle defines the exact same set of `*.lproj` locales."""
    locales_by_bundle: list[tuple[str, str, set[str]]] = []
    for base_rel_dir, filename in STRINGS_BUNDLE_SPECS:
        base_dir = root_dir / base_rel_dir
        if not base_dir.is_dir():
            return []
        locales = {p.name.removesuffix(".lproj") for p in base_dir.glob("*.lproj") if p.is_dir()}
        locales_by_bundle.append((base_rel_dir, filename, locales))

    if len(locales_by_bundle) < 2:
        return []

    reference_dir, _reference_file, reference_locales = locales_by_bundle[0]
    violations: list[LanguageViolation] = []
    for base_rel_dir, filename, locales in locales_by_bundle[1:]:
        if locales != reference_locales:
            missing = sorted(reference_locales - locales)
            extra = sorted(locales - reference_locales)
            details: list[str] = []
            if missing:
                details.append(f"missing {missing}")
            if extra:
                details.append(f"extra {extra}")
            violations.append(
                LanguageViolation(
                    path=f"{base_rel_dir}/{filename}",
                    line=1,
                    rule="strings-locale-mismatch",
                    message=(
                        f"Locale directories do not match {reference_dir}/*.lproj "
                        f"({'; '.join(details)}; expected {sorted(reference_locales)})"
                    ),
                )
            )
    return violations


def check_strings_bundle(
    root_dir: Path,
    base_rel_dir: str,
    filename: str,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> list[LanguageViolation]:
    """Validate `.strings` syntax, duplicate/empty entries, key parity, and format specifier parity."""
    violations: list[LanguageViolation] = []
    base_dir = root_dir / base_rel_dir
    base_lproj_rel = f"{base_rel_dir}/{STRINGS_BASE_LOCALE}.lproj/{filename}"

    if not base_dir.is_dir():
        return [
            LanguageViolation(
                path=base_lproj_rel,
                line=1,
                rule="strings-missing-base",
                message=f"Localization directory not found: {base_rel_dir}",
            )
        ]

    lproj_dirs = sorted((p for p in base_dir.glob("*.lproj") if p.is_dir()), key=lambda p: p.name)
    base_lproj_file = base_dir / f"{STRINGS_BASE_LOCALE}.lproj" / filename
    if not base_lproj_file.is_file():
        return [
            LanguageViolation(
                path=base_lproj_rel,
                line=1,
                rule="strings-missing-base",
                message=f"Base locale file not found: {base_lproj_rel}",
            )
        ]

    parsed_by_locale: dict[str, tuple[str, dict[str, tuple[int, str]]]] = {}
    for lproj_dir in lproj_dirs:
        locale = lproj_dir.name.removesuffix(".lproj")
        file_path = lproj_dir / filename
        rel_path = file_path.relative_to(root_dir).as_posix()
        if not file_path.is_file():
            violations.append(
                LanguageViolation(
                    path=rel_path,
                    line=1,
                    rule="strings-missing-file",
                    message=f"Missing {filename} in {lproj_dir.name}",
                )
            )
            continue

        lint_error = run_plutil_lint(file_path, runner=runner)
        if lint_error is not None:
            violations.append(
                LanguageViolation(
                    path=rel_path,
                    line=1,
                    rule="strings-syntax",
                    message=f"plutil -lint failed: {lint_error}",
                )
            )
            continue

        source = file_path.read_text(encoding="utf-8")
        try:
            entries = parse_strings_file(source)
        except ValueError as exc:
            violations.append(
                LanguageViolation(
                    path=rel_path,
                    line=1,
                    rule="strings-syntax",
                    message=f"Failed to parse .strings file: {exc}",
                )
            )
            continue

        key_map: dict[str, tuple[int, str]] = {}
        for line_no, key, value in entries:
            if key in key_map:
                first_line = key_map[key][0]
                violations.append(
                    LanguageViolation(
                        path=rel_path,
                        line=line_no,
                        rule="strings-duplicate-key",
                        message=f"Duplicate key `{key}` (first defined at line {first_line})",
                    )
                )
                continue
            key_map[key] = (line_no, value)
            if not value.strip():
                violations.append(
                    LanguageViolation(
                        path=rel_path,
                        line=line_no,
                        rule="strings-empty-value",
                        message=f"Empty value for key `{key}`",
                    )
                )
        parsed_by_locale[locale] = (rel_path, key_map)

    base_entry = parsed_by_locale.get(STRINGS_BASE_LOCALE)
    if base_entry is None:
        return violations

    _, base_keys = base_entry
    for locale, (rel_path, locale_keys) in sorted(parsed_by_locale.items()):
        if locale == STRINGS_BASE_LOCALE:
            continue
        violations.extend(
            LanguageViolation(
                path=rel_path,
                line=1,
                rule="strings-missing-key",
                message=f"Missing key `{missing_key}` (present in {STRINGS_BASE_LOCALE}.lproj/{filename})",
            )
            for missing_key in sorted(base_keys.keys() - locale_keys.keys())
        )
        for extra_key in sorted(locale_keys.keys() - base_keys.keys()):
            extra_line = locale_keys[extra_key][0]
            violations.append(
                LanguageViolation(
                    path=rel_path,
                    line=extra_line,
                    rule="strings-extra-key",
                    message=f"Extra key `{extra_key}` not present in {STRINGS_BASE_LOCALE}.lproj/{filename}",
                )
            )
        for shared_key in sorted(base_keys.keys() & locale_keys.keys()):
            _, base_value = base_keys[shared_key]
            loc_line, loc_value = locale_keys[shared_key]
            base_specs = extract_format_specifiers(base_value)
            loc_specs = extract_format_specifiers(loc_value)
            if base_specs != loc_specs:
                violations.append(
                    LanguageViolation(
                        path=rel_path,
                        line=loc_line,
                        rule="strings-format-specifier",
                        message=(
                            f"Format specifier mismatch for key `{shared_key}` (expected {base_specs}, got {loc_specs})"
                        ),
                    )
                )

    return violations


def should_check_strings_bundle(
    root_dir: Path,
    requested_paths: Sequence[str],
    base_rel_dir: str,
    filename: str,
) -> bool:
    """Return True when the specified `.strings` bundle should be validated for the requested paths."""
    if not requested_paths:
        return True
    resolved_root = root_dir.resolve()
    bundle_root = (resolved_root / base_rel_dir).resolve()
    for raw in requested_paths:
        candidate = Path(raw)
        resolved = (candidate if candidate.is_absolute() else (resolved_root / candidate)).resolve()
        if resolved == resolved_root or bundle_root.is_relative_to(resolved):
            return True
        if resolved.is_relative_to(bundle_root):
            if resolved.is_dir():
                return True
            if resolved.name == filename and resolved.parent.name.endswith(".lproj"):
                return True
    return False


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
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

    checked_strings_bundles = 0
    for base_rel_dir, filename in STRINGS_BUNDLE_SPECS:
        if should_check_strings_bundle(resolved_root, requested_paths, base_rel_dir, filename):
            checked_strings_bundles += 1
            all_violations.extend(check_strings_bundle(resolved_root, base_rel_dir, filename, runner=runner))
    if checked_strings_bundles == len(STRINGS_BUNDLE_SPECS):
        all_violations.extend(check_strings_locale_parity(resolved_root))

    if all_violations:
        print("Error: Language policy check failed:", file=sys.stderr)
        for violation in all_violations:
            print(f"  {violation.format()}", file=sys.stderr)
        return 1

    notes: list[str] = [f"{len(files)} files"]
    if check_readme:
        notes.append("README pair verified")
    if checked_strings_bundles:
        notes.append(f"{checked_strings_bundles} .strings bundle(s) verified")
    print(f"OK: language policy checks passed ({', '.join(notes)})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
