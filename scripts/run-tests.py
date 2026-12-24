#!/usr/bin/env python3
"""Run SwiftPM unit tests with explicit TestingMacros plugin path workaround."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence


@dataclass(frozen=True)
class SanitizerPreset:
    name: str
    scratch_relpath: Path
    swift_test_args: tuple[str, ...]
    env_var: str
    default_options: str


SANITIZER_PRESETS: dict[str, SanitizerPreset] = {
    "asan": SanitizerPreset(
        name="asan",
        scratch_relpath=Path(".build") / "sanitizers" / "asan",
        swift_test_args=(
            "--sanitize=address",
            "-Xcc",
            "-fsanitize=undefined",
            "-Xcc",
            "-fno-sanitize-recover=undefined",
        ),
        env_var="ASAN_OPTIONS",
        default_options="halt_on_error=1",
    ),
    "tsan": SanitizerPreset(
        name="tsan",
        scratch_relpath=Path(".build") / "sanitizers" / "tsan",
        swift_test_args=("--sanitize=thread",),
        env_var="TSAN_OPTIONS",
        default_options="halt_on_error=1",
    ),
}


def parse_args(argv: Sequence[str]) -> tuple[str | None, list[str]]:
    """Split wrapper options (--sanitizer) from pass-through swift test args."""
    sanitizer: str | None = None
    extra_args: list[str] = []

    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--":
            extra_args.extend(argv[idx + 1 :])
            break
        if arg == "--sanitizer":
            if idx + 1 >= len(argv):
                raise ValueError("--sanitizer requires a value (asan, tsan).")
            sanitizer = argv[idx + 1]
            idx += 2
            continue
        if arg.startswith("--sanitizer="):
            sanitizer = arg.split("=", 1)[1]
            idx += 1
            continue
        extra_args.append(arg)
        idx += 1

    if sanitizer is not None and sanitizer not in SANITIZER_PRESETS:
        supported = ", ".join(sorted(SANITIZER_PRESETS))
        raise ValueError(f"Unsupported sanitizer '{sanitizer}'. Supported values: {supported}.")

    return sanitizer, extra_args


def has_scratch_path_arg(extra_args: Sequence[str]) -> bool:
    """Return True when extra arguments already specify --scratch-path."""
    return any(arg == "--scratch-path" or arg.startswith("--scratch-path=") for arg in extra_args)


def build_sanitizer_env(
    sanitizer: str | None,
    base_env: Mapping[str, str] | None = None,
) -> dict[str, str] | None:
    """Build environment variables with halt_on_error=1 for the selected sanitizer."""
    if sanitizer is None:
        return None
    preset = SANITIZER_PRESETS[sanitizer]
    env = dict(os.environ if base_env is None else base_env)
    existing = env.get(preset.env_var, "").strip()
    env[preset.env_var] = f"{preset.default_options}:{existing}" if existing else preset.default_options
    return env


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
    sanitizer: str | None = None,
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

    if sanitizer is not None:
        preset = SANITIZER_PRESETS[sanitizer]
        if not has_scratch_path_arg(extra_args):
            args.extend(["--scratch-path", str(root_dir / preset.scratch_relpath)])
        args.extend(preset.swift_test_args)

    args.extend(extra_args)
    return args


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    which: Callable[[str], str | None] = shutil.which,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    try:
        sanitizer, extra_args = parse_args(raw_argv)
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    swiftc_path = find_swiftc(which=which, runner=runner)
    cmd = build_swift_test_command(
        resolved_root,
        extra_args,
        swiftc_path=swiftc_path,
        sanitizer=sanitizer,
    )
    env = build_sanitizer_env(sanitizer, base_env=environ)
    result = runner(cmd) if env is None else runner(cmd, env=env)
    return int(result.returncode)


if __name__ == "__main__":
    raise SystemExit(main())
