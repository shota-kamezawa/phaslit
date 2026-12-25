#!/usr/bin/env python3
"""Lightweight compliance checks for Phaslit."""

from __future__ import annotations

import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Sequence

PRIVATE_API_PATTERN_STR = r"PrivateFrameworks|(^|[^A-Za-z0-9_])(dlopen|dlsym)([^A-Za-z0-9_]|$)"
PRIVATE_API_PATTERN = re.compile(PRIVATE_API_PATTERN_STR, re.ASCII)

AUDIO_EXTENSIONS: frozenset[str] = frozenset({".mp3", ".wav", ".m4a", ".flac", ".aiff", ".aac"})

SCAN_DIRS: tuple[str, ...] = ("Sources", "Resources")

USAGE_TEXT = """\
Usage: python3 scripts/check-compliance.py [--staged]

Lightweight compliance checks for Phaslit:
  1. Detects private API references (PrivateFrameworks / dlopen / dlsym) under Sources/ and Resources/.
  2. Detects committed or staged audio asset files (*.mp3, *.wav, *.m4a, *.flac, *.aiff, *.aac).

Options:
  --staged   Inspect git index / staged files (for pre-commit hooks).
  -h, --help Show this help message.
"""


class ComplianceError(Exception):
    pass


@dataclass(frozen=True)
class ComplianceOptions:
    mode: str = "repository"


def parse_args(argv: Sequence[str]) -> ComplianceOptions:
    mode = "repository"
    for arg in argv:
        if arg == "--staged":
            mode = "staged"
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        else:
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            print("Usage: python3 scripts/check-compliance.py [--staged]", file=sys.stderr)
            raise SystemExit(2)
    return ComplianceOptions(mode=mode)


def is_git_work_tree(root_dir: Path) -> bool:
    proc = subprocess.run(  # noqa: S603  # fixed git subcommand execution
        ["git", "-C", str(root_dir), "rev-parse", "--is-inside-work-tree"],  # noqa: S607  # uses git from PATH
        capture_output=True,
        text=True,
    )
    return proc.returncode == 0


def is_binary_bytes(data: bytes) -> bool:
    return b"\x00" in data[:8192]


def find_private_api_in_repository(root_dir: Path) -> list[str]:
    matches: list[str] = []
    for rel_dir in SCAN_DIRS:
        target_dir = root_dir / rel_dir
        if not target_dir.is_dir():
            continue
        files: list[Path] = []
        for dirpath, dirnames, filenames in os.walk(target_dir):
            dirnames.sort()
            files.extend(Path(dirpath) / filename for filename in sorted(filenames))
        for file_path in files:
            if file_path.is_symlink() and not file_path.is_file():
                continue
            try:
                raw = file_path.read_bytes()
            except OSError as exc:
                raise ComplianceError(f"Failed to read {file_path}: {exc}") from exc
            if is_binary_bytes(raw):
                continue
            text = raw.decode("utf-8", errors="replace")
            rel_path = file_path.relative_to(root_dir).as_posix()
            for lineno, line in enumerate(text.splitlines(), start=1):
                if PRIVATE_API_PATTERN.search(line):
                    matches.append(f"{rel_path}:{lineno}:{line}")
    return matches


def find_private_api_in_staged(root_dir: Path) -> list[str]:
    proc = subprocess.run(  # noqa: S603  # fixed git grep command execution
        [  # noqa: S607  # uses git from PATH
            "git",
            "-C",
            str(root_dir),
            "grep",
            "--cached",
            "-n",
            "-I",
            "-E",
            PRIVATE_API_PATTERN_STR,
            "--",
            *SCAN_DIRS,
        ],
        capture_output=True,
        text=True,
    )
    if proc.returncode == 0:
        return [line for line in proc.stdout.splitlines() if line]
    if proc.returncode == 1:
        return []
    output = (proc.stderr or proc.stdout).strip()
    raise ComplianceError(f"git grep failed (exit={proc.returncode}):\n{output}")


def is_audio_asset(path_str: str) -> bool:
    return Path(path_str).suffix.lower() in AUDIO_EXTENSIONS


def find_audio_assets(root_dir: Path, mode: str) -> list[str]:
    if mode == "staged":
        cmd = [
            "git",
            "-C",
            str(root_dir),
            "diff",
            "--cached",
            "--name-only",
            "--diff-filter=ACMR",
            "-z",
        ]
    else:
        cmd = ["git", "-C", str(root_dir), "ls-files", "-z"]

    proc = subprocess.run(cmd, capture_output=True)  # noqa: S603  # fixed git command execution
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise ComplianceError(f"git file listing failed (exit={proc.returncode}): {err}")

    files = [item.decode("utf-8", errors="surrogateescape") for item in proc.stdout.split(b"\x00") if item]
    return [f for f in files if is_audio_asset(f)]


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
) -> int:
    try:
        options = parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir

    if not is_git_work_tree(resolved_root):
        print(f"Error: {resolved_root} is not inside a git repository.", file=sys.stderr)
        return 1

    has_failure = False

    try:
        if options.mode == "staged":
            api_matches = find_private_api_in_staged(resolved_root)
        else:
            api_matches = find_private_api_in_repository(resolved_root)
    except ComplianceError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    if api_matches:
        if options.mode == "staged":
            print(
                "Error: Forbidden private API reference (PrivateFrameworks / dlopen / dlsym) "
                "detected in staged Sources/ or Resources/:",
                file=sys.stderr,
            )
        else:
            print(
                "Error: Forbidden private API reference (PrivateFrameworks / dlopen / dlsym) "
                "detected in Sources/ or Resources/:",
                file=sys.stderr,
            )
        for line in api_matches:
            print(line, file=sys.stderr)
        has_failure = True

    try:
        audio_matches = find_audio_assets(resolved_root, options.mode)
    except ComplianceError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    if audio_matches:
        if options.mode == "staged":
            print(
                "Error: Audio asset files are staged (committing real audio files is forbidden):",
                file=sys.stderr,
            )
        else:
            print(
                "Error: Audio asset files are tracked in the repository:",
                file=sys.stderr,
            )
        for file_path in audio_matches:
            print(f"  {file_path}", file=sys.stderr)
        has_failure = True

    if has_failure:
        return 1

    print(f"OK: compliance checks passed (mode: {options.mode})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
