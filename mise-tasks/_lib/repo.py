"""Repository root resolution helpers for mise file tasks."""

from __future__ import annotations

import os
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Mapping


def resolve_repo_root(
    start: Path | None = None,
    *,
    environ: Mapping[str, str] | None = None,
) -> Path:
    """Resolve the repository root directory.

    Prefers the `MISE_PROJECT_ROOT` environment variable when set and valid.
    Otherwise walks up from `start` (or this module) looking for `mise.toml`.
    """
    env = os.environ if environ is None else environ
    env_root = env.get("MISE_PROJECT_ROOT", "").strip()
    if env_root:
        candidate = Path(env_root).resolve()
        if candidate.is_dir():
            return candidate

    origin = Path(__file__).resolve() if start is None else Path(start).resolve()
    search_dir = origin if origin.is_dir() else origin.parent
    for parent in (search_dir, *search_dir.parents):
        if (parent / "mise.toml").is_file():
            return parent

    return Path(__file__).resolve().parent.parent.parent
