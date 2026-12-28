#!/usr/bin/env python3
# MISE description="Verify downloaded release archive against SHA-256 checksum and build digest"
# MISE hide=true
# USAGE flag "--dist-dir <dir>" help="Directory containing release archive and checksum file (default: dist)"
"""Release helper: verify archive checksum and expected digest."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.release_ops import run_verify_checksum
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_verify_checksum(
        dist_dir=usage_str("dist_dir", environ=environ),
        environ=environ,
    )


if __name__ == "__main__":
    raise SystemExit(main())
