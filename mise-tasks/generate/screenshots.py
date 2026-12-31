#!/usr/bin/env python3
# MISE description="Regenerate Retina README screenshots (en/ja) via offscreen SwiftUI rendering"
# USAGE flag "--output-dir <dir>" help="Root output directory for <locale>/ PNGs (default: docs/images)"
"""Generate deterministic Retina (2x) README screenshots for every supported locale."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.swift_test_runner import build_swift_test_command, find_swiftc
from _lib.usage_env import usage_path

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping

LOCALES: tuple[str, ...] = ("ja", "en")

EXPECTED_FILES: tuple[str, ...] = (
    "phaslit-main-dark.png",
    "phaslit-main-light.png",
    "phaslit-file-playback-dark.png",
    "phaslit-file-playback-light.png",
)


def expected_relative_paths() -> tuple[Path, ...]:
    return tuple(Path(locale) / filename for locale in LOCALES for filename in EXPECTED_FILES)


def output_dir_from_env(default_output_dir: Path, environ: Mapping[str, str] | None = None) -> Path:
    return usage_path("output_dir", default=default_output_dir, environ=environ) or default_output_dir


def verify_generated_files(output_dir: Path) -> list[tuple[Path, int]]:
    results: list[tuple[Path, int]] = []
    for rel_path in expected_relative_paths():
        target = output_dir / rel_path
        if not target.is_file():
            raise FileNotFoundError(f"Expected screenshot was not created: {target}")
        size = target.stat().st_size
        if size <= 0:
            raise ValueError(f"Generated screenshot is empty: {target}")
        results.append((target, size))
    return results


def main(
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    output_dir = output_dir_from_env(resolved_root / "docs" / "images", environ)
    output_dir.mkdir(parents=True, exist_ok=True)

    print(f"==> Generating README screenshots into {output_dir}...")
    env = dict(os.environ if environ is None else environ)
    env["PHASLIT_SCREENSHOT_OUTPUT_DIR"] = str(output_dir)

    cmd = build_swift_test_command(
        resolved_root,
        ["--filter", "ReadmeScreenshotGeneratorTests"],
        swiftc_path=find_swiftc(runner=runner),
    )
    result = runner(cmd, env=env)
    if result.returncode != 0:
        return int(result.returncode)

    print("==> Generated files:")
    try:
        generated = verify_generated_files(output_dir)
    except (FileNotFoundError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    for target, size_bytes in generated:
        print(f"  - {target} ({size_bytes} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
