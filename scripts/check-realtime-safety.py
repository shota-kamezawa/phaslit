#!/usr/bin/env python3
"""Static machine-code and symbol call-graph checker for real-time audio threads."""

from __future__ import annotations

import re
import subprocess
import sys
from collections import deque
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

PRODUCT_NAME = "PhaslitApp"
VALID_CONFIGURATIONS: frozenset[str] = frozenset({"release", "debug"})

USAGE_TEXT = """\
Usage: python3 scripts/check-realtime-safety.py [options]

Inspects disassembly and symbols of the built PhaslitApp Mach-O binary using
macOS standard tools (otool -tV / swift demangle) to verify that direct call
graphs from real-time audio thread entrypoints and concrete DSP processors
contain no heap allocation, Swift ARC, Objective-C messaging, locking, or I/O
calls, and no unallowlisted external symbols.

Options:
  --binary PATH               Analyze an existing Mach-O binary (skips swift build).
  --configuration CONFIG      Build configuration: release (default) or debug.
  --no-build                  Skip swift build and resolve the existing binary via --show-bin-path.
  -v, --verbose               Print resolved root symbols and allowlisted external boundaries.
  -h, --help                  Show this help message.
"""

FUNC_HEADER_RE = re.compile(r"^(?:[A-Za-z0-9_$.+-]+|[-+]\[[^\]]+\]):$")
INST_RE = re.compile(r"^([0-9a-fA-F]+)\s+([a-z0-9_.]+)(?:\s+(.*))?$")
STUB_RE = re.compile(r";\s*symbol stub for:\s*(.+?)\s*$")
HEX_ADDR_RE = re.compile(r"^0x[0-9a-fA-F]+$")

DIRECT_BRANCH_MNEMONICS: frozenset[str] = frozenset(
    {
        # ARM64 direct calls and branches (excludes indirect blr / br)
        "bl",
        "b",
        "cbz",
        "cbnz",
        "tbz",
        "tbnz",
        # x86_64 direct calls and branches
        "call",
        "callq",
        "jmp",
        "jmpq",
        "je",
        "jne",
        "jz",
        "jnz",
        "jg",
        "jge",
        "jl",
        "jle",
        "ja",
        "jae",
        "jb",
        "jbe",
        "jc",
        "jnc",
        "jo",
        "jno",
        "jp",
        "jpe",
        "jpo",
        "jnp",
        "js",
        "jns",
        "jcxz",
        "jecxz",
        "jrcxz",
    }
)


@dataclass(frozen=True)
class RootSpec:
    name: str
    required_substrings: tuple[str, ...]
    excluded_substrings: tuple[str, ...] = ("default argument ",)


@dataclass(frozen=True)
class CheckOptions:
    binary: Path | None = None
    configuration: str = "release"
    no_build: bool = False
    verbose: bool = False


@dataclass(frozen=True)
class DisassemblyGraph:
    call_graph: dict[str, set[str]]
    addr_to_symbol: dict[int, str]


@dataclass(frozen=True)
class Violation:
    root_name: str
    root_symbol: str
    category: str
    symbol: str
    demangled_symbol: str
    call_path: tuple[str, ...]


@dataclass(frozen=True)
class ResolvedRoot:
    name: str
    symbol: str
    demangled: str
    visited_count: int
    allowed_externals: tuple[str, ...]


@dataclass(frozen=True)
class AnalysisResult:
    resolved_roots: tuple[ResolvedRoot, ...]
    missing_roots: tuple[str, ...]
    violations: tuple[Violation, ...]


class RealtimeSafetyError(Exception):
    pass


