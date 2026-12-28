#!/usr/bin/env python3
# MISE description="Run exhaustive TLC model checking with Quint (on-demand JDK and Apalache)"
# MISE tools.java = "temurin-25.0.5.1+2.0.LTS"
# MISE tools.apalache.version = "0.62.4"
# MISE tools.apalache.version_prefix = "v"
# MISE tools.apalache.asset_pattern = "apalache-*.tgz"
# USAGE flag "--quint <path>" help="Path to the quint executable"
# USAGE flag "--apalache-dir <path>" help="Path to the Apalache distribution directory"
# USAGE flag "--apalache-version <version>" help="Apalache version directory name under QUINT_HOME (default: 0.62.4)"
# USAGE flag "--spec <substr>" help="Only verify suites whose relative path contains SUBSTR"
"""Run exhaustive Quint + TLC model checking with isolated QUINT_HOME."""

from __future__ import annotations

import os
import shutil
import socket
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.formal_suites import (
    FormalSuitesConfigError,
    FormalVerifySuite,
    VerificationCase,
    load_verify_suites,
    validate_verify_suites,
)
from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

DEFAULT_BACKEND = "tlc"
DEFAULT_APALACHE_VERSION = "0.62.4"


class FormalVerifyError(Exception):
    pass


validate_spec_registry = validate_verify_suites


@dataclass(frozen=True)
class FormalVerifyOptions:
    quint_path: str | None = None
    apalache_dir: str | None = None
    apalache_version: str = DEFAULT_APALACHE_VERSION
    spec_filter: str | None = None


def options_from_env(environ: Mapping[str, str] | None = None) -> FormalVerifyOptions:
    env = os.environ if environ is None else environ
    quint_path = usage_str("quint", environ=env)
    apalache_dir = usage_str("apalache_dir", environ=env)
    if "usage_apalache_version" in env:
        apalache_version = env["usage_apalache_version"]
        if not apalache_version.strip():
            print("Error: --apalache-version must not be empty.", file=sys.stderr)
            raise SystemExit(2)
    else:
        apalache_version = DEFAULT_APALACHE_VERSION
    spec_filter = usage_str("spec", environ=env)

    return FormalVerifyOptions(
        quint_path=quint_path,
        apalache_dir=apalache_dir,
        apalache_version=apalache_version,
        spec_filter=spec_filter,
    )


def resolve_quint_binary(
    quint_override: str | None,
    which: Callable[[str], str | None],
) -> str:
    if quint_override is not None:
        if not quint_override.strip():
            raise FormalVerifyError("--quint must not be empty.")
        return quint_override
    found = which("quint")
    if not found:
        raise FormalVerifyError(
            "`quint` executable was not found in PATH. Run `mise install` and invoke via "
            "`mise run check:formal-verify`."
        )
    return found


def resolve_java_binary(which: Callable[[str], str | None]) -> str:
    found = which("java")
    if not found:
        raise FormalVerifyError(
            "`java` executable was not found in PATH. Invoke via `mise run check:formal-verify` "
            "to provision the locked task-scoped JDK."
        )
    return found


def resolve_apalache_dir(
    apalache_override: str | None,
    which: Callable[[str], str | None],
) -> Path:
    if apalache_override is not None:
        if not apalache_override.strip():
            raise FormalVerifyError("--apalache-dir must not be empty.")
        resolved = Path(apalache_override).resolve()
        binary = resolved / "bin" / "apalache-mc"
        if not binary.is_file():
            raise FormalVerifyError(f"Apalache binary not found under --apalache-dir: {binary}")
        return resolved

    found = which("apalache-mc")
    if not found:
        raise FormalVerifyError(
            "`apalache-mc` executable was not found in PATH. Invoke via `mise run check:formal-verify` "
            "to provision the locked task-scoped Apalache distribution."
        )
    return Path(found).resolve().parent.parent


def allocate_ephemeral_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _format_failure_output(proc: subprocess.CompletedProcess[str]) -> str:
    chunks: list[str] = []
    if proc.stdout.strip():
        chunks.append(proc.stdout.strip())
    if proc.stderr.strip():
        chunks.append(proc.stderr.strip())
    return "\n".join(chunks)


