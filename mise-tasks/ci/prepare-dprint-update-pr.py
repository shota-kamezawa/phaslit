#!/usr/bin/env python3
# MISE description="Generate pull request body for automated dprint plugin updates"
# MISE hide=true
# USAGE flag "--output <path>" help="Output file path for rendered PR body (default: $RUNNER_TEMP/pr-body.md)"
"""CI helper: render PR body for dprint plugin updates."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.ci_helpers import run_prepare_dprint_update_pr
from _lib.usage_env import usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_prepare_dprint_update_pr(
        output_path=usage_str("output", environ=environ),
        environ=environ,
    )


if __name__ == "__main__":
    raise SystemExit(main())
