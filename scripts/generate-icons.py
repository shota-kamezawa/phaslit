#!/usr/bin/env python3
"""Generate derived icon assets (README PNGs and compatibility .icns) from AppIcon.icon."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Mapping, Sequence

README_ICON_SPECS: tuple[tuple[str, str], ...] = (
    ("phaslit-app-icon-light.png", "Default"),
    ("phaslit-app-icon-dark.png", "Dark"),
)
README_ICON_POINT_SIZE = 128
README_ICON_SCALE = 2

ICNS_SOURCE_POINT_SIZE = 512
ICNS_SOURCE_SCALE = 2

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
ICNS_SIGNATURE = b"icns"

ICON_COMPOSER_RELATIVE_ICTOOL = Path(
    "Applications/Icon Composer.app/Contents/Executables/ictool"
)
FALLBACK_ICTOOL_PATHS: tuple[Path, ...] = (
    Path("/Applications/Icon Composer.app/Contents/Executables/ictool"),
    Path("/Applications/Xcode.app/Contents") / ICON_COMPOSER_RELATIVE_ICTOOL,
)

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

USAGE_TEXT = """\
Usage: python3 scripts/generate-icons.py [options]

Generates derived icon assets from Resources/AppIcon.icon using Xcode's ictool:
  - README Light/Dark PNGs (docs/images/phaslit-app-icon-{light,dark}.png)
  - Compatibility macOS .icns (Resources/AppIcon.icns)

Options:
  --icon <path>         Source Icon Composer .icon bundle (default: Resources/AppIcon.icon).
  --readme-dir <dir>    Destination directory for README PNGs (default: docs/images).
  --icns-output <path>  Destination path for compatibility .icns (default: Resources/AppIcon.icns).
  --ictool <path>       Explicit path to Icon Composer's ictool executable.
  --readme-only         Generate only README PNGs (skip .icns).
  --icns-only           Generate only compatibility .icns (skip README PNGs).
  -h, --help            Show this help message.

Environment:
  ICTOOL_PATH           Optional fallback path to Icon Composer's ictool executable.
"""


@dataclass(frozen=True)
class GenerateIconsOptions:
    icon_bundle: Path
    readme_dir: Path
    icns_output: Path
    ictool_override: Path | None
    generate_readme: bool
    generate_icns: bool


def parse_args(argv: Sequence[str], root_dir: Path) -> GenerateIconsOptions:
    icon_bundle = root_dir / "Resources" / "AppIcon.icon"
    readme_dir = root_dir / "docs" / "images"
    icns_output = root_dir / "Resources" / "AppIcon.icns"
    ictool_override: Path | None = None
    readme_only = False
    icns_only = False

    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg in ("--icon", "--readme-dir", "--icns-output", "--ictool"):
            if idx + 1 >= len(argv):
                print(f"Error: {arg} requires a path value.", file=sys.stderr)
                raise SystemExit(2)
            value = Path(argv[idx + 1])
            if arg == "--icon":
                icon_bundle = value
            elif arg == "--readme-dir":
                readme_dir = value
            elif arg == "--icns-output":
                icns_output = value
            else:
                ictool_override = value
            idx += 2
        elif arg == "--readme-only":
            readme_only = True
            idx += 1
        elif arg == "--icns-only":
            icns_only = True
            idx += 1
        elif arg in ("-h", "--help"):
            print(USAGE_TEXT, end="")
            raise SystemExit(0)
        else:
            print(f"Error: Unknown argument: {arg}", file=sys.stderr)
            print(
                "Usage: python3 scripts/generate-icons.py [options]",
                file=sys.stderr,
            )
            raise SystemExit(2)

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
            candidates.append(
                Path(dev_dir_text).parent / ICON_COMPOSER_RELATIVE_ICTOOL
            )

    candidates.extend(fallback_paths)
    for candidate in candidates:
        if _is_executable_file(candidate):
            return candidate

    raise FileNotFoundError(
        "Icon Composer ictool not found. Install Xcode (with Icon Composer) or "
        "pass --ictool / set ICTOOL_PATH."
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


def build_compatibility_icns(
    ictool_path: Path,
    icon_bundle: Path,
    icns_output: Path,
    *,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    icns_output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp_dir:
        tmp_path = Path(tmp_dir)
        master_png = tmp_path / "AppIcon-1024.png"
        export_code = export_icon_png(
            ictool_path,
            icon_bundle,
            master_png,
            rendition="Default",
            width=ICNS_SOURCE_POINT_SIZE,
            height=ICNS_SOURCE_POINT_SIZE,
            scale=ICNS_SOURCE_SCALE,
            runner=runner,
        )
        if export_code != 0:
            return export_code
        if not master_png.is_file():
            print(
                f"Error: ictool succeeded but did not create {master_png}",
                file=sys.stderr,
            )
            return 1

        render_script = tmp_path / "render_iconset.swift"
        render_script.write_text(RENDER_ICONSET_SWIFT, encoding="utf-8")
        iconset_dir = tmp_path / "AppIcon.iconset"
        iconset_dir.mkdir()

        swift_res = runner(
            ["swift", str(render_script), str(master_png), str(iconset_dir)]
        )
        if swift_res.returncode != 0:
            return int(swift_res.returncode)

        iconutil_res = runner(
            ["iconutil", "-c", "icns", str(iconset_dir), "-o", str(icns_output)]
        )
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
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    fallback_ictool_paths: Sequence[Path] = FALLBACK_ICTOOL_PATHS,
) -> int:
    resolved_root = (
        Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    )
    try:
        options = parse_args(
            sys.argv[1:] if argv is None else argv,
            resolved_root,
        )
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

    if options.generate_readme:
        print(f"==> Generating README icon PNGs into {options.readme_dir}...")
        for filename, rendition in README_ICON_SPECS:
            target = options.readme_dir / filename
            code = export_icon_png(
                ictool_path,
                options.icon_bundle,
                target,
                rendition=rendition,
                width=README_ICON_POINT_SIZE,
                height=README_ICON_POINT_SIZE,
                scale=README_ICON_SCALE,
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