def _run_case(
    quint_bin: str,
    spec_path: Path,
    rel_path: str,
    case: VerificationCase,
    apalache_version: str,
    server_endpoint: str,
    work_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> None:
    cmd = [
        quint_bin,
        "verify",
        str(spec_path.resolve()),
        f"--backend={DEFAULT_BACKEND}",
        f"--main={case.main_module}",
        f"--apalache-version={apalache_version}",
        f"--server-endpoint={server_endpoint}",
        "--invariants",
        *case.invariants,
    ]
    proc = runner(cmd, capture_output=True, text=True, cwd=str(work_dir), env=dict(env))
    combined = f"{proc.stdout}\n{proc.stderr}"

    if case.expect_violation is None:
        if (
            proc.returncode != 0
            or "[ok] No violation found" not in proc.stdout
            or "Model checking completed. No error has been found." not in combined
        ):
            detail = _format_failure_output(proc)
            raise FormalVerifyError(
                f"quint verify failed for {rel_path} [{case.name}] (exit={proc.returncode}):\n{detail}"
            )
        return

    expected = case.expect_violation
    has_tlc_violation = "Invariant q_inv is violated" in combined or "error: found a counterexample" in combined
    if proc.returncode == 0:
        detail = _format_failure_output(proc)
        raise FormalVerifyError(
            f"quint verify unexpectedly passed for {rel_path} [{case.name}] "
            f"(expected violation of {expected}):\n{detail}"
        )
    if "[violation]" not in combined or not has_tlc_violation:
        detail = _format_failure_output(proc)
        raise FormalVerifyError(
            f"quint verify failed for {rel_path} [{case.name}] without expected "
            f"{expected} TLC violation (exit={proc.returncode}):\n{detail}"
        )


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    suites: Sequence[FormalVerifySuite] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    which: Callable[[str], str | None] = shutil.which,
    base_env: Mapping[str, str] | None = None,
    port_allocator: Callable[[], int] = allocate_ephemeral_port,
) -> int:
    try:
        options = options_from_env(environ)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir

    try:
        quint_bin = resolve_quint_binary(options.quint_path, which)
        resolve_java_binary(which)
        apalache_dir = resolve_apalache_dir(options.apalache_dir, which)
    except FormalVerifyError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    if suites is None:
        try:
            active_suites: Sequence[FormalVerifySuite] = load_verify_suites(resolved_root)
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

    selected_suites = active_suites
    if options.spec_filter is not None:
        selected_suites = tuple(s for s in active_suites if options.spec_filter in s.rel_path)
        if not selected_suites:
            print(f"Error: No registered Quint specification matched --spec={options.spec_filter!r}.", file=sys.stderr)
            return 1

    total_cases = 0
    try:
        with tempfile.TemporaryDirectory(prefix="phaslit-quint-tlc-") as tmp_root:
            tmp_path = Path(tmp_root)
            quint_home = tmp_path / "quint-home"
            dist_dir = quint_home / f"apalache-dist-{options.apalache_version}"
            dist_dir.mkdir(parents=True, exist_ok=True)
            (dist_dir / "apalache").symlink_to(apalache_dir)

            work_dir = tmp_path / "work"
            work_dir.mkdir(parents=True, exist_ok=True)

            env = dict(os.environ if base_env is None else base_env)
            env["QUINT_HOME"] = str(quint_home)

            for suite in selected_suites:
                spec_path = resolved_root / suite.rel_path
                for case in suite.cases:
                    server_endpoint = f"localhost:{port_allocator()}"
                    print(f"Verifying {suite.rel_path} [{case.name}] ({case.main_module})...", flush=True)
                    _run_case(
                        quint_bin,
                        spec_path,
                        suite.rel_path,
                        case,
                        options.apalache_version,
                        server_endpoint,
                        work_dir,
                        env,
                        runner,
                    )
                    total_cases += 1
    except FormalVerifyError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(
        f"OK: TLC model checking passed (specs: {len(selected_suites)}, cases: {total_cases}, "
        f"backend: {DEFAULT_BACKEND}, apalache: {options.apalache_version})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
