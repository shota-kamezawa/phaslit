#!/usr/bin/env python3
# MISE description="Verify release SemVer version consistency with Info.plist"
# USAGE arg "<version>" help="Expected 3-part SemVer version (X.Y.Z)"
# USAGE flag "--info-plist <path>" help="Path to Info.plist (default: Resources/Info.plist)"
"""Validate release version against Resources/Info.plist."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.release_ops import run_verify_version
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_verify_version(
        usage_str("version", environ=environ),
        info_plist=usage_str("info_plist", environ=environ),
    )


if __name__ == "__main__":
    raise SystemExit(main())
