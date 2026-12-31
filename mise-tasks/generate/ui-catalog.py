#!/usr/bin/env python3
# MISE description="Generate exhaustive UI visual catalog (15 scenes x Light/Dark PNGs + comparison HTML)"
# USAGE flag "--output-dir <dir>" help="Destination directory for visual catalog assets (default: build/ui-catalog)"
# USAGE flag "--locale <locale>" help="UI language to render" default="en" { choices "en" "ja" }
"""Generate deterministic offscreen UI visual catalog PNGs and a comparison HTML index."""

from __future__ import annotations

import html
import os
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root
from _lib.swift_test_runner import build_swift_test_command, find_swiftc
from _lib.usage_env import usage_path, usage_str

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence


@dataclass(frozen=True)
class CatalogSceneSpec:
    """Metadata describing a single visual catalog scene."""

    scene_id: str
    title: str
    description: str


CATALOG_SCENES: tuple[CatalogSceneSpec, ...] = (
    CatalogSceneSpec(
        scene_id="live-active-dsp",
        title="Live Active (2D Map + Spatial DSP)",
        description="Live capture running with 2D spectrum map and expanded frequency filter.",
    ),
    CatalogSceneSpec(
        scene_id="live-motion-axis",
        title="Live Active (Motion Axis)",
        description="Live capture running on the Motion axis with Mono Lead / Riff preset.",
    ),
    CatalogSceneSpec(
        scene_id="live-stopped-dsp",
        title="Live Stopped",
        description="Live capture idle state showing standby guidance.",
    ),
    CatalogSceneSpec(
        scene_id="live-bypass-dsp",
        title="Live Bypassed",
        description="Live capture bypassed with bypass accent and plot overlay.",
    ),
    CatalogSceneSpec(
        scene_id="live-curve-1d",
        title="Live Active (1D Curve)",
        description="Live capture running with 1D spatial field curve visualization.",
    ),
    CatalogSceneSpec(
        scene_id="live-permission-denied",
        title="Live Permission Denied",
        description="System audio recording permission guidance state.",
    ),
    CatalogSceneSpec(
        scene_id="live-notice-overlay",
        title="Live Notice Overlay",
        description="Transient output device fallback notice overlay.",
    ),
    CatalogSceneSpec(
        scene_id="live-error-overlay",
        title="Live Error Overlay",
        description="Persistent error overlay stacked with a status notice.",
    ),
    CatalogSceneSpec(
        scene_id="file-idle",
        title="File Playback Idle",
        description="File playback mode before selecting an audio file.",
    ),
    CatalogSceneSpec(
        scene_id="file-playing-speed",
        title="File Playing (Speed & Key)",
        description="File playback active at 0.75x speed with A-B loop range.",
    ),
    CatalogSceneSpec(
        scene_id="file-paused-ab-loop",
        title="File Paused (A-B Loop)",
        description="File playback paused with active A-B loop points.",
    ),
    CatalogSceneSpec(
        scene_id="input-monitor-tab",
        title="Input Monitor Tab",
        description="Hardware input monitor running with level meter and feedback warning.",
    ),
    CatalogSceneSpec(
        scene_id="narrow-single-column",
        title="Narrow Single Column (520x620)",
        description="Minimum-width single-column responsive fallback layout.",
    ),
    CatalogSceneSpec(
        scene_id="settings-general",
        title="Settings: General",
        description="Menu bar residency and Dock visibility settings preview.",
    ),
    CatalogSceneSpec(
        scene_id="settings-audio",
        title="Settings: Audio",
        description="FFT size, output device, and input monitor buffer settings preview.",
    ),
)

APPEARANCES: tuple[str, ...] = ("light", "dark")
SUPPORTED_LOCALES: tuple[str, ...] = ("en", "ja")
DEFAULT_LOCALE = "en"


def expected_png_filenames() -> tuple[str, ...]:
    return tuple(f"{scene.scene_id}-{appearance}.png" for scene in CATALOG_SCENES for appearance in APPEARANCES)


