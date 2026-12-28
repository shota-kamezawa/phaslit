#!/usr/bin/env python3
# MISE description="Generate Quint ITF traces and replay them against Swift implementations"
# USAGE flag "--quint <path>" help="Path to the quint executable"
# USAGE flag "--seed <seed>" help="Random seed passed to quint test / quint run (default: 0x5048534c)"
# USAGE flag "--n-traces <n>" help="Number of simulation traces to export per target (default: 25)"
# USAGE flag "--max-samples <n>" help="Maximum simulation attempts per target (default: max(100, n-traces))"
# USAGE flag "--max-steps <n>" help="Maximum step count per simulation trace (default: 25)"
# USAGE flag "--traces-dir <path>" help="Directory for ITF traces (default: temporary directory)"
# USAGE flag "--generate-only" help="Only generate ITF traces into --traces-dir"
# USAGE flag "--replay-only" help="Only replay existing ITF traces from --traces-dir"
# USAGE flag "--replay-iterations <n>" help="Number of times to replay traces (default: 1)"
# USAGE flag "--skip-build" help="Skip building Swift test targets and reuse existing binaries"
"""Generate Quint ITF traces and replay them against Swift unit tests."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.formal_suites import (
    FormalSuitesConfigError,
    TraceSpecTarget,
    load_trace_targets,
    validate_trace_targets,
)
from _lib.repo import resolve_repo_root
from _lib.swift_test_runner import build_swift_test_command, find_swiftc
from _lib.usage_env import usage_bool, usage_int, usage_path, usage_str

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

DEFAULT_BACKEND = "typescript"
DEFAULT_SEED = "0x5048534c"
DEFAULT_N_TRACES = 25
DEFAULT_MAX_STEPS = 25
DEFAULT_REPLAY_ITERATIONS = 1
MIN_DEFAULT_MAX_SAMPLES = 100

PASSING_COUNT_PATTERN = re.compile(r"\b([1-9]\d*)\s+passing\b")

EXTERNAL_DIR_ENV = "PHASLIT_QUINT_ITF_DIR"
EXPECT_FULL_COVERAGE_ENV = "PHASLIT_QUINT_ITF_EXPECT_FULL_COVERAGE"
REPLAY_ITERATIONS_ENV = "PHASLIT_QUINT_ITF_REPLAY_ITERATIONS"


class TraceVerificationError(Exception):
    pass


validate_targets = validate_trace_targets


@dataclass(frozen=True)
class TraceVerifyOptions:
    quint_path: str | None = None
    seed: str = DEFAULT_SEED
    n_traces: int = DEFAULT_N_TRACES
    max_samples: int | None = None
    max_steps: int = DEFAULT_MAX_STEPS
    traces_dir: Path | None = None
    generate_only: bool = False
    replay_only: bool = False
    replay_iterations: int = DEFAULT_REPLAY_ITERATIONS
    skip_build: bool = False

    @property
    def resolved_max_samples(self) -> int:
        if self.max_samples is not None:
            return self.max_samples
        return max(MIN_DEFAULT_MAX_SAMPLES, self.n_traces)


def options_from_env(environ: Mapping[str, str] | None = None) -> TraceVerifyOptions:
    env = os.environ if environ is None else environ
    quint_path = usage_str("quint", environ=env)
    seed = usage_str("seed", default=DEFAULT_SEED, environ=env) or DEFAULT_SEED
    try:
        raw_n_traces = usage_int("n_traces", minimum=1, environ=env)
        max_samples = usage_int("max_samples", minimum=1, environ=env)
        raw_max_steps = usage_int("max_steps", minimum=1, environ=env)
        raw_replay_iterations = usage_int("replay_iterations", minimum=1, environ=env)
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        raise SystemExit(2) from exc

    n_traces = DEFAULT_N_TRACES if raw_n_traces is None else raw_n_traces
    max_steps = DEFAULT_MAX_STEPS if raw_max_steps is None else raw_max_steps
    replay_iterations_specified = raw_replay_iterations is not None
    replay_iterations = DEFAULT_REPLAY_ITERATIONS if raw_replay_iterations is None else raw_replay_iterations
    if "usage_traces_dir" in env and not env["usage_traces_dir"].strip():
        print("Error: --traces-dir must not be empty.", file=sys.stderr)
        raise SystemExit(2)
    traces_dir = usage_path("traces_dir", environ=env)
    generate_only = usage_bool("generate_only", environ=env)
    replay_only = usage_bool("replay_only", environ=env)
    skip_build = usage_bool("skip_build", environ=env)

    if generate_only and replay_only:
        print("Error: --generate-only and --replay-only are mutually exclusive.", file=sys.stderr)
        raise SystemExit(2)
    if generate_only and skip_build:
        print("Error: --generate-only and --skip-build are mutually exclusive.", file=sys.stderr)
        raise SystemExit(2)
    if generate_only and replay_iterations_specified:
        print("Error: --generate-only and --replay-iterations are mutually exclusive.", file=sys.stderr)
        raise SystemExit(2)
    if (generate_only or replay_only) and traces_dir is None:
        print("Error: --generate-only and --replay-only require --traces-dir.", file=sys.stderr)
        raise SystemExit(2)
    if max_samples is not None and max_samples < n_traces:
        print(
            f"Error: --max-samples ({max_samples}) must be greater than or equal to --n-traces ({n_traces}).",
            file=sys.stderr,
        )
        raise SystemExit(2)

    return TraceVerifyOptions(
        quint_path=quint_path,
        seed=seed,
        n_traces=n_traces,
        max_samples=max_samples,
        max_steps=max_steps,
        traces_dir=traces_dir,
        generate_only=generate_only,
        replay_only=replay_only,
        replay_iterations=replay_iterations,
        skip_build=skip_build,
    )


def resolve_quint_binary(
    quint_override: str | None,
    which: Callable[[str], str | None],
) -> str:
    if quint_override is not None:
        if not quint_override.strip():
            raise TraceVerificationError("--quint must not be empty.")
        return quint_override
    found = which("quint")
    if not found:
        raise TraceVerificationError(
            "`quint` executable was not found in PATH. Run `mise install` and invoke via `mise run test:formal-traces`."
        )
    return found


def _format_failure_output(proc: subprocess.CompletedProcess[str]) -> str:
    chunks: list[str] = []
    if proc.stdout.strip():
        chunks.append(proc.stdout.strip())
    if proc.stderr.strip():
        chunks.append(proc.stderr.strip())
    return "\n".join(chunks)


def _clear_stale_traces(target_dir: Path) -> None:
    target_dir.mkdir(parents=True, exist_ok=True)
    for stale in target_dir.glob("*.itf.json"):
        stale.unlink()


def generate_traces_for_target(
    quint_bin: str,
    root_dir: Path,
    target: TraceSpecTarget,
    target_dir: Path,
    options: TraceVerifyOptions,
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    _clear_stale_traces(target_dir)
    spec_path = root_dir / target.spec_rel_path

    test_cmd = [
        quint_bin,
        "test",
        str(spec_path),
        f"--backend={DEFAULT_BACKEND}",
        f"--main={target.main_module}",
        f"--seed={options.seed}",
        f"--out-itf={target_dir / 'test_{test}_{seq}.itf.json'}",
    ]
    test_proc = runner(test_cmd, capture_output=True, text=True)
    if test_proc.returncode != 0:
        detail = _format_failure_output(test_proc)
        raise TraceVerificationError(
            f"quint test failed for {target.spec_rel_path} (exit={test_proc.returncode}):\n{detail}"
        )
    if PASSING_COUNT_PATTERN.search(test_proc.stdout) is None:
        detail = _format_failure_output(test_proc)
        raise TraceVerificationError(f"quint test executed zero passing tests for {target.spec_rel_path}:\n{detail}")

    run_cmd = [
        quint_bin,
        "run",
        str(spec_path),
        f"--backend={DEFAULT_BACKEND}",
        f"--main={target.main_module}",
        f"--max-samples={options.resolved_max_samples}",
        f"--max-steps={options.max_steps}",
        f"--n-traces={options.n_traces}",
        f"--seed={options.seed}",
        "--verbosity=1",
        "--mbt",
        f"--out-itf={target_dir / 'run_{seq}.itf.json'}",
        "--invariants",
        *target.invariants,
    ]
    run_proc = runner(run_cmd, capture_output=True, text=True)
    if run_proc.returncode != 0 or "[ok] No violation found" not in run_proc.stdout:
        detail = _format_failure_output(run_proc)
        raise TraceVerificationError(
            f"quint run failed for {target.spec_rel_path} (exit={run_proc.returncode}):\n{detail}"
        )

    trace_files = sorted(target_dir.glob("*.itf.json"))
    minimum_expected = options.n_traces + 1
    if len(trace_files) < minimum_expected:
        raise TraceVerificationError(
            f"Expected at least {minimum_expected} ITF traces for {target.name}, found {len(trace_files)}."
        )
    return len(trace_files)


def resolve_replay_dir(traces_dir: Path, target: TraceSpecTarget) -> Path:
    nested = traces_dir / target.name
    if nested.is_dir():
        return nested
    return traces_dir


def _build_replay_env(
    environ: Mapping[str, str],
    replay_dir: Path,
    *,
    expect_full_coverage: bool,
    replay_iterations: int,
    skip_build: bool,
) -> dict[str, str]:
    env = dict(environ)
    env[EXTERNAL_DIR_ENV] = str(replay_dir)
    if expect_full_coverage:
        env[EXPECT_FULL_COVERAGE_ENV] = "1"
    else:
        env.pop(EXPECT_FULL_COVERAGE_ENV, None)
    if replay_iterations > 1:
        env[REPLAY_ITERATIONS_ENV] = str(replay_iterations)
    else:
        env.pop(REPLAY_ITERATIONS_ENV, None)
    if skip_build:
        env.setdefault("LLVM_PROFILE_FILE", os.devnull)
    return env


def replay_traces_for_target(
    root_dir: Path,
    target: TraceSpecTarget,
    replay_dir: Path,
    *,
    expect_full_coverage: bool,
    replay_iterations: int = DEFAULT_REPLAY_ITERATIONS,
    skip_build: bool = False,
    swiftc_path: Path | None = None,
    environ: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    trace_files = sorted(replay_dir.glob("*.itf.json"))
    if not trace_files:
        raise TraceVerificationError(f"No *.itf.json trace files found for {target.name} under {replay_dir}.")

    env = _build_replay_env(
        environ,
        replay_dir,
        expect_full_coverage=expect_full_coverage,
        replay_iterations=replay_iterations,
        skip_build=skip_build,
    )
    extra_args = ["--skip-build"] if skip_build else []
    extra_args.extend(["--filter", target.swift_test_filter])
    resolved_swiftc = find_swiftc(runner=runner) if swiftc_path is None else swiftc_path
    cmd = build_swift_test_command(
        root_dir,
        extra_args,
        swiftc_path=resolved_swiftc,
    )
    proc = runner(cmd, env=env)
    if proc.returncode != 0:
        raise TraceVerificationError(f"Swift ITF replay failed for {target.name} (exit={proc.returncode}).")
    return len(trace_files)


def replay_traces_batch(
    root_dir: Path,
    targets: Sequence[TraceSpecTarget],
    traces_dir: Path,
    *,
    expect_full_coverage: bool,
    replay_iterations: int = DEFAULT_REPLAY_ITERATIONS,
    skip_build: bool = False,
    swiftc_path: Path | None = None,
    environ: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    total_traces = 0
    for target in targets:
        replay_dir = resolve_replay_dir(traces_dir, target)
        trace_files = sorted(replay_dir.glob("*.itf.json"))
        if not trace_files:
            raise TraceVerificationError(f"No *.itf.json trace files found for {target.name} under {replay_dir}.")
        total_traces += len(trace_files)

    effective_dir = resolve_replay_dir(traces_dir, targets[0]) if len(targets) == 1 else traces_dir
    env = _build_replay_env(
        environ,
        effective_dir,
        expect_full_coverage=expect_full_coverage,
        replay_iterations=replay_iterations,
        skip_build=skip_build,
    )
    extra_args = ["--skip-build"] if skip_build else []
    combined_filter = "|".join(target.swift_test_filter for target in targets)
    extra_args.extend(["--filter", combined_filter])
    resolved_swiftc = find_swiftc(runner=runner) if swiftc_path is None else swiftc_path
    cmd = build_swift_test_command(
        root_dir,
        extra_args,
        swiftc_path=resolved_swiftc,
    )
    proc = runner(cmd, env=env)
    if proc.returncode != 0:
        target_names = ", ".join(target.name for target in targets)
        raise TraceVerificationError(f"Swift ITF replay failed for {target_names} (exit={proc.returncode}).")
    return total_traces


def _generate_all_traces(
    quint_bin: str,
    resolved_root: Path,
    targets: Sequence[TraceSpecTarget],
    traces_dir: Path,
    options: TraceVerifyOptions,
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    if len(targets) <= 1:
        return sum(
            generate_traces_for_target(
                quint_bin,
                resolved_root,
                target,
                traces_dir / target.name,
                options,
                runner,
            )
            for target in targets
        )

    with ThreadPoolExecutor(max_workers=len(targets)) as executor:
        futures = [
            executor.submit(
                generate_traces_for_target,
                quint_bin,
                resolved_root,
                target,
                traces_dir / target.name,
                options,
                runner,
            )
            for target in targets
        ]
        return sum(future.result() for future in futures)


def _execute_in_dir(
    traces_dir: Path,
    resolved_root: Path,
    targets: Sequence[TraceSpecTarget],
    options: TraceVerifyOptions,
    quint_bin: str | None,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    total_traces = 0
    if options.replay_only:
        swiftc_path = find_swiftc(runner=runner)
        can_batch = len(targets) == 1 or all((traces_dir / target.name).is_dir() for target in targets)
        if can_batch:
            total_traces = replay_traces_batch(
                resolved_root,
                targets,
                traces_dir,
                expect_full_coverage=False,
                replay_iterations=options.replay_iterations,
                skip_build=options.skip_build,
                swiftc_path=swiftc_path,
                environ=env,
                runner=runner,
            )
        else:
            for idx, target in enumerate(targets):
                replay_dir = resolve_replay_dir(traces_dir, target)
                total_traces += replay_traces_for_target(
                    resolved_root,
                    target,
                    replay_dir,
                    expect_full_coverage=False,
                    replay_iterations=options.replay_iterations,
                    skip_build=options.skip_build or idx > 0,
                    swiftc_path=swiftc_path,
                    environ=env,
                    runner=runner,
                )
    else:
        if quint_bin is None:  # pragma: no cover
            raise TraceVerificationError("Internal error: quint binary was not resolved.")
        total_traces = _generate_all_traces(
            quint_bin,
            resolved_root,
            targets,
            traces_dir,
            options,
            runner,
        )

        if not options.generate_only:
            swiftc_path = find_swiftc(runner=runner)
            replay_traces_batch(
                resolved_root,
                targets,
                traces_dir,
                expect_full_coverage=True,
                replay_iterations=options.replay_iterations,
                skip_build=options.skip_build,
                swiftc_path=swiftc_path,
                environ=env,
                runner=runner,
            )

    mode = "generate-only" if options.generate_only else ("replay-only" if options.replay_only else "generate+replay")
    iteration_suffix = "" if options.generate_only else f", iterations: {options.replay_iterations}"
    print(
        f"OK: formal trace verification passed (mode: {mode}, targets: {len(targets)}, "
        f"traces: {total_traces}{iteration_suffix}, seed: {options.seed})"
    )
    return 0


def main(
    *,
    root_dir: Path | None = None,
    targets: Sequence[TraceSpecTarget] | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    which: Callable[[str], str | None] = shutil.which,
) -> int:
    env = os.environ if environ is None else environ
    try:
        options = options_from_env(env)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir

    if targets is None:
        try:
            active_targets: Sequence[TraceSpecTarget] = load_trace_targets(resolved_root)
        except FormalSuitesConfigError as exc:
            print(f"Error: {exc}", file=sys.stderr)
            return 1
    else:
        active_targets = targets

    if not options.replay_only:
        target_errors = validate_targets(resolved_root, active_targets)
        if target_errors:
            for err in target_errors:
                print(f"Error: {err}", file=sys.stderr)
            return 1

    quint_bin: str | None = None
    try:
        if not options.replay_only:
            quint_bin = resolve_quint_binary(options.quint_path, which)

        if options.traces_dir is not None:
            return _execute_in_dir(
                options.traces_dir,
                resolved_root,
                active_targets,
                options,
                quint_bin,
                env,
                runner,
            )

        with tempfile.TemporaryDirectory(prefix="phaslit-quint-itf-") as tmp_dir:
            return _execute_in_dir(
                Path(tmp_dir),
                resolved_root,
                active_targets,
                options,
                quint_bin,
                env,
                runner,
            )
    except TraceVerificationError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
