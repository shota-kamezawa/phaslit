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

from lib.formal_suites import (
    FormalSpecSuite,
    FormalSuitesConfigError,
    SimulationCase,
    load_spec_suites,
    validate_spec_suites,
)

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

DEFAULT_BACKEND = "typescript"
DEFAULT_SEED = "0x5048534c"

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


validate_spec_registry = validate_spec_suites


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
    suites: Sequence[FormalSpecSuite] | None = None,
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

    if suites is None:
        try:
            active_suites: Sequence[FormalSpecSuite] = load_spec_suites(resolved_root)
        except FormalSuitesConfigError as exc:
            print(f"Error: {exc}", file=sys.stderr)
            return 1
    else:
        active_suites = suites

    registry_errors = validate_spec_registry(resolved_root, active_suites)
    if registry_errors:
        for err in registry_errors:
            print(f"Error: {err}", file=sys.stderr)
        return 1

    total_cases = 0
    try:
        for suite in active_suites:
            run_suite(quint_bin, resolved_root, suite, options, runner)
            total_cases += len(suite.simulations)
    except FormalCheckError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(
        f"OK: formal checks passed (specs: {len(active_suites)}, simulations: {total_cases}, "
        f"backend: {DEFAULT_BACKEND}, seed: {options.seed})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
