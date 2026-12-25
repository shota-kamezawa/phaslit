#!/usr/bin/env python3
"""Run Quint formal protocol checks (typecheck, action tests, and simulation)."""

from __future__ import annotations

import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

DEFAULT_BACKEND = "typescript"
DEFAULT_SEED = "0x5048534c"
SPECS_SUBDIR = Path("specs/quint")

PASSING_COUNT_PATTERN = re.compile(r"\b([1-9]\d*)\s+passing\b")

USAGE_TEXT = """\
Usage: python3 scripts/check-formal.py [options]

Runs Quint formal protocol checks under specs/quint/ using the standalone
offline-capable TypeScript backend (--backend=typescript):
  1. Verifies every *.qnt file under specs/quint/ is registered.
  2. Runs `quint typecheck` on each registered specification.
  3. Runs `quint test` and verifies at least one action test passes.
  4. Runs `quint run` for both safety invariants (expect pass) and
     bug-injection / hypothesis-refutation cases (expect violation).

Options:
  --quint PATH        Path to the quint executable (default: resolve via PATH).
  --seed SEED         Random seed passed to `quint test` / `quint run` (default: 0x5048534c).
  --max-samples N     Override --max-samples for all simulation cases (positive integer).
  -h, --help          Show this help message.
"""


class FormalCheckError(Exception):
    pass


@dataclass(frozen=True)
class SimulationCase:
    name: str
    main_module: str
    invariants: tuple[str, ...]
    max_samples: int
    max_steps: int
    expect_violation: str | None = None


@dataclass(frozen=True)
class FormalSpecSuite:
    rel_path: str
    test_module: str
    source_files: tuple[str, ...]
    simulations: tuple[SimulationCase, ...]