REQUIRED_ROOT_SPECS: tuple[RootSpec, ...] = (
    RootSpec(
        name="passthroughIOProc",
        required_substrings=("PhaslitLiveCapture.passthroughIOProc", "closure #1"),
    ),
    RootSpec(
        name="pitchShiftRenderInputCallback",
        required_substrings=("PhaslitLiveCapture.pitchShiftRenderInputCallback", "closure #1"),
    ),
    RootSpec(
        name="SpatialIsolationAudioUnit.internalRenderBlock",
        required_substrings=(
            "PhaslitFilePlayback.SpatialIsolationAudioUnit.internalRenderBlock.getter",
            "closure #1",
        ),
    ),
    RootSpec(
        name="inputMonitorIOProc",
        required_substrings=("PhaslitInputMonitor.inputMonitorIOProc", "closure #1"),
    ),
    RootSpec(
        name="AudioBufferRouter.routeWithPipeline",
        required_substrings=("PhaslitLiveCapture.AudioBufferRouter.routeWithPipeline(",),
    ),
    RootSpec(
        name="AudioBufferRouter.routePassthrough",
        required_substrings=("PhaslitLiveCapture.AudioBufferRouter.routePassthrough(",),
    ),
    RootSpec(
        name="LivePipelineSwapBox.pollSwap",
        required_substrings=("PhaslitLiveCapture.LivePipelineSwapBox.pollSwap(",),
    ),
    RootSpec(
        name="LivePipelineDeclickState.apply",
        required_substrings=("PhaslitLiveCapture.LivePipelineDeclickState.apply(",),
    ),
    RootSpec(
        name="LiveHandoffMuteState.apply",
        required_substrings=("PhaslitLiveCapture.LiveHandoffMuteState.apply(",),
    ),
    RootSpec(
        name="StereoSTFTPipeline.process",
        required_substrings=("PhaslitDSP.StereoSTFTPipeline.process(",),
    ),
    RootSpec(
        name="StereoSTFTPipeline.reset",
        required_substrings=("PhaslitDSP.StereoSTFTPipeline.reset()",),
    ),
    RootSpec(
        name="RealtimePitchShiftStage.process",
        required_substrings=("PhaslitLiveCapture.RealtimePitchShiftStage.process(",),
    ),
    RootSpec(
        name="InputMonitorBufferRouter.route",
        required_substrings=("PhaslitInputMonitor.InputMonitorBufferRouter.route(",),
    ),
    RootSpec(
        name="SpatialIsolationProcessor.processSpectrum",
        required_substrings=("PhaslitDSP.SpatialIsolationProcessor.processSpectrum(",),
    ),
    RootSpec(
        name="SpatialIsolationProcessor.reset",
        required_substrings=("PhaslitDSP.SpatialIsolationProcessor.reset()",),
    ),
    RootSpec(
        name="PassthroughSpectralProcessor.processSpectrum",
        required_substrings=("PhaslitDSP.PassthroughSpectralProcessor.processSpectrum(",),
    ),
    RootSpec(
        name="SpatialSpectrumAnalyzer.analyze",
        required_substrings=("PhaslitDSP.SpatialSpectrumAnalyzer.analyze(",),
    ),
    RootSpec(
        name="SpatialSpectrumAnalyzer.reset",
        required_substrings=("PhaslitDSP.SpatialSpectrumAnalyzer.reset()",),
    ),
    RootSpec(
        name="SpatialSpectrumBuffer.writeRealtime",
        required_substrings=("PhaslitDSP.SpatialSpectrumBuffer.writeRealtime(",),
    ),
    RootSpec(
        name="StereoClipProtector.process",
        required_substrings=("PhaslitDSP.StereoClipProtector.process(",),
    ),
)

FORBIDDEN_EXACT_BY_CATEGORY: tuple[tuple[str, frozenset[str]], ...] = (
    (
        "allocation",
        frozenset(
            {
                "malloc",
                "calloc",
                "realloc",
                "reallocf",
                "valloc",
                "free",
                "aligned_alloc",
                "posix_memalign",
                "_Block_copy",
                "_Block_release",
                "_Znwm",
                "_Znam",
                "_ZdlPv",
                "_ZdaPv",
            }
        ),
    ),
    (
        "arc",
        frozenset(
            {
                "swift_tryRetain",
                "objc_release",
                "objc_storeStrong",
                "objc_destroyWeak",
                "objc_loadWeakRetained",
                "objc_storeWeak",
                "CFRetain",
                "CFRelease",
                "CFAutorelease",
            }
        ),
    ),
    (
        "objc",
        frozenset(
            {
                "objc_msgSend",
                "objc_msgSendSuper",
                "objc_msgSendSuper2",
                "objc_msgSend_stret",
                "objc_msgSend_fpret",
            }
        ),
    ),
    (
        "lock",
        frozenset(
            {
                "pthread_once",
                "swift_once",
                "sem_wait",
                "usleep",
                "nanosleep",
                "sleep",
            }
        ),
    ),
    (
        "io",
        frozenset(
            {
                "printf",
                "fprintf",
                "sprintf",
                "snprintf",
                "vprintf",
                "vfprintf",
                "puts",
                "fputs",
                "fwrite",
                "fread",
                "fopen",
                "fclose",
                "open",
                "close",
                "read",
                "write",
                "NSLog",
                "_os_log_impl",
                "_os_log_error_impl",
                "_os_log_fault_impl",
                "os_log_type_enabled",
            }
        ),
    ),
)

