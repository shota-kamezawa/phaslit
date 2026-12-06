#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET_ROOT="${ROOT_DIR}"
USE_DUMP_PACKAGE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --root)
            if [[ $# -lt 2 ]]; then
                echo "Error: --root requires a directory path." >&2
                exit 2
            fi
            TARGET_ROOT="$2"
            shift 2
            ;;
        --dump-package)
            USE_DUMP_PACKAGE=1
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/check-architecture.sh [--root <dir>] [--dump-package]

Lightweight architecture checks for Phaslit (zero external dependencies):
  1. Target layout & dependency matrix check against Package.swift.
  2. Layer-specific forbidden framework import check under Sources/.
  3. Documentation 2-axis budget check (max lines + max total characters):
     - AGENTS.md: max 80 lines / 3,500 chars (required)
     - docs/architecture.md: max 200 lines / 8,000 chars (checked when present)

Options:
  --root <dir>     Inspect the specified repository root instead of the default workspace.
  --dump-package   Resolve targets via `swift package dump-package` instead of the built-in static parser.
  -h, --help       Show this help message.
EOF
            exit 0
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            echo "Usage: $0 [--root <dir>] [--dump-package]" >&2
            exit 2
            ;;
    esac
done

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required to run architecture checks." >&2
    exit 1
fi

if [[ ! -d "${TARGET_ROOT}" ]]; then
    echo "Error: Target root directory does not exist: ${TARGET_ROOT}" >&2
    exit 1
fi

python3 - "${TARGET_ROOT}" "${USE_DUMP_PACKAGE}" <<'PY'
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass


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
    # Audio Layer
    "PhaslitCoreAudioHAL": TargetSpec(
        layer="Audio",
        role="audio_hal",
        path="Sources/Audio/PhaslitCoreAudioHAL",
        allowed_deps=frozenset({"CPhaslitAtomics"}),
    ),
    "PhaslitLiveCapture": TargetSpec(
        layer="Audio",
        role="audio_slice",
        path="Sources/Audio/PhaslitLiveCapture",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitDSP", "PhaslitCoreAudioHAL"}),
    ),
    "PhaslitFilePlayback": TargetSpec(
        layer="Audio",
        role="audio_slice",
        path="Sources/Audio/PhaslitFilePlayback",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitDSP", "PhaslitCoreAudioHAL"}),
    ),
    "PhaslitInputMonitor": TargetSpec(
        layer="Audio",
        role="audio_slice",
        path="Sources/Audio/PhaslitInputMonitor",
        allowed_deps=frozenset({"CPhaslitAtomics", "PhaslitDSP", "PhaslitCoreAudioHAL"}),
    ),
    # Application Layer
    "PhaslitApplication": TargetSpec(
        layer="Application",
        role="application",
        path="Sources/Application/PhaslitApplication",
        allowed_deps=frozenset(
            {
                "PhaslitDSP",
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
        allowed_deps=frozenset({"PhaslitApplication", "PhaslitDSP"}),
    ),
    "PhaslitBenchmark": TargetSpec(
        layer="Presentation",
        role="presentation",
        path="Sources/Presentation/PhaslitBenchmark",
        allowed_deps=frozenset({"PhaslitDSP"}),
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
        reason="Core 層では UI フレームワークの import を禁止しています",
    ),
    ImportRule(
        rel_dir="Sources/Audio",
        forbidden_frameworks=frozenset({"SwiftUI", "AppKit"}),
        reason="Audio 層では UI フレームワークの import を禁止しています",
    ),
    ImportRule(
        rel_dir="Sources/Core/PhaslitDSP",
        forbidden_frameworks=frozenset(
            {"CoreAudio", "AVFAudio", "AudioToolbox", "AVFoundation"}
        ),
        reason="PhaslitDSP ではプラットフォーム音声フレームワークの import を禁止しています",
    ),
)


@dataclass(frozen=True)
class DocBudget:
    rel_path: str
    max_lines: int
    max_chars: int
    required: bool


DOC_BUDGETS: tuple[DocBudget, ...] = (
    DocBudget(rel_path="AGENTS.md", max_lines=80, max_chars=3500, required=True),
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
                        hash_count == 0
                        or source[j + 1 : j + 1 + hash_count] == "#" * hash_count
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
                        and source[j + quote_len : j + quote_len + hash_count]
                        == "#" * hash_count
                    ):
                        j += quote_len + hash_count
                        closed = True
                        break
                    if source[j] == "\n":
                        line += 1
                    chars.append(source[j])
                    j += 1
                if not closed:
                    raise PackageParseError(
                        f"Unclosed string literal at line {start_line} in Package.swift"
                    )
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


def find_matching_delim(
    tokens: list[Token], start_idx: int, open_ch: str, close_ch: str
) -> int:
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
    raise PackageParseError(
        f"Unmatched '{open_ch}' starting at line {tokens[start_idx].line} in Package.swift"
    )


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
        if (
            len(item) >= 3
            and item[0].kind == "IDENT"
            and item[1].kind == "PUNCT"
            and item[1].value == ":"
        ):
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
    raise PackageParseError(
        f"Unsupported target dependency expression at Package.swift:{line}: {rendered}"
    )


def parse_targets_static(root_dir: str) -> list[ParsedTarget]:
    manifest_path = os.path.join(root_dir, "Package.swift")
    if not os.path.isfile(manifest_path):
        raise PackageParseError(f"Package.swift not found: {manifest_path}")

    with open(manifest_path, "r", encoding="utf-8") as fh:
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
            raise PackageParseError(
                f"Unsupported target entry at Package.swift:{line}: {rendered}"
            )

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
            raise PackageParseError(
                f"Target `{target_name}` has a non-literal `path` in Package.swift"
            )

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
                raise PackageParseError(
                    f"Target `{target_name}` has a non-array `dependencies` in Package.swift"
                )
            for dep_entry in split_top_level_commas(deps_toks[1:-1]):
                deps.append(parse_dependency_entry(dep_entry))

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
        proc = subprocess.run(
            ["swift", "package", "--package-path", root_dir, "dump-package"],
            check=True,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise PackageParseError(f"Failed to invoke `swift package dump-package`: {exc}") from exc
    except subprocess.CalledProcessError as exc:
        stderr = (exc.stderr or "").strip()
        raise PackageParseError(
            f"`swift package dump-package` failed (exit={exc.returncode}): {stderr}"
        ) from exc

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
                raise PackageParseError(
                    f"Unsupported dependency entry in dump-package JSON for `{name}`: {dep!r}"
                )
            if "byName" in dep and dep["byName"]:
                deps.append(str(dep["byName"][0]))
            elif "target" in dep and dep["target"]:
                deps.append(str(dep["target"][0]))
            elif "product" in dep and len(dep["product"]) >= 2:
                deps.append(f"product:{dep['product'][1]}/{dep['product'][0]}")
            else:
                raise PackageParseError(
                    f"Unsupported dependency format in dump-package JSON for `{name}`: {dep!r}"
                )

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
        return "自己依存は許可されていません"

    src_spec = TARGET_SPECS[src]
    dst_spec = TARGET_SPECS.get(dst)
    if dst_spec is None:
        return "許可マトリクス外の依存（未登録ターゲットまたは外部パッケージ）"

    src_rank = LAYER_RANK[src_spec.layer]
    dst_rank = LAYER_RANK[dst_spec.layer]

    if src_rank < dst_rank:
        return (
            f"下位レイヤーから上位レイヤーへの逆依存 "
            f"({src_spec.layer} -> {dst_spec.layer})"
        )
    if src_spec.role == "audio_slice" and dst_spec.role == "audio_slice":
        return "Audio 機能スライス間の横参照は禁止されています"
    if src_spec.role == "audio_hal" and dst_spec.role == "audio_slice":
        return "Audio 共通 HAL から Audio 機能スライスへの逆依存は禁止されています"
    if src_spec.layer == "Presentation" and (
        dst_spec.layer == "Audio" or dst == "CPhaslitAtomics"
    ):
        return "Presentation 層から Audio 層 / CPhaslitAtomics への直依存は禁止されています"
    if src_spec.layer == "Application" and dst == "CPhaslitAtomics":
        return "Application 層から CPhaslitAtomics への直依存は禁止されています"
    return "許可マトリクス外の依存"


def check_target_dependencies(
    root_dir: str, parsed_targets: list[ParsedTarget]
) -> tuple[list[str], int]:
    violations: list[str] = []
    seen_names: set[str] = set()
    non_test_targets: dict[str, ParsedTarget] = {}

    for target in parsed_targets:
        if target.name in seen_names:
            violations.append(
                f"[dependency] Package.swift に重複ターゲット `{target.name}` が定義されています"
            )
            continue
        seen_names.add(target.name)

        if target.kind == "testTarget":
            continue
        non_test_targets[target.name] = target

    if not non_test_targets:
        violations.append("[dependency] Package.swift に非テストターゲットが見つかりません")
        return violations, 0

    for name, target in non_test_targets.items():
        spec = TARGET_SPECS.get(name)
        if spec is None:
            violations.append(
                f"[dependency] 未登録の本番ターゲット `{name}` (path: `{target.path}`) が検出されました。"
                "新ターゲットを追加する場合は scripts/check-architecture.sh の許可マトリクスを更新してください"
            )
            continue

        if target.path != spec.path:
            violations.append(
                f"[dependency] ターゲット `{name}` の path が規約と一致しません "
                f"(actual: `{target.path}`, expected: `{spec.path}`)"
            )

        abs_target_dir = os.path.join(root_dir, target.path)
        if not os.path.isdir(abs_target_dir):
            violations.append(
                f"[dependency] ターゲット `{name}` のソースディレクトリが存在しません: `{target.path}`"
            )

        for dep in target.dependencies:
            if dep not in spec.allowed_deps:
                reason = classify_dependency_violation(name, dep)
                allowed_list = ", ".join(sorted(spec.allowed_deps)) or "(none)"
                violations.append(
                    f"[dependency] `{name}` -> `{dep}`: {reason} "
                    f"(許可依存: {allowed_list})"
                )

    # Verify filesystem layout under Sources/ matches Sources/<Layer>/<Target>
    sources_dir = os.path.join(root_dir, "Sources")
    if os.path.isdir(sources_dir):
        registered_paths = {t.path for t in non_test_targets.values()}
        for layer_entry in sorted(os.listdir(sources_dir)):
            if layer_entry.startswith("."):
                continue
            layer_path = os.path.join(sources_dir, layer_entry)
            if not os.path.isdir(layer_path):
                violations.append(
                    f"[dependency] Sources/ 直下に不正なファイルがあります: `Sources/{layer_entry}` "
                    "(Sources/<Layer>/<Target> 構成を維持してください)"
                )
                continue
            if layer_entry not in LAYER_RANK:
                violations.append(
                    f"[dependency] Sources/ 配下に未定義のレイヤーディレクトリがあります: `Sources/{layer_entry}` "
                    f"(許可レイヤー: {', '.join(LAYER_RANK.keys())})"
                )
                continue
            for target_entry in sorted(os.listdir(layer_path)):
                if target_entry.startswith("."):
                    continue
                rel_target_path = f"Sources/{layer_entry}/{target_entry}"
                abs_entry = os.path.join(layer_path, target_entry)
                if not os.path.isdir(abs_entry):
                    violations.append(
                        f"[dependency] レイヤー直下に不正なファイルがあります: `{rel_target_path}`"
                    )
                    continue
                if rel_target_path not in registered_paths:
                    violations.append(
                        f"[dependency] Package.swift に未登録のディレクトリが Sources/ 配下にあります: `{rel_target_path}`"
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

C_INCLUDE_RE = re.compile(
    r'^\s*#\s*(?:include|import)\s*[<"]([A-Za-z_][A-Za-z0-9_]*)[/.>"]'
)
OBJC_AT_IMPORT_RE = re.compile(
    r"^\s*@import\s+([A-Za-z_][A-Za-z0-9_]*)"
)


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
                        hash_count == 0
                        or source[j + 1 : j + 1 + hash_count] == "#" * hash_count
                    ):
                        esc_idx = j + 1 + hash_count
                        if esc_idx < n:
                            if source[esc_idx] == "\n":
                                out.append("\n")
                            j = esc_idx + 1
                            continue
                    if (
                        source[j : j + quote_len] == '"' * quote_len
                        and source[j + quote_len : j + quote_len + hash_count]
                        == "#" * hash_count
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
    with open(file_path, "r", encoding="utf-8") as fh:
        content = fh.read()

    ext = os.path.splitext(file_path)[1].lower()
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
            for match in (C_INCLUDE_RE.match(line), OBJC_AT_IMPORT_RE.match(line)):
                if match:
                    found.append((lineno, match.group(1)))

    return found


def check_forbidden_imports(root_dir: str) -> list[str]:
    violations: list[str] = []

    for rule in IMPORT_RULES:
        abs_dir = os.path.join(root_dir, rule.rel_dir)
        if not os.path.isdir(abs_dir):
            continue

        for dirpath, dirnames, filenames in os.walk(abs_dir):
            dirnames.sort()
            for filename in sorted(filenames):
                ext = os.path.splitext(filename)[1].lower()
                if ext not in (".swift", ".c", ".h", ".m", ".mm"):
                    continue
                abs_file = os.path.join(dirpath, filename)
                rel_file = os.path.relpath(abs_file, root_dir).replace(os.sep, "/")
                for lineno, module in extract_imported_modules(abs_file):
                    if module in rule.forbidden_frameworks:
                        violations.append(
                            f"[import] {rel_file}:{lineno}: 禁止されたフレームワーク `{module}` の import を検出 "
                            f"(対象: `{rule.rel_dir}`, 理由: {rule.reason})"
                        )

    return violations


# ---------------------------------------------------------------------------
# 3. Documentation 2-axis budget checks (max lines + max total chars)
# ---------------------------------------------------------------------------


def check_doc_budgets(root_dir: str) -> tuple[list[str], list[str]]:
    violations: list[str] = []
    summaries: list[str] = []

    for budget in DOC_BUDGETS:
        abs_path = os.path.join(root_dir, budget.rel_path)
        if not os.path.isfile(abs_path):
            if budget.required:
                violations.append(
                    f"[doc-budget] 必須ドキュメントが見つかりません: `{budget.rel_path}`"
                )
            else:
                summaries.append(f"{budget.rel_path}: skipped (not found)")
            continue

        with open(abs_path, "r", encoding="utf-8", newline=None) as fh:
            content = fh.read()

        line_count = len(content.splitlines())
        char_count = len(content)
        summaries.append(
            f"{budget.rel_path}: {line_count}/{budget.max_lines} lines, "
            f"{char_count}/{budget.max_chars} chars"
        )

        exceeded: list[str] = []
        if line_count > budget.max_lines:
            exceeded.append(
                f"行数 {line_count} > 上限 {budget.max_lines} (+{line_count - budget.max_lines})"
            )
        if char_count > budget.max_chars:
            exceeded.append(
                f"文字数 {char_count} > 上限 {budget.max_chars} (+{char_count - budget.max_chars})"
            )

        if exceeded:
            violations.append(
                f"[doc-budget] `{budget.rel_path}` が 2 軸バジェットを超過しています: "
                + " / ".join(exceeded)
                + "（追記ではなく置換により簡潔に保ってください）"
            )

    return violations, summaries


# ---------------------------------------------------------------------------
# Main entrypoint
# ---------------------------------------------------------------------------


def main() -> int:
    root_dir = os.path.abspath(sys.argv[1])
    use_dump_package = sys.argv[2] == "1"

    all_violations: list[str] = []
    target_count = 0

    try:
        parsed_targets = (
            parse_targets_dump_package(root_dir)
            if use_dump_package
            else parse_targets_static(root_dir)
        )
        dep_violations, target_count = check_target_dependencies(root_dir, parsed_targets)
        all_violations.extend(dep_violations)
    except PackageParseError as exc:
        all_violations.append(f"[dependency] Package.swift の解析に失敗しました: {exc}")

    all_violations.extend(check_forbidden_imports(root_dir))

    doc_violations, doc_summaries = check_doc_budgets(root_dir)
    all_violations.extend(doc_violations)

    if all_violations:
        print(
            f"Error: アーキテクチャ検査で {len(all_violations)} 件の違反が検出されました:",
            file=sys.stderr,
        )
        for violation in all_violations:
            print(f"  - {violation}", file=sys.stderr)
        return 1

    mode_label = "dump-package" if use_dump_package else "static"
    docs_label = "; ".join(doc_summaries)
    print(
        f"OK: architecture checks passed (manifest: {mode_label}, targets: {target_count}, docs: {docs_label})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
