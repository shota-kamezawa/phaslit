#!/usr/bin/env python3
"""Generate deterministic Retina (2x) README screenshots."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

EXPECTED_FILES: tuple[str, ...] = (
    "phaslit-main-dark.png",
    "phaslit-main-light.png",
    "phaslit-file-playback-dark.png",
    "phaslit-file-playback-light.png",
)

USAGE_TEXT = """\
Usage: python3 scripts/generate-screenshots.py [--output-dir <dir>]

Generates deterministic Retina (2x) README screenshots by rendering SwiftUI
ContentView offscreen with synthetic 2D stereo spectrum data and mock audio state.

Options:
  --output-dir <dir>  Destination directory for PNG files (default: docs/images).
  -h, --help          Show this help message.
"""


def parse_args(argv: Sequence[str], default_output_dir: Path) -> Path:
    output_dir = default_output_dir
    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--output-dir":
            if idx + 1 >= len(argv):
                print("Error: --output-dir requires a directory path.", file=sys.stderr)
                raise SystemExit(2)
            output_dir = Path(argv[idx + 1])
            idx += 2
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        else:
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            print(
                "Usage: python3 scripts/generate-screenshots.py [--output-dir <dir>]",
                file=sys.stderr,
            )
            raise SystemExit(2)
    return output_dir


def verify_generated_files(output_dir: Path) -> list[tuple[Path, int]]:
    results: list[tuple[Path, int]] = []
    for filename in EXPECTED_FILES:
        target = output_dir / filename
        if not target.is_file():
            raise FileNotFoundError(f"Expected screenshot was not created: {target}")
        results.append((target, target.stat().st_size))
    return results


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    try:
        output_dir = parse_args(
            sys.argv[1:] if argv is None else argv,
            resolved_root / "docs" / "images",
        )
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    output_dir.mkdir(parents=True, exist_ok=True)

    print(f"==> Generating README screenshots into {output_dir}...")
    env = dict(os.environ if environ is None else environ)
    env["PHASLIT_SCREENSHOT_OUTPUT_DIR"] = str(output_dir)

    run_tests_script = resolved_root / "scripts" / "run-tests.py"
    result = runner(
        [
            sys.executable,
            str(run_tests_script),
            "--filter",
            "ReadmeScreenshotGeneratorTests",
        ],
        env=env,
    )
    if result.returncode != 0:
        return int(result.returncode)

    print("==> Generated files:")
    try:
        generated = verify_generated_files(output_dir)
    except FileNotFoundError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    for target, size_bytes in generated:
        print(f"  - {target} ({size_bytes} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
