#!/usr/bin/env python3
# MISE description="Build and ad-hoc sign the Phaslit.app bundle (debug or release)"
# USAGE flag "--configuration <config>" help="Build configuration" default="release" {
# USAGE   choices "debug" "release"
# USAGE }
# USAGE flag "--scratch-path <path>" help="Override SwiftPM scratch directory"
"""Build and assemble the ad-hoc signed Phaslit.app macOS bundle."""

from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

APP_NAME = "Phaslit"
PRODUCT_NAME = "PhaslitApp"
APP_ICON_NAME = "AppIcon"
LOCALIZATION_BUNDLE_NAME = "Phaslit_PhaslitLocalization.bundle"
BASE_LOCALIZATION = "en"
INFO_PLIST_STRINGS_NAME = "InfoPlist.strings"
MIN_MACOS_DEPLOYMENT_TARGET = "14.2"
VALID_CONFIGURATIONS: frozenset[str] = frozenset({"debug", "release"})
SDK_VERSION_PATTERN = re.compile(r"\d+(?:\.\d+){1,2}")
LC_BUILD_VERSION_MINOS_PATTERN = re.compile(r"^\s*minos\s+(\S+)\s*$")
LC_BUILD_VERSION_SDK_PATTERN = re.compile(r"^\s*sdk\s+(\S+)\s*$")


