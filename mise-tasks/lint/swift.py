#!/usr/bin/env python3
# MISE description="Lint and check formatting of Swift sources with swift-format"
# USAGE arg "[paths]..." help="Optional target Swift files or directories"
"""Run `swift format lint --strict` and read-only format drift checks on Swift targets."""

from __future__ import annotations

import difflib
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import TYPE_CHECKING, TextIO

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_list

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

DEFAULT_TARGETS: tuple[str, ...] = ("Sources", "Tests", "Package.swift")


def build_lint_command(args: Sequence[str], root_dir: Path) -> list[str]:
    if args:
        return ["swift", "format", "lint", "--strict", *args]
    return [
        "swift",
        "format",
        "lint",
        "--strict",
        "-r",
        *[str(root_dir / target) for target in DEFAULT_TARGETS],
    ]


def discover_swift_files(args: Sequence[str], root_dir: Path) -> list[Path]:
    files: list[Path] = []
    if args:
        for arg in args:
            path = Path(arg)
            if path.is_dir():
                files.extend(sorted(path.rglob("*.swift")))
            else:
                files.append(path)
        return files

    for target in DEFAULT_TARGETS:
        path = root_dir / target
        if path.is_dir():
            files.extend(sorted(path.rglob("*.swift")))
        elif path.is_file():
            files.append(path)
    return files


def check_file_formatting(
    file_path: Path,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> tuple[Path, int, str | None, str]:
    try:
        original = file_path.read_text(encoding="utf-8")
    except OSError as exc:
        return (file_path, 1, None, str(exc))

    proc = runner(
        ["swift", "format", "format", str(file_path)],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        err_msg = proc.stderr or f"swift format failed (exit {proc.returncode})"
        return (file_path, int(proc.returncode), None, err_msg)

    if proc.stdout != original:
        diff_text = "".join(
            difflib.unified_diff(
                original.splitlines(keepends=True),
                proc.stdout.splitlines(keepends=True),
                fromfile=str(file_path),
                tofile=f"{file_path} (formatted)",
            )
        )
        return (file_path, 1, diff_text, "")

    return (file_path, 0, None, "")


def check_formatting(
    files: Sequence[Path],
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    stderr: TextIO | None = None,
) -> int:
    err_stream = sys.stderr if stderr is None else stderr
    if not files:
        return 0

    if len(files) == 1:
        results = [check_file_formatting(files[0], runner=runner)]
    else:
        with ThreadPoolExecutor() as executor:
            results = list(executor.map(lambda path: check_file_formatting(path, runner=runner), files))

    drifted_files: list[Path] = []
    exit_code = 0
    for path, code, diff_text, err_msg in results:
        if code != 0:
            if exit_code == 0:
                exit_code = code
            if diff_text is not None:
                drifted_files.append(path)
                err_stream.write(diff_text)
            else:
                err_stream.write(f"Error formatting {path}: {err_msg}\n")

    if drifted_files:
        err_stream.write(
            f"Swift formatting drift detected in {len(drifted_files)} file(s). Run 'mise run format:swift' to fix.\n"
        )

    return exit_code


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    stderr: TextIO | None = None,
) -> int:
    args = usage_list("paths", environ=environ)
    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    lint_code = int(runner(build_lint_command(args, resolved_root)).returncode)
    swift_files = discover_swift_files(args, resolved_root)
    format_code = check_formatting(swift_files, runner=runner, stderr=stderr)
    return lint_code if lint_code != 0 else format_code


if __name__ == "__main__":
    raise SystemExit(main())