FORBIDDEN_PREFIXES_BY_CATEGORY: tuple[tuple[str, tuple[str, ...]], ...] = (
    (
        "allocation",
        (
            "malloc_zone_",
            "swift_alloc",
            "swift_slowAlloc",
            "swift_slowDealloc",
            "swift_dealloc",
            "CFAllocator",
        ),
    ),
    (
        "arc",
        (
            "swift_retain",
            "swift_release",
            "swift_unownedRetain",
            "swift_unownedRelease",
            "swift_weak",
            "swift_bridgeObjectRetain",
            "swift_bridgeObjectRelease",
            "swift_unknownObjectRetain",
            "swift_unknownObjectRelease",
            "swift_unknownObjectUnowned",
            "swift_unknownObjectWeak",
            "objc_retain",
            "objc_autorelease",
            "objc_alloc",
        ),
    ),
    (
        "objc",
        (
            "objc_msgSend$",
            "objc_sync_",
        ),
    ),
    (
        "lock",
        (
            "os_unfair_lock_",
            "pthread_mutex_",
            "pthread_rwlock_",
            "pthread_cond_",
            "dispatch_sync",
            "dispatch_async",
            "dispatch_barrier_",
            "dispatch_after",
            "dispatch_once",
            "dispatch_semaphore_",
            "dispatch_group_",
            "swift_task_",
            "swift_continuation_",
            "swift_asyncLet_",
            "OSSpinLock",
        ),
    ),
)

ALLOWED_EXTERNAL_EXACT: frozenset[str] = frozenset(
    {
        # Core Audio / AudioToolbox real-time C API boundaries
        "AudioUnitRender",
        "AudioUnitReset",
        "AudioUnitSetParameter",
        # Standard C memory routines
        "memcpy",
        "memmove",
        "memset",
        "bzero",
        "memcmp",
        "_platform_memcpy",
        "_platform_memmove",
        "_platform_memset",
        "_platform_bzero",
        # Standard math routines
        "sin",
        "sinf",
        "cos",
        "cosf",
        "tan",
        "tanf",
        "atan",
        "atanf",
        "atan2",
        "atan2f",
        "exp",
        "expf",
        "exp2",
        "exp2f",
        "__exp10",
        "__exp10f",
        "log",
        "logf",
        "log2",
        "log2f",
        "log10",
        "log10f",
        "pow",
        "powf",
        "sqrt",
        "sqrtf",
        "fabs",
        "fabsf",
        "floor",
        "floorf",
        "ceil",
        "ceilf",
        "round",
        "roundf",
        "fmod",
        "fmodf",
        "hypot",
        "hypotf",
        "ldexp",
        "ldexpf",
        "frexp",
        "frexpf",
        "trunc",
        "truncf",
        "fma",
        "fmaf",
        "__sincos_stret",
        "__sincosf_stret",
        # Compiler guards and traps
        "__stack_chk_fail",
        "abort",
        "__assert_rtn",
        # Wait-free Swift class metadata read used for existential dispatch
        "swift_getObjectType",
    }
)

ALLOWED_EXTERNAL_PREFIXES: tuple[str, ...] = ("vDSP_",)

ALLOWED_EXTERNAL_DEMANGLED_PREFIXES: tuple[str, ...] = (
    "CoreAudio.UnsafeMutableAudioBufferListPointer.init(",
    "CoreAudio.UnsafeMutableAudioBufferListPointer.count.getter",
    "CoreAudio.UnsafeMutableAudioBufferListPointer.subscript.",
    "type metadata accessor for CoreAudio.UnsafeMutableAudioBufferListPointer",
)


