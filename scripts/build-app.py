#!/usr/bin/env python3
"""Build and assemble the ad-hoc signed Phaslit.app macOS bundle."""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Sequence

APP_NAME = "Phaslit"
PRODUCT_NAME = "PhaslitApp"
APP_ICON_NAME = "AppIcon"
MIN_MACOS_DEPLOYMENT_TARGET = "14.2"
VALID_CONFIGURATIONS: frozenset[str] = frozenset({"debug", "release"})

USAGE_TEXT = """\
Usage: python3 scripts/build-app.py [debug|release]

Builds PhaslitApp via SwiftPM, assembles build/Phaslit.app (including Liquid
Glass Assets.car when actool is available, compatibility AppIcon.icns, and
LICENSE), and applies ad-hoc code signing with strict verification.
"""


def parse_args(argv: Sequence[str]) -> str:
    if len(argv) == 0:
        return "release"
    if len(argv) == 1 and argv[0] in ("-h", "--help"):
        print(USAGE_TEXT, end="")
        raise SystemExit(0)
    if len(argv) == 1 and argv[0] in VALID_CONFIGURATIONS:
        return argv[0]
    print("Usage: python3 scripts/build-app.py [debug|release]", file=sys.stderr)
    raise SystemExit(1)


def is_actool_available(
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> bool:
    try:
        res = runner(
            ["xcrun", "--find", "actool"],
            capture_output=True,
            text=True,
        )
    except OSError:
        return False
    return res.returncode == 0


def compile_app_icon_with_actool(
    icon_bundle_src: Path,
    resources_dir: Path,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    with tempfile.TemporaryDirectory() as tmp_dir:
        partial_plist = Path(tmp_dir) / "assetcatalog_generated_info.plist"
        res = runner(
            [
                "xcrun",
                "actool",
                str(icon_bundle_src),
                "--compile",
                str(resources_dir),
                "--output-format",
                "human-readable-text",
                "--notices",
                "--warnings",
                "--output-partial-info-plist",
                str(partial_plist),
                "--app-icon",
                APP_ICON_NAME,
                "--include-all-app-icons",
                "--enable-on-demand-resources",
                "NO",
                "--development-region",
                "en",
                "--platform",
                "macosx",
                "--target-device",
                "mac",
                "--minimum-deployment-target",
                MIN_MACOS_DEPLOYMENT_TARGET,
            ]
        )
    if res.returncode != 0:
        return int(res.returncode)
    assets_car = resources_dir / "Assets.car"
    if not assets_car.is_file():
        print(
            f"Error: actool succeeded but Assets.car was not generated at {assets_car}",
            file=sys.stderr,
        )
        return 1
    return 0


def install_app_icons(
    app_icon_bundle_src: Path,
    app_icon_icns_src: Path,
    resources_dir: Path,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    if is_actool_available(runner=runner):
        print(f"==> Compiling {app_icon_bundle_src.name} with actool...")
        compile_code = compile_app_icon_with_actool(
            app_icon_bundle_src,
            resources_dir,
            runner=runner,
        )
        if compile_code != 0:
            return compile_code
    else:
        print(
            "==> actool not available (Command Line Tools only); "
            f"using compatibility {app_icon_icns_src.name} fallback..."
        )

    shutil.copy2(app_icon_icns_src, resources_dir / f"{APP_ICON_NAME}.icns")
    return 0


def assemble_app_bundle(
    executable_src: Path,
    info_plist_src: Path,
    license_src: Path,
    app_bundle: Path,
) -> Path:
    contents_dir = app_bundle / "Contents"
    macos_dir = contents_dir / "MacOS"
    resources_dir = contents_dir / "Resources"

    if app_bundle.exists():
        shutil.rmtree(app_bundle)
    macos_dir.mkdir(parents=True, exist_ok=True)
    resources_dir.mkdir(parents=True, exist_ok=True)

    app_executable = macos_dir / APP_NAME
    shutil.copy2(executable_src, app_executable)
    app_executable.chmod(app_executable.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    shutil.copy2(info_plist_src, contents_dir / "Info.plist")
    shutil.copy2(license_src, resources_dir / "LICENSE")
    (contents_dir / "PkgInfo").write_bytes(b"APPL????")
    return app_bundle


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    try:
        configuration = parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    resources_src_dir = resolved_root / "Resources"
    info_plist_src = resources_src_dir / "Info.plist"
    license_src = resolved_root / "LICENSE"
    app_icon_bundle_src = resources_src_dir / f"{APP_ICON_NAME}.icon"
    app_icon_icns_src = resources_src_dir / f"{APP_ICON_NAME}.icns"
    app_bundle = resolved_root / "build" / f"{APP_NAME}.app"

    if not info_plist_src.is_file():
        print(f"Error: Info.plist not found at {info_plist_src}", file=sys.stderr)
        return 1
    if not license_src.is_file():
        print(f"Error: LICENSE not found at {license_src}", file=sys.stderr)
        return 1
    if not (app_icon_bundle_src / "icon.json").is_file():
        print(
            f"Error: Icon Composer bundle not found at {app_icon_bundle_src}",
            file=sys.stderr,
        )
        return 1
    if not app_icon_icns_src.is_file():
        print(
            f"Error: Compatibility icon not found at {app_icon_icns_src}",
            file=sys.stderr,
        )
        return 1

    print(f"==> Building {PRODUCT_NAME} ({configuration})...")
    build_res = runner(
        [
            "swift",
            "build",
            "--package-path",
            str(resolved_root),
            "-c",
            configuration,
            "--product",
            PRODUCT_NAME,
        ]
    )
    if build_res.returncode != 0:
        return int(build_res.returncode)

    bin_path_res = runner(
        [
            "swift",
            "build",
            "--package-path",
            str(resolved_root),
            "-c",
            configuration,
            "--show-bin-path",
        ],
        capture_output=True,
        text=True,
    )
    if bin_path_res.returncode != 0:
        if bin_path_res.stderr:
            print(bin_path_res.stderr, end="", file=sys.stderr)
        return int(bin_path_res.returncode)

    bin_dir = Path(bin_path_res.stdout.strip())
    executable_src = bin_dir / PRODUCT_NAME
    if not (executable_src.is_file() and os.access(executable_src, os.X_OK)):
        print(f"Error: Built executable not found at {executable_src}", file=sys.stderr)
        return 1

    print(f"==> Assembling {app_bundle}...")
    assemble_app_bundle(executable_src, info_plist_src, license_src, app_bundle)

    icon_code = install_app_icons(
        app_icon_bundle_src,
        app_icon_icns_src,
        app_bundle / "Contents" / "Resources",
        runner=runner,
    )
    if icon_code != 0:
        return icon_code

    print(f"==> Ad-hoc signing {app_bundle}...")
    sign_res = runner(["codesign", "--force", "--deep", "--sign", "-", str(app_bundle)])
    if sign_res.returncode != 0:
        return int(sign_res.returncode)

    verify_res = runner(["codesign", "--verify", "--strict", "--verbose=2", str(app_bundle)])
    if verify_res.returncode != 0:
        return int(verify_res.returncode)

    print(f"==> Done: {app_bundle}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
