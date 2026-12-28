#!/usr/bin/env python3
# MISE description="Package release .app archive and SHA-256 checksum"
# MISE hide=true
"""Release helper: package macOS arm64 archive and checksum."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.release_ops import run_package

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_package(environ=environ)


if __name__ == "__main__":
    raise SystemExit(main())