def parse_args(argv: Sequence[str]) -> CheckOptions:
    binary: Path | None = None
    configuration = "release"
    no_build = False
    verbose = False

    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        if arg in ("-v", "--verbose"):
            verbose = True
            idx += 1
            continue
        if arg == "--no-build":
            no_build = True
            idx += 1
            continue
        if arg == "--binary":
            if idx + 1 >= len(argv):
                print("Error: --binary requires a path argument.", file=sys.stderr)
                raise SystemExit(2)
            binary = Path(argv[idx + 1])
            idx += 2
            continue
        if arg.startswith("--binary="):
            value = arg[len("--binary=") :]
            if not value:
                print("Error: --binary requires a non-empty path argument.", file=sys.stderr)
                raise SystemExit(2)
            binary = Path(value)
            idx += 1
            continue
        if arg == "--configuration":
            if idx + 1 >= len(argv):
                print("Error: --configuration requires release or debug.", file=sys.stderr)
                raise SystemExit(2)
            configuration = argv[idx + 1]
            idx += 2
            continue
        if arg.startswith("--configuration="):
            configuration = arg[len("--configuration=") :]
            idx += 1
            continue
        print(f"Error: Unknown argument: {arg}", file=sys.stderr)
        print("Run with --help for usage.", file=sys.stderr)
        raise SystemExit(2)

    if configuration not in VALID_CONFIGURATIONS:
        print(
            f"Error: Invalid configuration '{configuration}'. Expected one of: release, debug.",
            file=sys.stderr,
        )
        raise SystemExit(2)

    return CheckOptions(
        binary=binary,
        configuration=configuration,
        no_build=no_build,
        verbose=verbose,
    )


def strip_one_leading_underscore(symbol: str) -> str:
    return symbol[1:] if symbol.startswith("_") else symbol


def _is_direct_branch_mnemonic(mnemonic: str) -> bool:
    return mnemonic in DIRECT_BRANCH_MNEMONICS or mnemonic.startswith("b.")


def _extract_branch_target(rest: str) -> str | None:
    if not rest:
        return None
    stub_match = STUB_RE.search(rest)
    if stub_match:
        target = stub_match.group(1).strip().strip('"')
        return target or None

    # Remove inline disassembly comment before reading the target operand.
    code_part = rest.split(";", 1)[0].strip()
    if not code_part:
        return None
    operand = code_part.split(",")[-1].strip().strip('"')
    if not operand or operand.startswith(("*", "%")):
        return None
    return operand


def parse_otool_disassembly(disasm_text: str) -> DisassemblyGraph:
    """Parse `otool -tV` output into a direct call/branch graph and entry-address table."""
    call_graph: dict[str, set[str]] = {}
    addr_to_symbol: dict[int, str] = {}
    raw_hex_edges: list[tuple[str, int]] = []
    current_func: str | None = None
    needs_entry_addr = False

    for raw_line in disasm_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.endswith(":") and "/" not in line and FUNC_HEADER_RE.match(line):
            current_func = line[:-1]
            call_graph.setdefault(current_func, set())
            needs_entry_addr = True
            continue
        if line.endswith("section"):
            current_func = None
            needs_entry_addr = False
            continue
        if current_func is None:
            continue

        inst_match = INST_RE.match(line)
        if not inst_match:
            continue

        addr_str, mnemonic, rest = inst_match.group(1), inst_match.group(2), (inst_match.group(3) or "").strip()
        if needs_entry_addr:
            addr_to_symbol[int(addr_str, 16)] = current_func
            needs_entry_addr = False

        if not _is_direct_branch_mnemonic(mnemonic):
            continue

        target = _extract_branch_target(rest)
        if target is None:
            continue
        if HEX_ADDR_RE.match(target):
            raw_hex_edges.append((current_func, int(target, 16)))
        else:
            call_graph[current_func].add(target)

    for caller, target_addr in raw_hex_edges:
        callee = addr_to_symbol.get(target_addr)
        if callee is not None and callee != caller:
            call_graph[caller].add(callee)

    return DisassemblyGraph(call_graph=call_graph, addr_to_symbol=addr_to_symbol)


