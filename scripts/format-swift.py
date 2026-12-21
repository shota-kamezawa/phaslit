#!/usr/bin/env python3
"""Run `swift format format --in-place` on specified files or default Swift targets."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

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
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    cmd = build_format_command(args, resolved_root)
    return int(runner(cmd).returncode)


if __name__ == "__main__":
    raise SystemExit(main())