def output_dir_from_env(default_output_dir: Path, environ: Mapping[str, str] | None = None) -> Path:
    return usage_path("output_dir", default=default_output_dir, environ=environ) or default_output_dir


def locale_from_env(environ: Mapping[str, str] | None = None) -> str:
    raw = usage_str("locale", default=DEFAULT_LOCALE, environ=environ).strip().lower()
    locale = raw or DEFAULT_LOCALE
    if locale not in SUPPORTED_LOCALES:
        supported = ", ".join(SUPPORTED_LOCALES)
        raise ValueError(f"Invalid --locale '{raw}'. Expected one of: {supported}")
    return locale


def verify_generated_files(output_dir: Path) -> list[tuple[Path, int]]:
    results: list[tuple[Path, int]] = []
    for filename in expected_png_filenames():
        target = output_dir / filename
        if not target.is_file():
            raise FileNotFoundError(f"Expected UI catalog image was not created: {target}")
        size = target.stat().st_size
        if size <= 0:
            raise ValueError(f"Generated UI catalog image is empty: {target}")
        results.append((target, size))
    return results


def render_html_index(scenes: Sequence[CatalogSceneSpec], *, locale: str = DEFAULT_LOCALE) -> str:
    escaped_locale = html.escape(locale)
    nav_items = "\n".join(
        f'      <a href="#{html.escape(scene.scene_id)}">{index}. {html.escape(scene.scene_id)}</a>'
        for index, scene in enumerate(scenes, start=1)
    )

    sections: list[str] = []
    for index, scene in enumerate(scenes, start=1):
        sid = html.escape(scene.scene_id)
        title = html.escape(scene.title)
        desc = html.escape(scene.description)
        light_src = html.escape(f"{scene.scene_id}-light.png")
        dark_src = html.escape(f"{scene.scene_id}-dark.png")
        sections.append(
            f"""\
    <section class="scene" id="{sid}">
      <header class="scene-header">
        <div>
          <h2><span class="scene-index">#{index:02d}</span> {title}</h2>
          <p class="scene-meta"><code>{sid}</code> &mdash; {desc}</p>
        </div>
      </header>
      <div class="pair">
        <figure class="card card-light">
          <figcaption>Light</figcaption>
          <a href="{light_src}" target="_blank" rel="noopener">
            <img src="{light_src}" alt="{title} (Light)" loading="lazy">
          </a>
        </figure>
        <figure class="card card-dark">
          <figcaption>Dark</figcaption>
          <a href="{dark_src}" target="_blank" rel="noopener">
            <img src="{dark_src}" alt="{title} (Dark)" loading="lazy">
          </a>
        </figure>
      </div>
    </section>"""
        )

    body_sections = "\n".join(sections)
    return f"""\
<!DOCTYPE html>
<html lang="{escaped_locale}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Phaslit UI Visual Catalog ({escaped_locale})</title>
  <style>
    :root {{
      color-scheme: light dark;
      --bg: #f5f5f7;
      --surface: #ffffff;
      --border: #d2d2d7;
      --text: #1d1d1f;
      --muted: #6e6e73;
      --accent: #0071e3;
      --sticky-header-offset: 132px;
    }}
    @media (prefers-color-scheme: dark) {{
      :root {{
        --bg: #111317;
        --surface: #1b1e24;
        --border: #2e333d;
        --text: #f5f5f7;
        --muted: #9ba1a6;
        --accent: #4ea1ff;
      }}
    }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.45;
    }}
    .page-header {{
      position: sticky;
      top: 0;
      z-index: 10;
      background: var(--surface);
      border-bottom: 1px solid var(--border);
      padding: 14px 24px;
    }}
    .page-header h1 {{
      margin: 0 0 6px;
      font-size: 18px;
    }}
    .page-header p {{
      margin: 0 0 10px;
      font-size: 13px;
      color: var(--muted);
    }}
    .toc {{
      display: flex;
      flex-wrap: wrap;
      gap: 6px 10px;
      font-size: 12px;
    }}
    .toc a {{
      color: var(--accent);
      text-decoration: none;
    }}
    .toc a:hover {{ text-decoration: underline; }}
    main {{
      max-width: 1680px;
      margin: 0 auto;
      padding: 20px 24px 48px;
      display: flex;
      flex-direction: column;
      gap: 24px;
    }}
    .scene {{
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 16px;
      scroll-margin-top: var(--sticky-header-offset);
    }}
    .scene-header h2 {{
      margin: 0 0 4px;
      font-size: 16px;
    }}
    .scene-index {{
      color: var(--muted);
      font-variant-numeric: tabular-nums;
      margin-right: 4px;
    }}
    .scene-meta {{
      margin: 0 0 14px;
      font-size: 13px;
      color: var(--muted);
    }}
    .pair {{
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(360px, 1fr));
      gap: 16px;
    }}
    .card {{
      margin: 0;
      border: 1px solid var(--border);
      border-radius: 10px;
      overflow: hidden;
    }}
    .card-light {{ background: #ececef; }}
    .card-dark {{ background: #14171c; }}
    .card figcaption {{
      padding: 6px 12px;
      font-size: 12px;
      font-weight: 600;
      border-bottom: 1px solid var(--border);
      background: var(--surface);
      color: var(--muted);
    }}
    .card img {{
      display: block;
      width: 100%;
      height: auto;
    }}
  </style>
</head>
<body>
  <header class="page-header">
    <h1>Phaslit UI Visual Catalog ({len(scenes)} scenes &times; Light / Dark, locale: {escaped_locale})</h1>
    <p>Deterministic offscreen SwiftUI renders generated without launching the app or real audio files.</p>
    <nav class="toc" aria-label="Catalog scenes">
{nav_items}
    </nav>
  </header>
  <main>
{body_sections}
  </main>
  <script>
    (() => {{
      const header = document.querySelector(".page-header");
      if (!header) return;
      const syncStickyOffset = () => {{
        const offset = Math.ceil(header.getBoundingClientRect().height) + 16;
        document.documentElement.style.setProperty("--sticky-header-offset", `${{offset}}px`);
      }};
      syncStickyOffset();
      if (typeof ResizeObserver === "function") {{
        new ResizeObserver(syncStickyOffset).observe(header);
      }}
      window.addEventListener("resize", syncStickyOffset, {{ passive: true }});
      if (window.location.hash) {{
        const target = document.getElementById(window.location.hash.slice(1));
        if (target) {{
          requestAnimationFrame(() => {{
            syncStickyOffset();
            target.scrollIntoView();
          }});
        }}
      }}
    }})();
  </script>
</body>
</html>
"""


