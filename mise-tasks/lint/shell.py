#!/usr/bin/env python3
# MISE description="Lint shell scripts with shellcheck"
# USAGE arg "[paths]..." help="Optional target shell script files"
"""Run shellcheck on provided shell scripts or all repository *.sh files."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_list

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping

PRUNED_DIRS: frozenset[str] = frozenset({".git", ".build"})
ROOT_PRUNED_DIRS: frozenset[str] = frozenset({"build"})


def discover_shell_scripts(root_dir: Path) -> list[Path]:
    found: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root_dir):
        current = Path(dirpath)
        is_root = current == root_dir
        dirnames[:] = sorted(d for d in dirnames if d not in PRUNED_DIRS and not (is_root and d in ROOT_PRUNED_DIRS))
        found.extend(current / filename for filename in sorted(filenames) if filename.endswith(".sh"))
    return found


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    args = usage_list("paths", environ=environ)
    if args:
        return int(runner(["shellcheck", *args]).returncode)

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    sh_files = discover_shell_scripts(resolved_root)
    if not sh_files:
        print("No shell scripts found; skipping shellcheck.")
        return 0

    return int(runner(["shellcheck", *[str(p) for p in sh_files]]).returncode)


if __name__ == "__main__":
    raise SystemExit(main())
