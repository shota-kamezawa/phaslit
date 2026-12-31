#!/usr/bin/env python3
# MISE description="Verify branch, Info.plist version/build, remote tag/release absence, and required CI checks"
# MISE hide=true
"""Release helper: preflight verification."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.release_ops import run_preflight

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_preflight(environ=environ)


if __name__ == "__main__":
    raise SystemExit(main())