def write_html_index(
    output_dir: Path,
    scenes: Sequence[CatalogSceneSpec] = CATALOG_SCENES,
    *,
    locale: str = DEFAULT_LOCALE,
) -> Path:
    index_path = output_dir / "index.html"
    index_path.write_text(render_html_index(scenes, locale=locale), encoding="utf-8")
    return index_path


def main(
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    try:
        locale = locale_from_env(environ)
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    output_dir = output_dir_from_env(resolved_root / "build" / "ui-catalog", environ)
    output_dir.mkdir(parents=True, exist_ok=True)

    print(f"==> Generating UI visual catalog (locale={locale}) into {output_dir}...")
    env = dict(os.environ if environ is None else environ)
    env["PHASLIT_UI_CATALOG_OUTPUT_DIR"] = str(output_dir)
    env["PHASLIT_UI_CATALOG_LOCALE"] = locale

    cmd = build_swift_test_command(
        resolved_root,
        ["--filter", "UICatalogGeneratorTests"],
        swiftc_path=find_swiftc(runner=runner),
    )
    result = runner(cmd, env=env)
    if result.returncode != 0:
        return int(result.returncode)

    try:
        generated = verify_generated_files(output_dir)
    except (FileNotFoundError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    index_path = write_html_index(output_dir, locale=locale)
    print(f"==> Generated {len(generated)} PNG files (locale={locale}) and HTML index:")
    print(f"  - {index_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