def demangle_symbols(
    symbols: Sequence[str],
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> dict[str, str]:
    """Demangle Mach-O symbols in batch using `swift demangle`."""
    unique_syms = sorted(set(symbols))
    if not unique_syms:
        return {}

    demangle_input = "\n".join(strip_one_leading_underscore(sym) for sym in unique_syms)
    try:
        proc = runner(
            ["swift", "demangle"],
            input=demangle_input,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise RealtimeSafetyError(f"Failed to execute 'swift demangle': {exc}") from exc

    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise RealtimeSafetyError(f"'swift demangle' failed (exit={proc.returncode}): {detail}")

    lines = proc.stdout.splitlines()
    if len(lines) != len(unique_syms):
        raise RealtimeSafetyError(f"'swift demangle' returned {len(lines)} lines for {len(unique_syms)} input symbols.")
    return dict(zip(unique_syms, lines, strict=True))


def classify_forbidden_symbol(raw_symbol: str) -> str | None:
    """Return violation category if `raw_symbol` is forbidden on real-time audio threads."""
    norm = strip_one_leading_underscore(raw_symbol)
    for category, exact_set in FORBIDDEN_EXACT_BY_CATEGORY:
        if norm in exact_set:
            return category
    for category, prefixes in FORBIDDEN_PREFIXES_BY_CATEGORY:
        if norm.startswith(prefixes):
            return category
    return None


def is_allowed_external_symbol(raw_symbol: str, demangled_symbol: str) -> bool:
    """Return True when an undefined external symbol is explicitly allowlisted."""
    norm = strip_one_leading_underscore(raw_symbol)
    if norm in ALLOWED_EXTERNAL_EXACT:
        return True
    if norm.startswith(ALLOWED_EXTERNAL_PREFIXES):
        return True
    return demangled_symbol.startswith(ALLOWED_EXTERNAL_DEMANGLED_PREFIXES)


def _matches_root_spec(demangled_name: str, spec: RootSpec) -> bool:
    if not all(sub in demangled_name for sub in spec.required_substrings):
        return False
    return not any(sub in demangled_name for sub in spec.excluded_substrings)


def _reconstruct_path(
    target: str,
    parent: Mapping[str, str | None],
    demangled_map: Mapping[str, str],
) -> tuple[str, ...]:
    path: list[str] = []
    cur: str | None = target
    while cur is not None:
        path.append(demangled_map.get(cur, cur))
        cur = parent[cur]
    path.reverse()
    return tuple(path)


def analyze_call_graph(
    graph: DisassemblyGraph,
    demangled_map: Mapping[str, str],
    root_specs: Sequence[RootSpec] = REQUIRED_ROOT_SPECS,
) -> AnalysisResult:
    """Resolve required roots and run deterministic BFS to detect forbidden or unallowlisted calls."""
    call_graph = graph.call_graph
    sorted_funcs = sorted(call_graph.keys())

    resolved_roots: list[ResolvedRoot] = []
    missing_roots: list[str] = []
    violations: list[Violation] = []

    for spec in root_specs:
        matched_symbols = [sym for sym in sorted_funcs if _matches_root_spec(demangled_map.get(sym, sym), spec)]
        if not matched_symbols:
            missing_roots.append(spec.name)
            continue

        for root_sym in matched_symbols:
            root_demangled = demangled_map.get(root_sym, root_sym)
            visited: set[str] = {root_sym}
            parent: dict[str, str | None] = {root_sym: None}
            queue: deque[str] = deque([root_sym])
            allowed_externals: set[str] = set()
            seen_violations: set[tuple[str, str]] = set()

            root_forbidden = classify_forbidden_symbol(root_sym)
            if root_forbidden is not None:
                seen_violations.add((root_forbidden, root_sym))
                violations.append(
                    Violation(
                        root_name=spec.name,
                        root_symbol=root_demangled,
                        category=root_forbidden,
                        symbol=root_sym,
                        demangled_symbol=root_demangled,
                        call_path=(root_demangled,),
                    )
                )

            while queue:
                current = queue.popleft()
                for callee in sorted(call_graph.get(current, ())):
                    if callee in visited:
                        continue
                    visited.add(callee)
                    parent[callee] = current
                    callee_demangled = demangled_map.get(callee, callee)

                    category = classify_forbidden_symbol(callee)
                    if category is not None:
                        key = (category, callee)
                        if key not in seen_violations:
                            seen_violations.add(key)
                            violations.append(
                                Violation(
                                    root_name=spec.name,
                                    root_symbol=root_demangled,
                                    category=category,
                                    symbol=callee,
                                    demangled_symbol=callee_demangled,
                                    call_path=_reconstruct_path(callee, parent, demangled_map),
                                )
                            )
                        continue

                    if callee in call_graph:
                        queue.append(callee)
                        continue

                    if is_allowed_external_symbol(callee, callee_demangled):
                        allowed_externals.add(callee_demangled)
                    else:
                        key = ("unallowed_external", callee)
                        if key not in seen_violations:
                            seen_violations.add(key)
                            violations.append(
                                Violation(
                                    root_name=spec.name,
                                    root_symbol=root_demangled,
                                    category="unallowed_external",
                                    symbol=callee,
                                    demangled_symbol=callee_demangled,
                                    call_path=_reconstruct_path(callee, parent, demangled_map),
                                )
                            )

            resolved_roots.append(
                ResolvedRoot(
                    name=spec.name,
                    symbol=root_sym,
                    demangled=root_demangled,
                    visited_count=len(visited),
                    allowed_externals=tuple(sorted(allowed_externals)),
                )
            )

    return AnalysisResult(
        resolved_roots=tuple(resolved_roots),
        missing_roots=tuple(missing_roots),
        violations=tuple(violations),
    )


def resolve_binary_path(
    options: CheckOptions,
    *,
    root_dir: Path,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> Path:
    """Return the Mach-O binary path to inspect, building `PhaslitApp` when requested."""
    if options.binary is not None:
        if not options.binary.is_file():
            raise RealtimeSafetyError(f"Binary not found at {options.binary}")
        return options.binary

    if not options.no_build:
        print(f"==> Building {PRODUCT_NAME} ({options.configuration})...")
        try:
            build_proc = runner(
                [
                    "swift",
                    "build",
                    "--package-path",
                    str(root_dir),
                    "-c",
                    options.configuration,
                    "--product",
                    PRODUCT_NAME,
                ]
            )
        except OSError as exc:
            raise RealtimeSafetyError(f"Failed to execute 'swift build': {exc}") from exc
        if build_proc.returncode != 0:
            raise RealtimeSafetyError(f"'swift build' failed (exit={build_proc.returncode}).")

    try:
        bin_path_proc = runner(
            [
                "swift",
                "build",
                "--package-path",
                str(root_dir),
                "-c",
                options.configuration,
                "--show-bin-path",
            ],
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise RealtimeSafetyError(f"Failed to execute 'swift build --show-bin-path': {exc}") from exc

    if bin_path_proc.returncode != 0:
        detail = (bin_path_proc.stderr or bin_path_proc.stdout).strip()
        raise RealtimeSafetyError(f"'swift build --show-bin-path' failed (exit={bin_path_proc.returncode}): {detail}")

    bin_dir = Path(bin_path_proc.stdout.strip())
    binary_path = bin_dir / PRODUCT_NAME
    if not binary_path.is_file():
        raise RealtimeSafetyError(f"Built executable not found at {binary_path}")
    return binary_path


def disassemble_binary(
    binary_path: Path,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> str:
    """Disassemble the __TEXT,__text section of `binary_path` using `otool -tV`."""
    try:
        proc = runner(
            ["otool", "-tV", str(binary_path)],
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise RealtimeSafetyError(f"Failed to execute 'otool': {exc}") from exc

    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise RealtimeSafetyError(f"'otool -tV' failed (exit={proc.returncode}): {detail}")
    return proc.stdout


def format_report(result: AnalysisResult, *, verbose: bool) -> tuple[list[str], list[str]]:
    """Build (stdout_lines, stderr_lines) for the analysis result."""
    out_lines: list[str] = []
    err_lines: list[str] = []

    if verbose:
        out_lines.append(f"Resolved root symbols ({len(result.resolved_roots)}):")
        for root in result.resolved_roots:
            out_lines.append(f"  [{root.name}] {root.demangled} (visited: {root.visited_count})")
            out_lines.extend(f"    allowed external: {ext}" for ext in root.allowed_externals)

    if result.missing_roots:
        err_lines.append("Error: Missing required real-time audio entrypoint symbols:")
        err_lines.extend(f"  - {name}" for name in result.missing_roots)

    if result.violations:
        err_lines.append(f"Error: Detected {len(result.violations)} real-time safety violation(s):")
        for violation in result.violations:
            err_lines.append(f"  [{violation.category}] root={violation.root_name} symbol={violation.symbol}")
            if violation.demangled_symbol != violation.symbol:
                err_lines.append(f"    demangled: {violation.demangled_symbol}")
            err_lines.append(f"    path: {' -> '.join(violation.call_path)}")

    if not result.missing_roots and not result.violations:
        root_names = {root.name for root in result.resolved_roots}
        out_lines.append(
            f"OK: real-time safety checks passed (specs: {len(root_names)}, root symbols: {len(result.resolved_roots)})"
        )

    return out_lines, err_lines


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    try:
        options = parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir

    try:
        binary_path = resolve_binary_path(options, root_dir=resolved_root, runner=runner)
        disasm_text = disassemble_binary(binary_path, runner=runner)
        graph = parse_otool_disassembly(disasm_text)
        all_symbols = set(graph.call_graph.keys())
        for callees in graph.call_graph.values():
            all_symbols.update(callees)
        demangled_map = demangle_symbols(sorted(all_symbols), runner=runner)
        result = analyze_call_graph(graph, demangled_map)
    except RealtimeSafetyError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    out_lines, err_lines = format_report(result, verbose=options.verbose)
    for line in out_lines:
        print(line)
    for line in err_lines:
        print(line, file=sys.stderr)

    if result.missing_roots or result.violations:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
