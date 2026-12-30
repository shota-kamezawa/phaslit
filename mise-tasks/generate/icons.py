#!/usr/bin/env python3
# MISE description="Regenerate README PNGs and compatibility AppIcon.icns from AppIcon.icon"
# USAGE flag "--icon <path>" help="Source Icon Composer .icon bundle (default: Resources/AppIcon.icon)"
# USAGE flag "--readme-dir <dir>" help="Destination directory for README PNGs (default: docs/images)"
# USAGE flag "--icns-output <path>" help="Destination path for compatibility .icns (default: Resources/AppIcon.icns)"
# USAGE flag "--ictool <path>" help="Path to Icon Composer ictool (overrides ICTOOL_PATH and xcode-select)"
# USAGE flag "--readme-only" help="Generate only README PNGs"
# USAGE flag "--icns-only" help="Generate only compatibility .icns"
"""Generate derived icon assets (README PNGs and compatibility .icns) from AppIcon.icon."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.usage_env import usage_bool, usage_path

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

README_ICON_SPECS: tuple[tuple[str, str], ...] = (
    ("phaslit-app-icon-light.png", "Default"),
    ("phaslit-app-icon-dark.png", "Dark"),
)
README_ICON_PIXEL_SIZE = 512

MASTER_ICON_POINT_SIZE = 512
MASTER_ICON_SCALE = 2

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
ICNS_SIGNATURE = b"icns"

ICON_COMPOSER_RELATIVE_ICTOOL = Path("Applications/Icon Composer.app/Contents/Executables/ictool")
FALLBACK_ICTOOL_PATHS: tuple[Path, ...] = (
    Path("/Applications/Icon Composer.app/Contents/Executables/ictool"),
    Path("/Applications/Xcode.app/Contents") / ICON_COMPOSER_RELATIVE_ICTOOL,
)

RENDER_README_ICON_SWIFT = """\
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 4, let pixelSize = Int(args[3]), pixelSize > 0 else {
    fputs("Usage: render_readme_icon <source.png> <output.png> <pixel_size>\\n", stderr)
    exit(2)
}

let srcURL = URL(fileURLWithPath: args[1])
let destURL = URL(fileURLWithPath: args[2])

guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
      let srcImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("Error: Failed to load source PNG at \\(srcURL.path)\\n", stderr)
    exit(1)
}

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

guard let ctx = CGContext(
    data: nil,
    width: pixelSize,
    height: pixelSize,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: bitmapInfo
) else {
    fputs("Error: Failed to create CGContext for README icon\\n", stderr)
    exit(1)
}

ctx.interpolationQuality = .high
ctx.draw(srcImage, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))

guard let resized = ctx.makeImage() else {
    fputs("Error: Failed to render README icon\\n", stderr)
    exit(1)
}

guard let dest = CGImageDestinationCreateWithURL(
    destURL as CFURL,
    UTType.png.identifier as CFString,
    1,
    nil
) else {
    fputs("Error: Failed to create PNG destination at \\(destURL.path)\\n", stderr)
    exit(1)
}

CGImageDestinationAddImage(dest, resized, nil)
guard CGImageDestinationFinalize(dest) else {
    fputs("Error: Failed to write README icon at \\(destURL.path)\\n", stderr)
    exit(1)
}
"""

RENDER_ICONSET_SWIFT = """\
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3 else {
    fputs("Usage: render_iconset <source.png> <output.iconset>\\n", stderr)
    exit(2)
}

let srcURL = URL(fileURLWithPath: args[1])
let outDir = URL(fileURLWithPath: args[2], isDirectory: true)

guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
      let srcImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("Error: Failed to load source PNG at \\(srcURL.path)\\n", stderr)
    exit(1)
}

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let canvasSize = 1024
let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

guard let masterCtx = CGContext(
    data: nil,
    width: canvasSize,
    height: canvasSize,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: bitmapInfo
) else {
    fputs("Error: Failed to create master CGContext\\n", stderr)
    exit(1)
}

masterCtx.interpolationQuality = .high
masterCtx.setShadow(
    offset: CGSize(width: 0, height: -10),
    blur: 24,
    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.28])
)
masterCtx.draw(srcImage, in: CGRect(x: 100, y: 100, width: 824, height: 824))