SPEC_SUITES: tuple[FormalSpecSuite, ...] = (
    FormalSpecSuite(
        rel_path="specs/quint/LivePipelineSwapBox.qnt",
        test_module="LivePipelineSwapBox",
        source_files=(
            "Sources/Audio/PhaslitLiveCapture/LivePipelineSwapSlot.swift",
            "Sources/Core/CPhaslitAtomics/phaslit_atomics.c",
        ),
        simulations=(
            SimulationCase(
                name="safety",
                main_module="LivePipelineSwapBox",
                invariants=(
                    "NoUseAfterFree",
                    "PublishedAlive",
                    "NoDoubleFree",
                    "NoLeakAfterStop",
                    "ProtocolConsistency",
                ),
                max_samples=1000,
                max_steps=30,
                expect_violation=None,
            ),
            SimulationCase(
                name="buggy-reclaim-uaf",
                main_module="LivePipelineSwapBoxBuggyReclaim",
                invariants=("NoUseAfterFree",),
                max_samples=200,
                max_steps=20,
                expect_violation="NoUseAfterFree",
            ),
            SimulationCase(
                name="retired-bounded-by-one-refutation",
                main_module="LivePipelineSwapBox",
                invariants=("RetiredBoundedByOne",),
                max_samples=200,
                max_steps=20,
                expect_violation="RetiredBoundedByOne",
            ),
        ),
    ),
    FormalSpecSuite(
        rel_path="specs/quint/AudioInputCoordinator.qnt",
        test_module="AudioInputCoordinator",
        source_files=("Sources/Application/PhaslitApplication/AudioInputMode.swift",),
        simulations=(
            SimulationCase(
                name="safety",
                main_module="AudioInputCoordinator",
                invariants=(
                    "NoSimultaneousIO",
                    "ReleaseBeforeAcquire",
                    "ModeMatchesActiveIO",
                    "FileStateConsistency",
                    "NoResourcesAfterShutdown",
                    "DSPConfigConsistent",
                ),
                max_samples=1000,
                max_steps=30,
                expect_violation=None,
            ),
            SimulationCase(
                name="buggy-start-before-release",
                main_module="AudioInputCoordinatorBuggyStartOrder",
                invariants=("NoSimultaneousIO",),
                max_samples=200,
                max_steps=20,
                expect_violation="NoSimultaneousIO",
            ),
            SimulationCase(
                name="buggy-skip-dsp-rollback",
                main_module="AudioInputCoordinatorBuggyNoRollback",
                invariants=("DSPConfigConsistent",),
                max_samples=200,
                max_steps=20,
                expect_violation="DSPConfigConsistent",
            ),
            SimulationCase(
                name="buggy-shutdown-leak",
                main_module="AudioInputCoordinatorBuggyShutdown",
                invariants=("NoResourcesAfterShutdown",),
                max_samples=200,
                max_steps=20,
                expect_violation="NoResourcesAfterShutdown",
            ),
        ),
    ),
    FormalSpecSuite(
        rel_path="specs/quint/LiveHandoffMute.qnt",
        test_module="LiveHandoffMute",
        source_files=(
            "Sources/Audio/PhaslitLiveCapture/LivePipelineSwapSlot.swift",
            "Sources/Audio/PhaslitLiveCapture/CoreAudioPassthroughBackend.swift",
            "Sources/Audio/PhaslitLiveCapture/ProcessTapAudioEngine.swift",
        ),
        simulations=(
            SimulationCase(
                name="safety",
                main_module="LiveHandoffMute",
                invariants=(
                    "NoRawAudioLeakDuringHandoff",
                    "NoPrematureAggregateDestroy",
                    "NoDoubleDestroyTap",
                    "NoTapLeakWhenStopped",
                    "HandoffMuteConsistency",
                    "TapOwnershipConsistency",
                    "SingleActiveProducer",
                ),
                max_samples=1000,
                max_steps=30,
                expect_violation=None,
            ),
            SimulationCase(
                name="buggy-premature-aggregate-destroy",
                main_module="LiveHandoffMuteBuggyPrematureDestroy",
                invariants=("NoPrematureAggregateDestroy",),
                max_samples=200,
                max_steps=20,
                expect_violation="NoPrematureAggregateDestroy",
            ),
            SimulationCase(
                name="buggy-retry-exhaust-tap-leak",
                main_module="LiveHandoffMuteBuggyRetryLeak",
                invariants=("NoTapLeakWhenStopped",),
                max_samples=1000,
                max_steps=30,
                expect_violation="NoTapLeakWhenStopped",
            ),
            SimulationCase(
                name="buggy-handoff-raw-audio-leak",
                main_module="LiveHandoffMuteBuggyHandoffLeak",
                invariants=("NoRawAudioLeakDuringHandoff",),
                max_samples=200,
                max_steps=20,
                expect_violation="NoRawAudioLeakDuringHandoff",
            ),
            SimulationCase(
                name="buggy-double-destroy-tap",
                main_module="LiveHandoffMuteBuggyDoubleDestroy",
                invariants=("NoDoubleDestroyTap",),
                max_samples=1000,
                max_steps=30,
                expect_violation="NoDoubleDestroyTap",
            ),
            SimulationCase(
                name="buggy-stale-retained-tap",
                main_module="LiveHandoffMuteBuggyStaleRetainedTap",
                invariants=("TapOwnershipConsistency",),
                max_samples=1000,
                max_steps=30,
                expect_violation="TapOwnershipConsistency",
            ),
            SimulationCase(
                name="buggy-no-lifecycle-sync",
                main_module="LiveHandoffMuteBuggyNoLifecycleSync",
                invariants=("SingleActiveProducer",),
                max_samples=200,
                max_steps=20,
                expect_violation="SingleActiveProducer",
            ),
        ),
    ),
)


@dataclass(frozen=True)
class FormalCheckOptions:
    quint_path: str | None = None
    seed: str = DEFAULT_SEED
    max_samples: int | None = None