def resolve_macos_sdk_version(
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> str | None:
    """Resolve the active macOS SDK version string via xcrun."""
    try:
        res = runner(
            ["xcrun", "--sdk", "macosx", "--show-sdk-version"],
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        print(f"Error: Failed to invoke xcrun to resolve macOS SDK version: {exc}", file=sys.stderr)
        return None
    if res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip() or f"exit code {res.returncode}"
        print(f"Error: Failed to resolve macOS SDK version via xcrun: {detail}", file=sys.stderr)
        return None
    version = res.stdout.strip()
    if not version or SDK_VERSION_PATTERN.fullmatch(version) is None:
        print(
            f"Error: Unexpected macOS SDK version reported by xcrun: '{version}'.",
            file=sys.stderr,
        )
        return None
    return version


def normalize_version_tuple(version: str) -> tuple[int, int, int]:
    """Normalize a 2- or 3-component dotted version string to a 3-integer tuple."""
    parts = [int(part) for part in version.strip().split(".")]
    while len(parts) < 3:
        parts.append(0)
    return (parts[0], parts[1], parts[2])


def parse_lc_build_version(otool_output: str) -> tuple[str, str] | None:
    """Extract (minos, sdk) version strings from the LC_BUILD_VERSION section of otool -l output."""
    in_block = False
    minos: str | None = None
    sdk: str | None = None
    for line in otool_output.splitlines():
        stripped = line.strip()
        if stripped.startswith("cmd "):
            if in_block:
                break
            in_block = stripped == "cmd LC_BUILD_VERSION"
            continue
        if not in_block:
            continue
        minos_match = LC_BUILD_VERSION_MINOS_PATTERN.match(line)
        if minos_match:
            minos = minos_match.group(1)
            continue
        sdk_match = LC_BUILD_VERSION_SDK_PATTERN.match(line)
        if sdk_match:
            sdk = sdk_match.group(1)
    if minos is None or sdk is None:
        return None
    return (minos, sdk)


def verify_executable_build_version(
    executable: Path,
    *,
    expected_minos: str,
    expected_sdk: str,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    """Verify that the built Mach-O records expected minos and sdk versions in LC_BUILD_VERSION."""
    try:
        res = runner(
            ["otool", "-l", str(executable)],
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        print(f"Error: Failed to invoke otool to inspect {executable}: {exc}", file=sys.stderr)
        return 1
    if res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip() or f"exit code {res.returncode}"
        print(f"Error: otool -l failed for {executable}: {detail}", file=sys.stderr)
        return 1
    parsed = parse_lc_build_version(res.stdout)
    if parsed is None:
        print(f"Error: LC_BUILD_VERSION (minos/sdk) not found in {executable}.", file=sys.stderr)
        return 1
    actual_minos, actual_sdk = parsed
    if normalize_version_tuple(actual_minos) != normalize_version_tuple(expected_minos) or normalize_version_tuple(
        actual_sdk
    ) != normalize_version_tuple(expected_sdk):
        print(
            f"Error: Unexpected LC_BUILD_VERSION in {executable}: "
            f"minos={actual_minos} sdk={actual_sdk} (expected minos={expected_minos} sdk={expected_sdk}).",
            file=sys.stderr,
        )
        return 1
    return 0


def configuration_from_env(environ: Mapping[str, str] | None = None) -> str:
    configuration = usage_str("configuration", default="release", environ=environ) or "release"
    if configuration not in VALID_CONFIGURATIONS:
        print(f"Error: Invalid build configuration '{configuration}'. Expected debug or release.", file=sys.stderr)
        raise SystemExit(1)
    return configuration


def resolve_scratch_path(root_dir: Path, scratch_path: str | None) -> str | None:
    if not scratch_path:
        return None
    candidate = Path(scratch_path)
    return str(candidate if candidate.is_absolute() else root_dir / candidate)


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


def discover_lproj_dirs(resources_src_dir: Path) -> list[Path]:
    if not resources_src_dir.is_dir():
        return []
    return sorted((path for path in resources_src_dir.glob("*.lproj") if path.is_dir()), key=lambda p: p.name)


def assemble_app_bundle(
    executable_src: Path,
    info_plist_src: Path,
    license_src: Path,
    app_bundle: Path,
    *,
    localization_bundle_src: Path | None = None,
    lproj_dirs: Sequence[Path] = (),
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
    if localization_bundle_src is not None:
        shutil.copytree(localization_bundle_src, resources_dir / localization_bundle_src.name)
    for lproj_dir in lproj_dirs:
        shutil.copytree(lproj_dir, resources_dir / lproj_dir.name)
    (contents_dir / "PkgInfo").write_bytes(b"APPL????")
    return app_bundle


def main(
    *,
    environ: Mapping[str, str] | None = None,
    root_dir: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    try:
        configuration = configuration_from_env(environ)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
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

    lproj_dirs = discover_lproj_dirs(resources_src_dir)
    if not any(path.name == f"{BASE_LOCALIZATION}.lproj" for path in lproj_dirs):
        print(
            f"Error: Base localization directory ({BASE_LOCALIZATION}.lproj) not found under {resources_src_dir}",
            file=sys.stderr,
        )
        return 1
    for lproj_dir in lproj_dirs:
        if not (lproj_dir / INFO_PLIST_STRINGS_NAME).is_file():
            print(
                f"Error: {INFO_PLIST_STRINGS_NAME} not found in {lproj_dir}",
                file=sys.stderr,
            )
            return 1

    sdk_version = resolve_macos_sdk_version(runner=runner)
    if sdk_version is None:
        return 1

    print(f"==> Building {PRODUCT_NAME} ({configuration}, minos={MIN_MACOS_DEPLOYMENT_TARGET}, sdk={sdk_version})...")
    scratch_args: list[str] = []
    resolved_scratch = resolve_scratch_path(resolved_root, usage_str("scratch_path", environ=environ))
    if resolved_scratch is not None:
        scratch_args = ["--scratch-path", resolved_scratch]

    build_res = runner(
        [
            "swift",
            "build",
            "--package-path",
            str(resolved_root),
            *scratch_args,
            "-c",
            configuration,
            "--product",
            PRODUCT_NAME,
            "-Xlinker",
            "-platform_version",
            "-Xlinker",
            "macos",
            "-Xlinker",
            MIN_MACOS_DEPLOYMENT_TARGET,
            "-Xlinker",
            sdk_version,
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
            *scratch_args,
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

    build_version_code = verify_executable_build_version(
        executable_src,
        expected_minos=MIN_MACOS_DEPLOYMENT_TARGET,
        expected_sdk=sdk_version,
        runner=runner,
    )
    if build_version_code != 0:
        return build_version_code

    localization_bundle_src = bin_dir / LOCALIZATION_BUNDLE_NAME
    if not localization_bundle_src.is_dir():
        print(
            f"Error: Localization resource bundle not found at {localization_bundle_src}",
            file=sys.stderr,
        )
        return 1

    print(f"==> Assembling {app_bundle}...")
    assemble_app_bundle(
        executable_src,
        info_plist_src,
        license_src,
        app_bundle,
        localization_bundle_src=localization_bundle_src,
        lproj_dirs=lproj_dirs,
    )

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
