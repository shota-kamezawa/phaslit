#!/usr/bin/env python3
# MISE description="Verify downloaded release archive against build SHA-256 digest"
# MISE hide=true
# USAGE flag "--dist-dir <dir>" help="Directory containing release archive (default: dist)"
"""Release helper: verify archive against expected build SHA-256 digest."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.release_ops import run_verify_digest
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_verify_digest(
        dist_dir=usage_str("dist_dir", environ=environ),
        environ=environ,
    )


if __name__ == "__main__":
    raise SystemExit(main())
