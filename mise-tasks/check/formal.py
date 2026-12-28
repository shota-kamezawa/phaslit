#!/usr/bin/env python3
# MISE description="Run Quint formal protocol checks (typecheck, test, run)"
# USAGE flag "--quint <path>" help="Path to the quint executable"
# USAGE flag "--seed <seed>" help="Random seed passed to quint test / quint run (default: 0x5048534c)"
# USAGE flag "--max-samples <n>" help="Override --max-samples for all simulation cases"
"""Run Quint formal protocol checks (typecheck, action tests, and simulation)."""

from __future__ import annotations

import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.formal_suites import (
    FormalSpecSuite,
    FormalSuitesConfigError,
    SimulationCase,
    load_spec_suites,
    validate_spec_suites,
)
from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_int, usage_str

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

DEFAULT_BACKEND = "typescript"
DEFAULT_SEED = "0x5048534c"

PASSING_COUNT_PATTERN = re.compile(r"\b([1-9]\d*)\s+passing\b")


class FormalCheckError(Exception):
    pass


validate_spec_registry = validate_spec_suites


@dataclass(frozen=True)
class FormalCheckOptions:
    quint_path: str | None = None
    seed: str = DEFAULT_SEED
    max_samples: int | None = None


def options_from_env(environ: Mapping[str, str] | None = None) -> FormalCheckOptions:
    quint_path = usage_str("quint", environ=environ)
    seed = usage_str("seed", default=DEFAULT_SEED, environ=environ) or DEFAULT_SEED
    try:
        max_samples = usage_int("max_samples", minimum=1, environ=environ)
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        raise SystemExit(2) from exc
    return FormalCheckOptions(
        quint_path=quint_path,
        seed=seed,
        max_samples=max_samples,
    )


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
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    suites: Sequence[FormalSpecSuite] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    which: Callable[[str], str | None] = shutil.which,
) -> int:
    try:
        options = options_from_env(environ)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir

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