def parse_args(argv: Sequence[str]) -> FormalCheckOptions:
    quint_path: str | None = None
    seed = DEFAULT_SEED
    max_samples: int | None = None

    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--quint":
            if idx + 1 >= len(argv):
                print("Error: --quint requires a value.", file=sys.stderr)
                raise SystemExit(2)
            quint_path = argv[idx + 1]
            idx += 2
        elif arg.startswith("--quint="):
            quint_path = arg.split("=", 1)[1]
            idx += 1
        elif arg == "--seed":
            if idx + 1 >= len(argv):
                print("Error: --seed requires a value.", file=sys.stderr)
                raise SystemExit(2)
            seed = argv[idx + 1]
            idx += 2
        elif arg.startswith("--seed="):
            seed = arg.split("=", 1)[1]
            idx += 1
        elif arg == "--max-samples":
            if idx + 1 >= len(argv):
                print("Error: --max-samples requires a value.", file=sys.stderr)
                raise SystemExit(2)
            max_samples = _parse_positive_int(argv[idx + 1], "--max-samples")
            idx += 2
        elif arg.startswith("--max-samples="):
            max_samples = _parse_positive_int(arg.split("=", 1)[1], "--max-samples")
            idx += 1
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        else:
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            raise SystemExit(2)

    return FormalCheckOptions(
        quint_path=quint_path,
        seed=seed,
        max_samples=max_samples,
    )


def _parse_positive_int(raw: str, flag_name: str) -> int:
    try:
        value = int(raw)
    except ValueError as exc:
        print(f"Error: {flag_name} must be a positive integer (got {raw!r}).", file=sys.stderr)
        raise SystemExit(2) from exc
    if value <= 0:
        print(f"Error: {flag_name} must be a positive integer (got {raw!r}).", file=sys.stderr)
        raise SystemExit(2)
    return value


def resolve_quint_binary(
    quint_override: str | None,
    which: Callable[[str], str | None],
) -> str:
    if quint_override is not None:
        if not quint_override.strip():
            raise FormalCheckError("--quint must not be empty.")
        return quint_override
    found = which("quint")
    if not found:
        raise FormalCheckError(
            "`quint` executable was not found in PATH. Run `mise install` and invoke via `mise run check:formal`."
        )
    return found


def validate_spec_registry(root_dir: Path, suites: Sequence[FormalSpecSuite]) -> list[str]:
    errors: list[str] = []
    registered = {suite.rel_path for suite in suites}

    for suite in suites:
        spec_path = root_dir / suite.rel_path
        if not spec_path.is_file():
            errors.append(f"Registered Quint specification not found: {suite.rel_path}")
        if not suite.source_files:
            errors.append(f"Registered Quint specification has no source_files: {suite.rel_path}")
        errors.extend(
            f"Registered implementation file not found for {suite.rel_path}: {src}"
            for src in suite.source_files
            if not (root_dir / src).is_file()
        )
        if not any(case.expect_violation is None for case in suite.simulations):
            errors.append(f"Registered Quint specification has no safety simulation: {suite.rel_path}")
        if not any(case.expect_violation is not None for case in suite.simulations):
            errors.append(
                f"Registered Quint specification has no bug-injection/refutation simulation: {suite.rel_path}"
            )

    specs_dir = root_dir / SPECS_SUBDIR
    if specs_dir.is_dir():
        for found in sorted(specs_dir.rglob("*.qnt")):
            rel = found.relative_to(root_dir).as_posix()
            if rel not in registered:
                errors.append(f"Unregistered Quint specification found: {rel} (add it to SPEC_SUITES)")
    return errors


def _format_failure_output(proc: subprocess.CompletedProcess[str]) -> str:
    chunks: list[str] = []
    if proc.stdout.strip():
        chunks.append(proc.stdout.strip())
    if proc.stderr.strip():
        chunks.append(proc.stderr.strip())
    return "\n".join(chunks)