guard let masterImage = masterCtx.makeImage() else {
    fputs("Error: Failed to finalize master image\\n", stderr)
    exit(1)
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in specs {
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fputs("Error: Failed to create CGContext for \\(filename)\\n", stderr)
        exit(1)
    }
    ctx.interpolationQuality = .high
    ctx.draw(masterImage, in: CGRect(x: 0, y: 0, width: px, height: px))
    guard let resized = ctx.makeImage() else {
        fputs("Error: Failed to render \\(filename)\\n", stderr)
        exit(1)
    }
    let destURL = outDir.appendingPathComponent(filename)
    guard let dest = CGImageDestinationCreateWithURL(
        destURL as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        fputs("Error: Failed to create PNG destination for \\(filename)\\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(dest, resized, nil)
    guard CGImageDestinationFinalize(dest) else {
        fputs("Error: Failed to write \\(filename)\\n", stderr)
        exit(1)
    }
}
"""


@dataclass(frozen=True)
class GenerateIconsOptions:
    icon_bundle: Path
    readme_dir: Path
    icns_output: Path
    ictool_override: Path | None
    generate_readme: bool
    generate_icns: bool


def options_from_env(root_dir: Path, environ: Mapping[str, str] | None = None) -> GenerateIconsOptions:
    default_icon = root_dir / "Resources" / "AppIcon.icon"
    default_readme = root_dir / "docs" / "images"
    default_icns = root_dir / "Resources" / "AppIcon.icns"
    icon_bundle = usage_path("icon", default=default_icon, environ=environ) or default_icon
    readme_dir = usage_path("readme_dir", default=default_readme, environ=environ) or default_readme
    icns_output = usage_path("icns_output", default=default_icns, environ=environ) or default_icns
    ictool_override = usage_path("ictool", environ=environ)
    readme_only = usage_bool("readme_only", environ=environ)
    icns_only = usage_bool("icns_only", environ=environ)

    if readme_only and icns_only:
        print(
            "Error: --readme-only and --icns-only cannot be used together.",
            file=sys.stderr,
        )
        raise SystemExit(2)

    return GenerateIconsOptions(
        icon_bundle=icon_bundle,
        readme_dir=readme_dir,
        icns_output=icns_output,
        ictool_override=ictool_override,
        generate_readme=not icns_only,
        generate_icns=not readme_only,
    )


def _is_executable_file(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK)


def find_ictool(
    override: Path | None = None,
    *,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    fallback_paths: Sequence[Path] = FALLBACK_ICTOOL_PATHS,
) -> Path:
    if override is not None:
        if _is_executable_file(override):
            return override
        raise FileNotFoundError(f"Specified ictool is not executable: {override}")

    env = os.environ if environ is None else environ
    env_ictool = env.get("ICTOOL_PATH", "").strip()
    if env_ictool:
        env_path = Path(env_ictool)
        if _is_executable_file(env_path):
            return env_path
        raise FileNotFoundError(f"ICTOOL_PATH is not executable: {env_path}")

    candidates: list[Path] = []
    try:
        res = runner(
            ["xcode-select", "-p"],
            capture_output=True,
            text=True,
        )
    except OSError:
        res = None

    if res is not None and res.returncode == 0:
        dev_dir_text = res.stdout.strip()
        if dev_dir_text:
            candidates.append(Path(dev_dir_text).parent / ICON_COMPOSER_RELATIVE_ICTOOL)

    candidates.extend(fallback_paths)
    for candidate in candidates:
        if _is_executable_file(candidate):
            return candidate

    raise FileNotFoundError(
        "Icon Composer ictool not found. Install Xcode (with Icon Composer) or pass --ictool / set ICTOOL_PATH."
    )


def export_icon_png(
    ictool_path: Path,
    icon_bundle: Path,
    output_path: Path,
    *,
    rendition: str,
    width: int,
    height: int,
    scale: int,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    res = runner(
        [
            str(ictool_path),
            str(icon_bundle),
            "--export-image",
            "--output-file",
            str(output_path),
            "--platform",
            "macOS",
            "--rendition",
            rendition,
            "--width",
            str(width),
            "--height",
            str(height),
            "--scale",
            str(scale),
        ],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        if res.stderr:
            print(res.stderr, end="", file=sys.stderr)
        return int(res.returncode)
    return 0


def export_master_icon_png(
    ictool_path: Path,
    icon_bundle: Path,
    output_path: Path,
    *,
    rendition: str,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    code = export_icon_png(
        ictool_path,
        icon_bundle,
        output_path,
        rendition=rendition,
        width=MASTER_ICON_POINT_SIZE,
        height=MASTER_ICON_POINT_SIZE,
        scale=MASTER_ICON_SCALE,
        runner=runner,
    )
    if code != 0:
        return code
    if not output_path.is_file():
        print(
            f"Error: ictool succeeded but did not create {output_path}",
            file=sys.stderr,
        )
        return 1
    return 0


def render_readme_icon_png(
    source_png: Path,
    output_path: Path,
    *,
    pixel_size: int = README_ICON_PIXEL_SIZE,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp_dir:
        render_script = Path(tmp_dir) / "render_readme_icon.swift"
        render_script.write_text(RENDER_README_ICON_SWIFT, encoding="utf-8")
        swift_res = runner(
            ["swift", str(render_script), str(source_png), str(output_path), str(pixel_size)],
        )
        if swift_res.returncode != 0:
            return int(swift_res.returncode)
    return 0


def build_compatibility_icns(
    ictool_path: Path,
    icon_bundle: Path,
    icns_output: Path,
    *,
    master_png: Path | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    icns_output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp_dir:
        tmp_path = Path(tmp_dir)
        source_master = master_png
        if source_master is None:
            source_master = tmp_path / "AppIcon-1024.png"
            export_code = export_master_icon_png(
                ictool_path,
                icon_bundle,
                source_master,
                rendition="Default",
                runner=runner,
            )
            if export_code != 0:
                return export_code

        render_script = tmp_path / "render_iconset.swift"
        render_script.write_text(RENDER_ICONSET_SWIFT, encoding="utf-8")
        iconset_dir = tmp_path / "AppIcon.iconset"
        iconset_dir.mkdir()

        swift_res = runner(["swift", str(render_script), str(source_master), str(iconset_dir)])
        if swift_res.returncode != 0:
            return int(swift_res.returncode)

        iconutil_res = runner(["iconutil", "-c", "icns", str(iconset_dir), "-o", str(icns_output)])
        if iconutil_res.returncode != 0:
            return int(iconutil_res.returncode)
    return 0


def verify_generated_file(path: Path, expected_signature: bytes) -> int:
    if not path.is_file():
        raise FileNotFoundError(f"Expected icon asset was not created: {path}")
    data = path.read_bytes()
    if not data.startswith(expected_signature):
        raise ValueError(f"Unexpected file format at {path}")
    return len(data)


def main(
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    fallback_ictool_paths: Sequence[Path] = FALLBACK_ICTOOL_PATHS,
) -> int:
    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    try:
        options = options_from_env(resolved_root, environ)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 1

    if not (options.icon_bundle / "icon.json").is_file():
        print(
            f"Error: Icon Composer bundle not found at {options.icon_bundle}",
            file=sys.stderr,
        )
        return 1

    try:
        ictool_path = find_ictool(
            options.ictool_override,
            environ=environ,
            runner=runner,
            fallback_paths=fallback_ictool_paths,
        )
    except FileNotFoundError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    generated: list[tuple[Path, bytes]] = []

    with tempfile.TemporaryDirectory() as tmp_dir:
        tmp_path = Path(tmp_dir)
        default_master_png: Path | None = None

        if options.generate_readme:
            print(f"==> Generating README icon PNGs into {options.readme_dir}...")
            for filename, rendition in README_ICON_SPECS:
                master_png = tmp_path / f"AppIcon-{rendition}-1024.png"
                code = export_master_icon_png(
                    ictool_path,
                    options.icon_bundle,
                    master_png,
                    rendition=rendition,
                    runner=runner,
                )
                if code != 0:
                    return code
                if rendition == "Default":
                    default_master_png = master_png

                target = options.readme_dir / filename
                code = render_readme_icon_png(
                    master_png,
                    target,
                    pixel_size=README_ICON_PIXEL_SIZE,
                    runner=runner,
                )
                if code != 0:
                    return code
                generated.append((target, PNG_SIGNATURE))

        if options.generate_icns:
            print(f"==> Generating compatibility .icns at {options.icns_output}...")
            code = build_compatibility_icns(
                ictool_path,
                options.icon_bundle,
                options.icns_output,
                master_png=default_master_png,
                runner=runner,
            )
            if code != 0:
                return code
            generated.append((options.icns_output, ICNS_SIGNATURE))

    print("==> Generated files:")
    try:
        for target, signature in generated:
            size_bytes = verify_generated_file(target, signature)
            print(f"  - {target} ({size_bytes} bytes)")
    except (FileNotFoundError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
