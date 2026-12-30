#!/usr/bin/env python3
# MISE description="Verify target dependency boundaries, forbidden imports, and documentation budgets"
# USAGE flag "--root <dir>" help="Inspect the specified repository root instead of the default workspace"
# USAGE flag "--dump-package" help="Resolve targets via swift package dump-package (use after Package.swift changes)"
"""Lightweight architecture checks for Phaslit (zero external dependencies).

Checks:
  1. Target layout & dependency matrix check against Package.swift.
  2. Layer-specific forbidden framework import check under Sources/.
  3. Documentation 2-axis budget check (max lines + max prose chars):
     - AGENTS.md: max 100 lines / 4,500 chars (required)
     - docs/architecture.md: max 200 lines / 8,000 chars (checked when present)
     Character counts exclude HTML comments and Mermaid fenced blocks.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_bool, usage_path

if TYPE_CHECKING:
    from collections.abc import Mapping

LAYER_RANK: dict[str, int] = {
    "Core": 0,
    "Audio": 1,
    "Application": 2,
    "Presentation": 3,
}


@dataclass(frozen=True)
class TargetSpec:
    layer: str
    role: str
    path: str
    allowed_deps: frozenset[str]


TARGET_SPECS: dict[str, TargetSpec] = {
    # Core Layer
    "CPhaslitAtomics": TargetSpec(
        layer="Core",
        role="core_atomics",
        path="Sources/Core/CPhaslitAtomics",
        allowed_deps=frozenset(),
    ),
    "PhaslitDSP": TargetSpec(
        layer="Core",
        role="core_dsp",
        path="Sources/Core/PhaslitDSP",
        allowed_deps=frozenset({"CPhaslitAtomics"}),
    ),
    "PhaslitLocalization": TargetSpec(
        layer="Core",
        role="core_localization",
        path="Sources/Core/PhaslitLocalization",
        allowed_deps=frozenset(),
    ),
    # Audio Layer
    "PhaslitCoreAudioHAL": TargetSpec(
        layer="Audio",
        role="audio_hal",
        path="Sources/Audio/PhaslitCoreAudioHAL",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitLocalization"}),
    ),
    "PhaslitLiveCapture": TargetSpec(
        layer="Audio",
        role="audio_slice",
        path="Sources/Audio/PhaslitLiveCapture",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitDSP", "PhaslitLocalization", "PhaslitCoreAudioHAL"}),
    ),
    "PhaslitFilePlayback": TargetSpec(
        layer="Audio",
        role="audio_slice",
        path="Sources/Audio/PhaslitFilePlayback",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitDSP", "PhaslitLocalization", "PhaslitCoreAudioHAL"}),
    ),
    "PhaslitInputMonitor": TargetSpec(
        layer="Audio",
        role="audio_slice",
        path="Sources/Audio/PhaslitInputMonitor",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitDSP", "PhaslitLocalization", "PhaslitCoreAudioHAL"}),
    ),
    # Application Layer
    "PhaslitApplication": TargetSpec(
        layer="Application",
        role="application",
        path="Sources/Application/PhaslitApplication",
        allowed_deps=frozenset(
            {
                "PhaslitDSP",
                "PhaslitLocalization",
                "PhaslitCoreAudioHAL",
                "PhaslitLiveCapture",
                "PhaslitFilePlayback",
                "PhaslitInputMonitor",
            }
        ),
    ),
    # Presentation Layer
    "PhaslitApp": TargetSpec(
        layer="Presentation",
        role="presentation",
        path="Sources/Presentation/PhaslitApp",
        allowed_deps=frozenset({"PhaslitApplication", "PhaslitDSP", "PhaslitLocalization"}),
    ),
    "PhaslitBenchmark": TargetSpec(
        layer="Presentation",
        role="presentation",
        path="Sources/Presentation/PhaslitBenchmark",
        allowed_deps=frozenset({"PhaslitDSP"}),
    ),
}


@dataclass(frozen=True)
class TestSupportTargetSpec:
    path: str
    allowed_deps: frozenset[str]


TEST_SUPPORT_TARGET_SPECS: dict[str, TestSupportTargetSpec] = {
    "CPhaslitAllocationTracker": TestSupportTargetSpec(
        path="Tests/CPhaslitAllocationTracker",
        allowed_deps=frozenset(),
    ),
    "PhaslitAllocationTracker": TestSupportTargetSpec(
        path="Tests/PhaslitAllocationTracker",
        allowed_deps=frozenset({"CPhaslitAllocationTracker"}),
    ),
    "PhaslitITFTestSupport": TestSupportTargetSpec(
        path="Tests/PhaslitITFTestSupport",
        allowed_deps=frozenset(),
    ),
    "PhaslitConcurrencyTestSupport": TestSupportTargetSpec(
        path="Tests/PhaslitConcurrencyTestSupport",
        allowed_deps=frozenset(),
    ),
}


@dataclass(frozen=True)
class ImportRule:
    rel_dir: str
    forbidden_frameworks: frozenset[str]
    reason: str


IMPORT_RULES: tuple[ImportRule, ...] = (
    ImportRule(
        rel_dir="Sources/Core",
        forbidden_frameworks=frozenset({"SwiftUI", "AppKit"}),
        reason="UI frameworks are forbidden in the Core layer",
    ),
    ImportRule(
        rel_dir="Sources/Audio",
        forbidden_frameworks=frozenset({"SwiftUI", "AppKit"}),
        reason="UI frameworks are forbidden in the Audio layer",
    ),
    ImportRule(
        rel_dir="Sources/Core/PhaslitDSP",
        forbidden_frameworks=frozenset({"CoreAudio", "AVFAudio", "AudioToolbox", "AVFoundation"}),
        reason="platform audio frameworks are forbidden in PhaslitDSP",
    ),
    ImportRule(
        rel_dir="Sources/Core/PhaslitLocalization",
        forbidden_frameworks=frozenset({"CoreAudio", "AVFAudio", "AudioToolbox", "AVFoundation"}),
        reason="platform audio frameworks are forbidden in PhaslitLocalization",
    ),
)


@dataclass(frozen=True)
class DocBudget:
    rel_path: str
    max_lines: int
    max_chars: int
    required: bool


DOC_BUDGETS: tuple[DocBudget, ...] = (
    DocBudget(rel_path="AGENTS.md", max_lines=100, max_chars=4500, required=True),
    DocBudget(
        rel_path="docs/architecture.md",
        max_lines=200,
        max_chars=8000,
        required=False,
    ),
)


@dataclass(frozen=True)
class ParsedTarget:
    name: str
    kind: str
    path: str
    dependencies: tuple[str, ...]


class PackageParseError(Exception):
    pass


# ---------------------------------------------------------------------------
# 1. Package.swift parsing (built-in static parser & swift package dump-package)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Token:
    kind: str  # "IDENT", "STRING", "PUNCT"
    value: str
    line: int


def tokenize_swift(source: str) -> list[Token]:
    tokens: list[Token] = []
    n = len(source)
    i = 0
    line = 1

    while i < n:
        ch = source[i]

        if ch in " \t\r":
            i += 1
            continue
        if ch == "\n":
            line += 1
            i += 1
            continue

        # Single-line comment
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            continue

        # Nestable block comment
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source[i] == "\n":
                    line += 1
                    i += 1
                elif source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            if depth != 0:
                raise PackageParseError("Unclosed block comment in Package.swift")
            continue

        # Raw / multiline / standard string literal
        if ch == "#" or ch == '"':
            hash_count = 0
            j = i
            while j < n and source[j] == "#":
                hash_count += 1
                j += 1
            if j < n and source[j] == '"':
                start_line = line
                is_multiline = source[j : j + 3] == '"""'
                quote_len = 3 if is_multiline else 1
                j += quote_len
                chars: list[str] = []
                closed = False
                while j < n:
                    if source[j] == "\\" and (
                        hash_count == 0 or source[j + 1 : j + 1 + hash_count] == "#" * hash_count
                    ):
                        esc_idx = j + 1 + hash_count
                        if esc_idx < n:
                            esc_ch = source[esc_idx]
                            if esc_ch == "\n":
                                line += 1
                            chars.append(esc_ch)
                            j = esc_idx + 1
                            continue
                    if (
                        source[j : j + quote_len] == '"' * quote_len
                        and source[j + quote_len : j + quote_len + hash_count] == "#" * hash_count
                    ):
                        j += quote_len + hash_count
                        closed = True
                        break
                    if source[j] == "\n":
                        line += 1
                    chars.append(source[j])
                    j += 1
                if not closed:
                    raise PackageParseError(f"Unclosed string literal at line {start_line} in Package.swift")
                tokens.append(Token("STRING", "".join(chars), start_line))
                i = j
                continue
            if ch == "#":
                tokens.append(Token("PUNCT", "#", line))
                i += 1
                continue

        # Identifier
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (source[j].isalnum() or source[j] == "_"):
                j += 1
            tokens.append(Token("IDENT", source[i:j], line))
            i = j
            continue

        # Punctuation / other characters
        tokens.append(Token("PUNCT", ch, line))
        i += 1

    return tokens


