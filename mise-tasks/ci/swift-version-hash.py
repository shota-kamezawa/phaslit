#!/usr/bin/env python3
# MISE description="Print Swift version and export its SHA-256 hash to GITHUB_OUTPUT"
# MISE hide=true
"""CI helper: compute Swift toolchain version hash."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.ci_helpers import run_swift_version_hash

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_swift_version_hash(environ=environ)


if __name__ == "__main__":
    raise SystemExit(main())