def _check_typecheck(
    quint_bin: str,
    spec_path: Path,
    rel_path: str,
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> None:
    cmd = [quint_bin, "typecheck", str(spec_path)]
    proc = runner(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        detail = _format_failure_output(proc)
        raise FormalCheckError(f"quint typecheck failed for {rel_path} (exit={proc.returncode}):\n{detail}")


def _check_tests(
    quint_bin: str,
    spec_path: Path,
    suite: FormalSpecSuite,
    seed: str,
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> None:
    cmd = [
        quint_bin,
        "test",
        str(spec_path),
        f"--backend={DEFAULT_BACKEND}",
        f"--main={suite.test_module}",
        f"--seed={seed}",
    ]
    proc = runner(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        detail = _format_failure_output(proc)
        raise FormalCheckError(
            f"quint test failed for {suite.rel_path} ({suite.test_module}, exit={proc.returncode}):\n{detail}"
        )
    if PASSING_COUNT_PATTERN.search(proc.stdout) is None:
        detail = _format_failure_output(proc)
        raise FormalCheckError(
            f"quint test executed zero passing tests for {suite.rel_path} ({suite.test_module}):\n{detail}"
        )


def _check_simulation(
    quint_bin: str,
    spec_path: Path,
    rel_path: str,
    case: SimulationCase,
    seed: str,
    max_samples_override: int | None,
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> None:
    max_samples = case.max_samples if max_samples_override is None else max_samples_override
    cmd = [
        quint_bin,
        "run",
        str(spec_path),
        f"--backend={DEFAULT_BACKEND}",
        f"--main={case.main_module}",
        f"--max-samples={max_samples}",
        f"--max-steps={case.max_steps}",
        f"--seed={seed}",
        "--verbosity=1",
        "--invariants",
        *case.invariants,
    ]
    proc = runner(cmd, capture_output=True, text=True)
    combined = f"{proc.stdout}\n{proc.stderr}"

    if case.expect_violation is None:
        if proc.returncode != 0 or "[ok] No violation found" not in proc.stdout:
            detail = _format_failure_output(proc)
            raise FormalCheckError(f"quint run failed for {rel_path} [{case.name}] (exit={proc.returncode}):\n{detail}")
        return

    expected = case.expect_violation
    if proc.returncode == 0:
        detail = _format_failure_output(proc)
        raise FormalCheckError(
            f"quint run unexpectedly passed for {rel_path} [{case.name}] (expected violation of {expected}):\n{detail}"
        )
    if "[violation]" not in combined or "error: Invariant violated" not in combined or expected not in proc.stdout:
        detail = _format_failure_output(proc)
        raise FormalCheckError(
            f"quint run failed for {rel_path} [{case.name}] without expected "
            f"{expected} invariant violation (exit={proc.returncode}):\n{detail}"
        )


def run_suite(
    quint_bin: str,
    root_dir: Path,
    suite: FormalSpecSuite,
    options: FormalCheckOptions,
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> None:
    spec_path = root_dir / suite.rel_path
    _check_typecheck(quint_bin, spec_path, suite.rel_path, runner)
    _check_tests(quint_bin, spec_path, suite, options.seed, runner)
    for case in suite.simulations:
        _check_simulation(
            quint_bin,
            spec_path,
            suite.rel_path,
            case,
            options.seed,
            options.max_samples,
            runner,
        )


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    suites: Sequence[FormalSpecSuite] = SPEC_SUITES,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    which: Callable[[str], str | None] = shutil.which,
) -> int:
    try:
        options = parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir

    try:
        quint_bin = resolve_quint_binary(options.quint_path, which)
    except FormalCheckError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    registry_errors = validate_spec_registry(resolved_root, suites)
    if registry_errors:
        for err in registry_errors:
            print(f"Error: {err}", file=sys.stderr)
        return 1

    total_cases = 0
    try:
        for suite in suites:
            run_suite(quint_bin, resolved_root, suite, options, runner)
            total_cases += len(suite.simulations)
    except FormalCheckError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(
        f"OK: formal checks passed (specs: {len(suites)}, simulations: {total_cases}, "
        f"backend: {DEFAULT_BACKEND}, seed: {options.seed})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
