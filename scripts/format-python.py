#!/usr/bin/env python3
"""Run `ruff check --fix-only` and `ruff format` on specified files or the repository."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence


def build_format_commands(args: Sequence[str], root_dir: Path) -> list[list[str]]:
    targets = list(args) if args else [str(root_dir)]
    return [
        ["ruff", "check", "--fix-only", *targets],
        ["ruff", "format", *targets],
    ]


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    exit_code = 0
    for cmd in build_format_commands(args, resolved_root):
        code = int(runner(cmd).returncode)
        if exit_code == 0 and code != 0:
            exit_code = code
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