def find_matching_delim(tokens: list[Token], start_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    for idx in range(start_idx, len(tokens)):
        tok = tokens[idx]
        if tok.kind == "PUNCT":
            if tok.value == open_ch:
                depth += 1
            elif tok.value == close_ch:
                depth -= 1
                if depth == 0:
                    return idx
    raise PackageParseError(f"Unmatched '{open_ch}' starting at line {tokens[start_idx].line} in Package.swift")


def split_top_level_commas(tokens: list[Token]) -> list[list[Token]]:
    items: list[list[Token]] = []
    current: list[Token] = []
    depth = 0
    for tok in tokens:
        if tok.kind == "PUNCT":
            if tok.value in ("(", "[", "{"):
                depth += 1
            elif tok.value in (")", "]", "}"):
                depth -= 1
            elif tok.value == "," and depth == 0:
                if current:
                    items.append(current)
                    current = []
                continue
        current.append(tok)
    if current:
        items.append(current)
    return items


def parse_labeled_args(tokens: list[Token]) -> dict[str, list[Token]]:
    args: dict[str, list[Token]] = {}
    for item in split_top_level_commas(tokens):
        if len(item) >= 3 and item[0].kind == "IDENT" and item[1].kind == "PUNCT" and item[1].value == ":":
            args[item[0].value] = item[2:]
    return args


def parse_dependency_entry(entry: list[Token]) -> str:
    if len(entry) == 1 and entry[0].kind == "STRING":
        return entry[0].value

    # .target(name: "Foo", ...), .byName(name: "Foo", ...), .product(name: "P", package: "Pkg", ...)
    if (
        len(entry) >= 4
        and entry[0].kind == "PUNCT"
        and entry[0].value == "."
        and entry[1].kind == "IDENT"
        and entry[2].kind == "PUNCT"
        and entry[2].value == "("
        and entry[-1].kind == "PUNCT"
        and entry[-1].value == ")"
    ):
        dep_kind = entry[1].value
        dep_args = parse_labeled_args(entry[3:-1])
        if dep_kind in ("target", "byName"):
            name_toks = dep_args.get("name")
            if name_toks and len(name_toks) == 1 and name_toks[0].kind == "STRING":
                return name_toks[0].value
        elif dep_kind == "product":
            prod_toks = dep_args.get("name")
            pkg_toks = dep_args.get("package")
            if (
                prod_toks
                and len(prod_toks) == 1
                and prod_toks[0].kind == "STRING"
                and pkg_toks
                and len(pkg_toks) == 1
                and pkg_toks[0].kind == "STRING"
            ):
                return f"product:{pkg_toks[0].value}/{prod_toks[0].value}"

    rendered = " ".join(tok.value for tok in entry)
    line = entry[0].line if entry else 0
    raise PackageParseError(f"Unsupported target dependency expression at Package.swift:{line}: {rendered}")


def parse_targets_static(root_dir: str) -> list[ParsedTarget]:
    manifest_path = Path(root_dir) / "Package.swift"
    if not manifest_path.is_file():
        raise PackageParseError(f"Package.swift not found: {manifest_path}")

    with manifest_path.open(encoding="utf-8") as fh:
        source = fh.read()

    tokens = tokenize_swift(source)

    # Locate `Package(` call
    pkg_open_idx = -1
    for idx in range(len(tokens) - 1):
        if (
            tokens[idx].kind == "IDENT"
            and tokens[idx].value == "Package"
            and tokens[idx + 1].kind == "PUNCT"
            and tokens[idx + 1].value == "("
        ):
            pkg_open_idx = idx + 1
            break
    if pkg_open_idx == -1:
        raise PackageParseError("Could not find `Package(...)` declaration in Package.swift")

    pkg_close_idx = find_matching_delim(tokens, pkg_open_idx, "(", ")")
    pkg_args = parse_labeled_args(tokens[pkg_open_idx + 1 : pkg_close_idx])

    targets_toks = pkg_args.get("targets")
    if (
        not targets_toks
        or targets_toks[0].kind != "PUNCT"
        or targets_toks[0].value != "["
        or targets_toks[-1].kind != "PUNCT"
        or targets_toks[-1].value != "]"
    ):
        raise PackageParseError("Could not parse `targets: [...]` array in Package.swift")

    parsed: list[ParsedTarget] = []
    for entry in split_top_level_commas(targets_toks[1:-1]):
        if (
            len(entry) < 4
            or entry[0].kind != "PUNCT"
            or entry[0].value != "."
            or entry[1].kind != "IDENT"
            or entry[2].kind != "PUNCT"
            or entry[2].value != "("
            or entry[-1].kind != "PUNCT"
            or entry[-1].value != ")"
        ):
            rendered = " ".join(tok.value for tok in entry)
            line = entry[0].line if entry else 0
            raise PackageParseError(f"Unsupported target entry at Package.swift:{line}: {rendered}")

        target_kind = entry[1].value
        target_args = parse_labeled_args(entry[3:-1])

        name_toks = target_args.get("name")
        if not name_toks or len(name_toks) != 1 or name_toks[0].kind != "STRING":
            raise PackageParseError(
                f"Target `.{target_kind}` at Package.swift:{entry[0].line} is missing a string literal `name`"
            )
        target_name = name_toks[0].value

        path_toks = target_args.get("path")
        if path_toks is None:
            default_root = "Tests" if target_kind == "testTarget" else "Sources"
            target_path = f"{default_root}/{target_name}"
        elif len(path_toks) == 1 and path_toks[0].kind == "STRING":
            target_path = os.path.normpath(path_toks[0].value).replace("\\", "/")
        else:
            raise PackageParseError(f"Target `{target_name}` has a non-literal `path` in Package.swift")

        deps_toks = target_args.get("dependencies")
        deps: list[str] = []
        if deps_toks is not None:
            if (
                len(deps_toks) < 2
                or deps_toks[0].kind != "PUNCT"
                or deps_toks[0].value != "["
                or deps_toks[-1].kind != "PUNCT"
                or deps_toks[-1].value != "]"
            ):
                raise PackageParseError(f"Target `{target_name}` has a non-array `dependencies` in Package.swift")
            deps.extend(parse_dependency_entry(dep_entry) for dep_entry in split_top_level_commas(deps_toks[1:-1]))

        parsed.append(
            ParsedTarget(
                name=target_name,
                kind=target_kind,
                path=target_path,
                dependencies=tuple(deps),
            )
        )

    return parsed


def parse_targets_dump_package(root_dir: str) -> list[ParsedTarget]:
    try:
        proc = subprocess.run(  # noqa: S603  # fixed swift package command execution
            ["swift", "package", "--package-path", root_dir, "dump-package"],  # noqa: S607  # uses swift from PATH
            check=True,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise PackageParseError(f"Failed to invoke `swift package dump-package`: {exc}") from exc
    except subprocess.CalledProcessError as exc:
        stderr = (exc.stderr or "").strip()
        raise PackageParseError(f"`swift package dump-package` failed (exit={exc.returncode}): {stderr}") from exc

    try:
        manifest = json.loads(proc.stdout)
    except ValueError as exc:
        raise PackageParseError(f"Invalid JSON from `swift package dump-package`: {exc}") from exc

    kind_map = {
        "regular": "target",
        "executable": "executableTarget",
        "test": "testTarget",
        "system": "systemLibrary",
        "binary": "binaryTarget",
        "plugin": "plugin",
        "macro": "macro",
    }

    parsed: list[ParsedTarget] = []
    for item in manifest.get("targets", []):
        name = item.get("name")
        raw_type = item.get("type", "regular")
        if not name:
            raise PackageParseError("Encountered target without `name` in dump-package JSON")

        kind = kind_map.get(raw_type, raw_type)
        raw_path = item.get("path")
        if raw_path:
            path = os.path.normpath(str(raw_path)).replace("\\", "/")
        else:
            default_root = "Tests" if kind == "testTarget" else "Sources"
            path = f"{default_root}/{name}"

        deps: list[str] = []
        for dep in item.get("dependencies", []):
            if not isinstance(dep, dict):
                raise PackageParseError(f"Unsupported dependency entry in dump-package JSON for `{name}`: {dep!r}")
            if dep.get("byName"):
                deps.append(str(dep["byName"][0]))
            elif dep.get("target"):
                deps.append(str(dep["target"][0]))
            elif "product" in dep and len(dep["product"]) >= 2:
                deps.append(f"product:{dep['product'][1]}/{dep['product'][0]}")
            else:
                raise PackageParseError(f"Unsupported dependency format in dump-package JSON for `{name}`: {dep!r}")

        parsed.append(
            ParsedTarget(
                name=str(name),
                kind=kind,
                path=path,
                dependencies=tuple(deps),
            )
        )

    return parsed


def classify_dependency_violation(src: str, dst: str) -> str:
    if src == dst:
        return "Self-dependency is not allowed"
    if dst in TEST_SUPPORT_TARGET_SPECS:
        return "Production target must not depend on test-only target"

    src_spec = TARGET_SPECS[src]
    dst_spec = TARGET_SPECS.get(dst)
    if dst_spec is None:
        return "Dependency outside allowlist matrix (unregistered target or external package)"

    src_rank = LAYER_RANK[src_spec.layer]
    dst_rank = LAYER_RANK[dst_spec.layer]

    if src_rank < dst_rank:
        return f"Reverse dependency from lower layer to higher layer ({src_spec.layer} -> {dst_spec.layer})"
    if src_spec.role == "audio_slice" and dst_spec.role == "audio_slice":
        return "Cross-dependency between Audio feature slices is forbidden"
    if src_spec.role == "audio_hal" and dst_spec.role == "audio_slice":
        return "Reverse dependency from Audio shared HAL to an Audio feature slice is forbidden"
    if src_spec.layer == "Presentation" and (dst_spec.layer == "Audio" or dst == "CPhaslitAtomics"):
        return "Direct dependency from Presentation layer to Audio layer / CPhaslitAtomics is forbidden"
    if src_spec.layer == "Application" and dst == "CPhaslitAtomics":
        return "Direct dependency from Application layer to CPhaslitAtomics is forbidden"
    return "Dependency outside allowlist matrix"


def check_target_dependencies(root_dir: str, parsed_targets: list[ParsedTarget]) -> tuple[list[str], int]:
    violations: list[str] = []
    seen_names: set[str] = set()
    non_test_targets: dict[str, ParsedTarget] = {}
    test_support_targets: dict[str, ParsedTarget] = {}

    for target in parsed_targets:
        if target.name in seen_names:
            violations.append(f"[dependency] Duplicate target `{target.name}` defined in Package.swift")
            continue
        seen_names.add(target.name)

        if target.kind == "testTarget":
            continue
        if target.name in TEST_SUPPORT_TARGET_SPECS:
            test_support_targets[target.name] = target
            continue
        non_test_targets[target.name] = target

    for name, target in test_support_targets.items():
        spec = TEST_SUPPORT_TARGET_SPECS[name]
        if target.kind != "target":
            violations.append(
                f"[dependency] Test-only target `{name}` must have kind `.target` (actual: `.{target.kind}`)"
            )
        if target.path != spec.path:
            violations.append(
                f"[dependency] Test-only target `{name}` path does not match convention "
                f"(actual: `{target.path}`, expected: `{spec.path}`)"
            )
        abs_target_dir = Path(root_dir) / target.path
        if not abs_target_dir.is_dir():
            violations.append(f"[dependency] Directory for test-only target `{name}` does not exist: `{target.path}`")
        for dep in target.dependencies:
            if dep not in spec.allowed_deps:
                allowed_list = ", ".join(sorted(spec.allowed_deps)) or "(none)"
                violations.append(
                    f"[dependency] Test-only target `{name}` -> `{dep}`: "
                    f"Dependency outside allowlist matrix (allowed: {allowed_list})"
                )

    if not non_test_targets:
        violations.append("[dependency] No non-test targets found in Package.swift")
        return violations, 0

    for name, target in non_test_targets.items():
        spec = TARGET_SPECS.get(name)
        if spec is None:
            violations.append(
                f"[dependency] Unregistered production target `{name}` (path: `{target.path}`) detected. "
                "Update the allowlist matrix in mise-tasks/check/arch.py when adding a new target"
            )
            continue

        if target.path != spec.path:
            violations.append(
                f"[dependency] Target `{name}` path does not match convention "
                f"(actual: `{target.path}`, expected: `{spec.path}`)"
            )

        abs_target_dir = Path(root_dir) / target.path
        if not abs_target_dir.is_dir():
            violations.append(f"[dependency] Source directory for target `{name}` does not exist: `{target.path}`")

        for dep in target.dependencies:
            if dep not in spec.allowed_deps:
                reason = classify_dependency_violation(name, dep)
                allowed_list = ", ".join(sorted(spec.allowed_deps)) or "(none)"
                violations.append(f"[dependency] `{name}` -> `{dep}`: {reason} (allowed: {allowed_list})")

    # Verify filesystem layout under Sources/ matches Sources/<Layer>/<Target>
    sources_dir = Path(root_dir) / "Sources"
    if sources_dir.is_dir():
        registered_paths = {t.path for t in non_test_targets.values()}
        for layer_path in sorted(sources_dir.iterdir(), key=lambda p: p.name):
            layer_entry = layer_path.name
            if layer_entry.startswith("."):
                continue
            if not layer_path.is_dir():
                violations.append(
                    f"[dependency] Unexpected file directly under Sources/: `Sources/{layer_entry}` "
                    "(maintain Sources/<Layer>/<Target> layout)"
                )
                continue
            if layer_entry not in LAYER_RANK:
                violations.append(
                    f"[dependency] Undefined layer directory under Sources/: `Sources/{layer_entry}` "
                    f"(allowed layers: {', '.join(LAYER_RANK.keys())})"
                )
                continue
            for abs_entry in sorted(layer_path.iterdir(), key=lambda p: p.name):
                target_entry = abs_entry.name
                if target_entry.startswith("."):
                    continue
                rel_target_path = f"Sources/{layer_entry}/{target_entry}"
                if not abs_entry.is_dir():
                    violations.append(
                        f"[dependency] Unexpected file directly under layer directory: `{rel_target_path}`"
                    )
                    continue
                if rel_target_path not in registered_paths:
                    violations.append(
                        f"[dependency] Directory under Sources/ is not registered in Package.swift: `{rel_target_path}`"
                    )

    return violations, len(non_test_targets)


# ---------------------------------------------------------------------------
# 2. Forbidden framework import checks
# ---------------------------------------------------------------------------


SWIFT_IMPORT_RE = re.compile(
    r"^\s*"
    r"(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private)\s+)?"
    r"import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"([A-Za-z_][A-Za-z0-9_]*)"
)

C_INCLUDE_RE = re.compile(r'^\s*#\s*(?:include|import)\s*[<"]([A-Za-z_][A-Za-z0-9_]*)[/.>"]')
OBJC_AT_IMPORT_RE = re.compile(r"^\s*@import\s+([A-Za-z_][A-Za-z0-9_]*)")


def strip_swift_comments_and_strings(source: str) -> str:
    """Replaces comments and string literals with spaces while preserving line breaks."""
    out: list[str] = []
    n = len(source)
    i = 0

    while i < n:
        ch = source[i]

        # Single-line comment
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            continue

        # Nestable block comment
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            i += 2
            out.append(" ")
            while i < n and depth > 0:
                if source[i] == "\n":
                    out.append("\n")
                    i += 1
                elif source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            continue

        # Raw / multiline / standard string literal
        if ch == "#" or ch == '"':
            hash_count = 0
            j = i
            while j < n and source[j] == "#":
                hash_count += 1
                j += 1
            if j < n and source[j] == '"':
                is_multiline = source[j : j + 3] == '"""'
                quote_len = 3 if is_multiline else 1
                j += quote_len
                out.append(" ")
                while j < n:
                    if source[j] == "\\" and (
                        hash_count == 0 or source[j + 1 : j + 1 + hash_count] == "#" * hash_count
                    ):
                        esc_idx = j + 1 + hash_count
                        if esc_idx < n:
                            if source[esc_idx] == "\n":
                                out.append("\n")
                            j = esc_idx + 1
                            continue
                    if (
                        source[j : j + quote_len] == '"' * quote_len
                        and source[j + quote_len : j + quote_len + hash_count] == "#" * hash_count
                    ):
                        j += quote_len + hash_count
                        break
                    if source[j] == "\n":
                        out.append("\n")
                    j += 1
                i = j
                continue

        out.append(ch)
        i += 1

    return "".join(out)


def strip_c_comments(source: str) -> str:
    """Replaces C/ObjC comments with spaces while preserving line breaks."""
    out: list[str] = []
    n = len(source)
    i = 0

    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            i += 2
            out.append(" ")
            while i < n:
                if source[i] == "\n":
                    out.append("\n")
                    i += 1
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    i += 2
                    break
                else:
                    i += 1
            continue
        out.append(ch)
        i += 1

    return "".join(out)


def extract_imported_modules(file_path: str) -> list[tuple[int, str]]:
    path = Path(file_path)
    with path.open(encoding="utf-8") as fh:
        content = fh.read()

    ext = path.suffix.lower()
    found: list[tuple[int, str]] = []

    if ext == ".swift":
        cleaned = strip_swift_comments_and_strings(content)
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for stmt in line.split(";"):
                match = SWIFT_IMPORT_RE.match(stmt)
                if match:
                    found.append((lineno, match.group(1)))
    elif ext in (".c", ".h", ".m", ".mm"):
        cleaned = strip_c_comments(content)
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            found.extend(
                (lineno, match.group(1)) for match in (C_INCLUDE_RE.match(line), OBJC_AT_IMPORT_RE.match(line)) if match
            )

    return found


def check_forbidden_imports(root_dir: str) -> list[str]:
    violations: list[str] = []

    for rule in IMPORT_RULES:
        abs_dir = Path(root_dir) / rule.rel_dir
        if not abs_dir.is_dir():
            continue

        for dirpath, dirnames, filenames in os.walk(abs_dir):
            dirnames.sort()
            for filename in sorted(filenames):
                ext = Path(filename).suffix.lower()
                if ext not in (".swift", ".c", ".h", ".m", ".mm"):
                    continue
                abs_file = str(Path(dirpath) / filename)
                rel_file = os.path.relpath(abs_file, root_dir).replace(os.sep, "/")
                for lineno, module in extract_imported_modules(abs_file):
                    if module in rule.forbidden_frameworks:
                        violations.append(
                            f"[import] {rel_file}:{lineno}: Forbidden framework import `{module}` detected "
                            f"(scope: `{rule.rel_dir}`, reason: {rule.reason})"
                        )

    return violations


# ---------------------------------------------------------------------------
# 3. Documentation 2-axis budget checks (max lines + max prose chars)
# ---------------------------------------------------------------------------

FENCE_OPEN_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")


def _is_closing_fence(line: str, fence_char: str, fence_len: int) -> bool:
    stripped = line.rstrip("\r\n")
    indent_removed = stripped.lstrip(" ")
    if len(stripped) - len(indent_removed) > 3:
        return False
    count = 0
    while count < len(indent_removed) and indent_removed[count] == fence_char:
        count += 1
    return count >= fence_len and indent_removed[count:].strip(" \t") == ""


def strip_non_prose_for_char_budget(content: str) -> str:
    """Exclude HTML comments (outside code fences) and Mermaid fenced blocks from char counts."""
    out: list[str] = []
    fence_char: str | None = None
    fence_len = 0
    in_mermaid = False
    in_html_comment = False

    for line in content.splitlines(keepends=True):
        if fence_char is not None:
            is_close = _is_closing_fence(line, fence_char, fence_len)
            if not in_mermaid:
                out.append(line)
            if is_close:
                fence_char = None
                fence_len = 0
                in_mermaid = False
            continue

        if not in_html_comment:
            fence_match = FENCE_OPEN_RE.match(line.rstrip("\r\n"))
            if fence_match:
                marker = fence_match.group(1)
                info = fence_match.group(2)
                if marker[0] != "`" or "`" not in info:
                    tokens = info.strip().split()
                    fence_char = marker[0]
                    fence_len = len(marker)
                    in_mermaid = bool(tokens) and tokens[0].lower() == "mermaid"
                    if not in_mermaid:
                        out.append(line)
                    continue

        pos = 0
        line_len = len(line)
        while pos < line_len:
            if in_html_comment:
                end_idx = line.find("-->", pos)
                if end_idx == -1:
                    break
                pos = end_idx + 3
                in_html_comment = False
                continue

            start_idx = line.find("<!--", pos)
            if start_idx == -1:
                out.append(line[pos:])
                break
            if start_idx > pos:
                out.append(line[pos:start_idx])
            pos = start_idx + 4
            in_html_comment = True

    return "".join(out)


def check_doc_budgets(root_dir: str) -> tuple[list[str], list[str]]:
    violations: list[str] = []
    summaries: list[str] = []

    for budget in DOC_BUDGETS:
        abs_path = Path(root_dir) / budget.rel_path
        if not abs_path.is_file():
            if budget.required:
                violations.append(f"[doc-budget] Required document not found: `{budget.rel_path}`")
            else:
                summaries.append(f"{budget.rel_path}: skipped (not found)")
            continue

        with abs_path.open(encoding="utf-8", newline=None) as fh:
            content = fh.read()

        line_count = len(content.splitlines())
        char_count = len(strip_non_prose_for_char_budget(content))
        summaries.append(
            f"{budget.rel_path}: {line_count}/{budget.max_lines} lines, {char_count}/{budget.max_chars} chars"
        )

        exceeded: list[str] = []
        if line_count > budget.max_lines:
            exceeded.append(f"lines {line_count} > max {budget.max_lines} (+{line_count - budget.max_lines})")
        if char_count > budget.max_chars:
            exceeded.append(f"chars {char_count} > max {budget.max_chars} (+{char_count - budget.max_chars})")

        if exceeded:
            violations.append(
                f"[doc-budget] `{budget.rel_path}` exceeds 2-axis budget: "
                + " / ".join(exceeded)
                + " (replace rather than append to keep it concise)"
            )

    return violations, summaries


# ---------------------------------------------------------------------------
# CLI & main entrypoint
# ---------------------------------------------------------------------------


def main(*, environ: Mapping[str, str] | None = None) -> int:
    default_root = resolve_repo_root(Path(__file__))
    raw_root = usage_path("root", default=default_root, environ=environ) or default_root

    root_path = raw_root.resolve()
    if not root_path.is_dir():
        print(
            f"Error: Target root directory does not exist: {raw_root}",
            file=sys.stderr,
        )
        return 1
    root_dir = str(root_path)

    use_dump_package = usage_bool("dump_package", environ=environ)
    all_violations: list[str] = []
    target_count = 0

    try:
        parsed_targets = parse_targets_dump_package(root_dir) if use_dump_package else parse_targets_static(root_dir)
        dep_violations, target_count = check_target_dependencies(root_dir, parsed_targets)
        all_violations.extend(dep_violations)
    except PackageParseError as exc:
        all_violations.append(f"[dependency] Failed to parse Package.swift: {exc}")

    all_violations.extend(check_forbidden_imports(root_dir))

    doc_violations, doc_summaries = check_doc_budgets(root_dir)
    all_violations.extend(doc_violations)

    if all_violations:
        print(
            f"Error: Architecture checks found {len(all_violations)} violation(s):",
            file=sys.stderr,
        )
        for violation in all_violations:
            print(f"  - {violation}", file=sys.stderr)
        return 1

    mode_label = "dump-package" if use_dump_package else "static"
    docs_label = "; ".join(doc_summaries)
    print(f"OK: architecture checks passed (manifest: {mode_label}, targets: {target_count}, docs: {docs_label})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
