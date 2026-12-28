#!/usr/bin/env python3
# MISE description="Run Swift unit tests"
# USAGE flag "--sanitizer <name>" help="Enable sanitizer (asan includes C UBSan)" {
# USAGE   choices "asan" "tsan"
# USAGE }
# USAGE flag "--filter <pattern>" var=#true help="Run only tests matching pattern"
# USAGE flag "--skip <pattern>" var=#true help="Skip tests matching pattern"
# USAGE flag "--scratch-path <path>" help="Override SwiftPM scratch directory"
"""Run SwiftPM unit tests."""

from __future__ import annotations

from typing import TYPE_CHECKING

from _lib.swift_test_runner import run_swift_tests
from _lib.usage_env import usage_list, usage_str

if TYPE_CHECKING:
    from collections.abc import Mapping


def main(*, environ: Mapping[str, str] | None = None) -> int:
    return run_swift_tests(
        sanitizer=usage_str("sanitizer", environ=environ),
        filters=usage_list("filter", environ=environ),
        skips=usage_list("skip", environ=environ),
        scratch_path=usage_str("scratch_path", environ=environ),
        environ=environ,
    )


if __name__ == "__main__":
    raise SystemExit(main())
