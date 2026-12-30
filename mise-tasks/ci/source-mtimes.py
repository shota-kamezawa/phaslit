#!/usr/bin/env python3
# MISE description="Save or restore source file mtimes from a content-addressed manifest"
# MISE hide=true
# USAGE arg "<mode>" help="Operation mode" {
# USAGE   choices "save" "restore"
# USAGE }
# USAGE flag "--manifest <path>" help="Manifest file path (default: .build/.source-mtimes.json)"
"""CI helper: save or restore source mtimes for SwiftPM incremental builds."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.source_mtimes import run_source_mtimes
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_source_mtimes(
        usage_str("mode", environ=environ),
        manifest_path=usage_str("manifest", environ=environ),
    )


if __name__ == "__main__":
    raise SystemExit(main())
