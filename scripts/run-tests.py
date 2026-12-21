#!/usr/bin/env python3
"""Run SwiftPM unit tests with explicit TestingMacros plugin path workaround."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence


def find_swiftc(
    *,
    which: Callable[[str], str | None] = shutil.which,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> Path | None:
    if which("xcrun") is not None:
        try:
            proc = runner(
                ["xcrun", "--find", "swiftc"],
                capture_output=True,
                text=True,
            )
            if proc.returncode == 0:
                candidate = proc.stdout.strip()
                if candidate:
                    return Path(candidate)
        except OSError:
            pass

    swiftc = which("swiftc")
    return Path(swiftc) if swiftc else None


def build_swift_test_command(
    root_dir: Path,
    extra_args: Sequence[str] = (),
    *,
    swiftc_path: Path | None = None,
) -> list[str]:
    args: list[str] = ["swift", "test", "--package-path", str(root_dir)]

    # Work around a Swift 6.4+ Swift Build bug on macOS Command Line Tools where
    # TOOLCHAINS non-deterministically resolves to com.apple.dt.toolchain.XcodeDefault
    # instead of org.swift.CommandLineTools, omitting the TestingMacros plugin path.
    if swiftc_path is not None:
        toolchain_usr = swiftc_path.parent.parent.resolve()
        testing_plugin_dir = toolchain_usr / "lib" / "swift" / "host" / "plugins" / "testing"
        plugin_server = toolchain_usr / "bin" / "swift-plugin-server"

        if testing_plugin_dir.is_dir():
            if plugin_server.is_file() and os.access(plugin_server, os.X_OK):
                args.extend(
                    [
                        "-Xswiftc",
                        "-external-plugin-path",
                        "-Xswiftc",
                        f"{testing_plugin_dir}#{plugin_server}",
                    ]
                )
            else:
                args.extend(
                    [
                        "-Xswiftc",
                        "-plugin-path",
                        "-Xswiftc",
                        str(testing_plugin_dir),
                    ]
                )

    args.extend(extra_args)
    return args


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    which: Callable[[str], str | None] = shutil.which,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    extra_args = list(sys.argv[1:] if argv is None else argv)
    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    swiftc_path = find_swiftc(which=which, runner=runner)
    cmd = build_swift_test_command(resolved_root, extra_args, swiftc_path=swiftc_path)
    result = runner(cmd)
    return int(result.returncode)


if __name__ == "__main__":
    raise SystemExit(main())
