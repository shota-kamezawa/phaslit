#!/usr/bin/env python3
"""Run shellcheck on provided shell scripts or all repository *.sh files."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

PRUNED_DIRS: frozenset[str] = frozenset({".git", ".build", "build"})


def discover_shell_scripts(root_dir: Path) -> list[Path]:
    found: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root_dir):
        dirnames[:] = sorted(d for d in dirnames if d not in PRUNED_DIRS)
        found.extend(Path(dirpath) / filename for filename in sorted(filenames) if filename.endswith(".sh"))
    return found


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if args:
        return int(runner(["shellcheck", *args]).returncode)

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    sh_files = discover_shell_scripts(resolved_root)
    if not sh_files:
        print("No shell scripts found; skipping shellcheck.")
        return 0

    return int(runner(["shellcheck", *[str(p) for p in sh_files]]).returncode)


if __name__ == "__main__":
    raise SystemExit(main())
