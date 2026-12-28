#!/usr/bin/env python3
# MISE description="Create GitHub Release and tag after duplicate checks"
# MISE hide=true
# USAGE flag "--dist-dir <dir>" help="Directory containing release archive and checksum file (default: dist)"
"""Release helper: publish GitHub Release."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.release_ops import run_publish
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_publish(
        dist_dir=usage_str("dist_dir", environ=environ),
        environ=environ,
    )


if __name__ == "__main__":
    raise SystemExit(main())
