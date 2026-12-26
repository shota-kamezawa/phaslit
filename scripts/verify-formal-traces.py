#!/usr/bin/env python3
"""Generate Quint ITF traces and replay them against Swift unit tests."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from lib.formal_suites import (
    FormalSuitesConfigError,
    TraceSpecTarget,
    load_trace_targets,
    validate_trace_targets,
)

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

USAGE_TEXT = """\
Usage: python3 scripts/verify-formal-traces.py [options]

Generates Quint Informal Trace Format (ITF) JSON traces using the offline
TypeScript backend (--backend=typescript) and replays them against the real
Swift implementations via Swift Testing.

Options:
  --quint PATH        Path to the quint executable (default: resolve via PATH).
  --seed SEED         Random seed passed to `quint test` / `quint run` (default: 0x5048534c).
  --n-traces N        Number of simulation traces to export per target (default: 25).
  --max-samples N     Maximum simulation attempts per target (default: max(100, n-traces)).
  --max-steps N       Maximum step count per simulation trace (default: 25).
  --traces-dir PATH   Directory for ITF traces (default: temporary directory removed on exit).
  --generate-only       Only generate ITF traces into --traces-dir (requires --traces-dir).
  --replay-only         Only replay existing ITF traces from --traces-dir (requires --traces-dir).
  --replay-iterations N Number of times to replay generated/existing traces (default: 1).
  --skip-build          Skip building Swift test targets and reuse already-built test binaries.
  -h, --help            Show this help message.
"""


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


def _consume_value(argv: Sequence[str], idx: int, flag_name: str) -> tuple[str, int]:
    arg = argv[idx]
    if arg.startswith(f"{flag_name}="):
        return arg.split("=", 1)[1], idx + 1
    if idx + 1 >= len(argv):
        print(f"Error: {flag_name} requires a value.", file=sys.stderr)
        raise SystemExit(2)
    return argv[idx + 1], idx + 2


def parse_args(argv: Sequence[str]) -> TraceVerifyOptions:
    quint_path: str | None = None
    seed = DEFAULT_SEED
    n_traces = DEFAULT_N_TRACES
    max_samples: int | None = None
    max_steps = DEFAULT_MAX_STEPS
    traces_dir: Path | None = None
    generate_only = False
    replay_only = False
    replay_iterations = DEFAULT_REPLAY_ITERATIONS
    replay_iterations_specified = False
    skip_build = False

    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--quint" or arg.startswith("--quint="):
            quint_path, idx = _consume_value(argv, idx, "--quint")
        elif arg == "--seed" or arg.startswith("--seed="):
            seed, idx = _consume_value(argv, idx, "--seed")
        elif arg == "--n-traces" or arg.startswith("--n-traces="):
            raw, idx = _consume_value(argv, idx, "--n-traces")
            n_traces = _parse_positive_int(raw, "--n-traces")
        elif arg == "--max-samples" or arg.startswith("--max-samples="):
            raw, idx = _consume_value(argv, idx, "--max-samples")
            max_samples = _parse_positive_int(raw, "--max-samples")
        elif arg == "--max-steps" or arg.startswith("--max-steps="):
            raw, idx = _consume_value(argv, idx, "--max-steps")
            max_steps = _parse_positive_int(raw, "--max-steps")
        elif arg == "--traces-dir" or arg.startswith("--traces-dir="):
            raw, idx = _consume_value(argv, idx, "--traces-dir")
            if not raw.strip():
                print("Error: --traces-dir must not be empty.", file=sys.stderr)
                raise SystemExit(2)
            traces_dir = Path(raw)
        elif arg == "--generate-only":
            generate_only = True
            idx += 1
        elif arg == "--replay-only":
            replay_only = True
            idx += 1
        elif arg == "--replay-iterations" or arg.startswith("--replay-iterations="):
            raw, idx = _consume_value(argv, idx, "--replay-iterations")
            replay_iterations = _parse_positive_int(raw, "--replay-iterations")
            replay_iterations_specified = True
        elif arg == "--skip-build":
            skip_build = True
            idx += 1
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        else:
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            raise SystemExit(2)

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


def replay_traces_for_target(
    root_dir: Path,
    target: TraceSpecTarget,
    replay_dir: Path,
    *,
    expect_full_coverage: bool,
    skip_build: bool = False,
    environ: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    trace_files = sorted(replay_dir.glob("*.itf.json"))
    if not trace_files:
        raise TraceVerificationError(f"No *.itf.json trace files found for {target.name} under {replay_dir}.")

    run_tests_script = root_dir / "scripts" / "run-tests.py"
    env = dict(environ)
    env[EXTERNAL_DIR_ENV] = str(replay_dir)
    if expect_full_coverage:
        env[EXPECT_FULL_COVERAGE_ENV] = "1"
    else:
        env.pop(EXPECT_FULL_COVERAGE_ENV, None)

    cmd = [sys.executable, str(run_tests_script)]
    if skip_build:
        env.setdefault("LLVM_PROFILE_FILE", os.devnull)
        cmd.append("--skip-build")
    cmd.extend(["--filter", target.swift_test_filter])
    proc = runner(cmd, env=env)
    if proc.returncode != 0:
        raise TraceVerificationError(f"Swift ITF replay failed for {target.name} (exit={proc.returncode}).")
    return len(trace_files)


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
        for iteration in range(options.replay_iterations):
            for target in targets:
                replay_dir = resolve_replay_dir(traces_dir, target)
                count = replay_traces_for_target(
                    resolved_root,
                    target,
                    replay_dir,
                    expect_full_coverage=False,
                    skip_build=options.skip_build or iteration > 0,
                    environ=env,
                    runner=runner,
                )
                if iteration == 0:
                    total_traces += count
    else:
        if quint_bin is None:  # pragma: no cover
            raise TraceVerificationError("Internal error: quint binary was not resolved.")
        target_dirs: list[tuple[TraceSpecTarget, Path]] = []
        for target in targets:
            target_dir = traces_dir / target.name
            generated_count = generate_traces_for_target(
                quint_bin,
                resolved_root,
                target,
                target_dir,
                options,
                runner,
            )
            total_traces += generated_count
            target_dirs.append((target, target_dir))

        if not options.generate_only:
            for iteration in range(options.replay_iterations):
                for target, target_dir in target_dirs:
                    replay_traces_for_target(
                        resolved_root,
                        target,
                        target_dir,
                        expect_full_coverage=True,
                        skip_build=options.skip_build or iteration > 0,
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
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    targets: Sequence[TraceSpecTarget] | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    which: Callable[[str], str | None] = shutil.which,
) -> int:
    try:
        options = parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    env = os.environ if environ is None else environ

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
