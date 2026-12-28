#!/usr/bin/env python3
# MISE description="Format Swift source code with swift-format"
# USAGE arg "[paths]..." help="Optional target Swift files or directories"
"""Run `swift format format --in-place` on specified files or default Swift targets."""

from __future__ import annotations

import subprocess
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_list

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

DEFAULT_TARGETS: tuple[str, ...] = ("Sources", "Tests", "Package.swift")


def build_format_command(args: Sequence[str], root_dir: Path) -> list[str]:
    if args:
        return ["swift", "format", "format", "--in-place", *args]
    return [
        "swift",
        "format",
        "format",
        "--in-place",
        "-r",
        *[str(root_dir / target) for target in DEFAULT_TARGETS],
    ]


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    args = usage_list("paths", environ=environ)
    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    cmd = build_format_command(args, resolved_root)
    return int(runner(cmd).returncode)


if __name__ == "__main__":
    raise SystemExit(main())
