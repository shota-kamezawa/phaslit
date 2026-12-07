from __future__ import annotations

import io
import json
import os
import stat
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from _loader import load_script_module

cov = load_script_module("run_coverage", "run-coverage.py")


class ParseArgsTests(unittest.TestCase):
    def test_defaults(self) -> None:
        run_tests, test_args = cov.parse_args([])
        self.assertTrue(run_tests)
        self.assertEqual(test_args, [])

    def test_skip_tests_and_forwarded_args(self) -> None:
        run_tests, test_args = cov.parse_args(
            ["--skip-tests", "--filter", "PhaslitDSPTests", "--", "--skip-tests", "-v"]
        )
        self.assertFalse(run_tests)
        self.assertEqual(test_args, ["--filter", "PhaslitDSPTests", "--skip-tests", "-v"])

    def test_help_exits_zero(self) -> None:
        stdout_buf = io.StringIO()
        with redirect_stdout(stdout_buf):
            with self.assertRaises(SystemExit) as ctx:
                cov.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("Usage:", stdout_buf.getvalue())


class DiscoverTestBinariesTests(unittest.TestCase):
    def test_discovers_depth_4_xctest_binaries_sorted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            products = Path(tmp)
            b_bin = products / "BTests.xctest/Contents/MacOS/BTests"
            a_bin = products / "ATests.xctest/Contents/MacOS/ATests"
            nested_dir = products / "ATests.xctest/Contents/MacOS/subdir"
            wrong_depth = products / "ATests.xctest/Contents/MacOS/subdir/extra"
            for f in (b_bin, a_bin, wrong_depth):
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_text("bin", encoding="utf-8")
            nested_dir.mkdir(parents=True, exist_ok=True)

            found = cov.discover_test_binaries(products)
        self.assertEqual(found, [a_bin, b_bin])

    def test_missing_dir_returns_empty(self) -> None:
        self.assertEqual(cov.discover_test_binaries(Path("/nonexistent/path/xyz")), [])


class ResolveTargetNameTests(unittest.TestCase):
    def test_prefers_deepest_package_target_path(self) -> None:
        target_paths = [
            ("/repo/Sources/Core/PhaslitDSP/Sub", "SubTarget"),
            ("/repo/Sources/Core/PhaslitDSP", "PhaslitDSP"),
        ]
        name = cov.resolve_target_name(
            "/repo/Sources/Core/PhaslitDSP/Sub/File.swift",
            ["Core", "PhaslitDSP", "Sub", "File.swift"],
            target_paths,
        )
        self.assertEqual(name, "SubTarget")

    def test_fallback_layered_and_legacy_paths(self) -> None:
        self.assertEqual(
            cov.resolve_target_name(
                "/repo/Sources/Audio/PhaslitLiveCapture/Engine.swift",
                ["Audio", "PhaslitLiveCapture", "Engine.swift"],
                [],
            ),
            "PhaslitLiveCapture",
        )
        self.assertEqual(
            cov.resolve_target_name(
                "/repo/Sources/LegacyTarget/File.swift",
                ["LegacyTarget", "File.swift"],
                [],
            ),
            "LegacyTarget",
        )


class AggregateAndFormatCoverageTests(unittest.TestCase):
    def _make_sample_payload(self, root: Path) -> dict:
        dsp_file = root / "Sources/Core/PhaslitDSP/DSP.swift"
        app_file = root / "Sources/Presentation/PhaslitApp/App.swift"
        test_file = root / "Tests/PhaslitDSPTests/DSPTests.swift"
        for f in (dsp_file, app_file, test_file):
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text("// stub\n", encoding="utf-8")

        return {
            "data": [
                {
                    "files": [
                        {
                            "filename": str(dsp_file),
                            "summary": {
                                "lines": {"covered": 8, "count": 10},
                                "functions": {"covered": 2, "count": 2},
                                "regions": {"covered": 4, "count": 5},
                            },
                        },
                        # Duplicate entry for same file should be summed
                        {
                            "filename": str(dsp_file),
                            "summary": {
                                "lines": {"covered": 2, "count": 10},
                                "functions": {"covered": 0, "count": 2},
                                "regions": {"covered": 1, "count": 5},
                            },
                        },
                        {
                            "filename": str(app_file),
                            "summary": {
                                "lines": {"covered": 0, "count": 0},
                                "functions": {"covered": 0, "count": 0},
                                "regions": {"covered": 0, "count": 0},
                            },
                        },
                        # Outside Sources/ must be ignored
                        {
                            "filename": str(test_file),
                            "summary": {
                                "lines": {"covered": 100, "count": 100},
                                "functions": {"covered": 10, "count": 10},
                                "regions": {"covered": 50, "count": 50},
                            },
                        },
                    ]
                }
            ]
        }

    def test_aggregates_and_formats_reports(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            payload = self._make_sample_payload(root)
            targets, file_buckets, total = cov.aggregate_coverage(payload, str(root), [])

        self.assertEqual(list(targets.keys()), ["PhaslitDSP", "PhaslitApp"])
        self.assertEqual(targets["PhaslitDSP"]["lines_covered"], 10)
        self.assertEqual(targets["PhaslitDSP"]["lines_count"], 20)
        self.assertEqual(total["lines_covered"], 10)
        self.assertEqual(total["lines_count"], 20)
        self.assertNotIn("Tests/PhaslitDSPTests/DSPTests.swift", file_buckets)

        plain = cov.format_plain_report(targets, file_buckets, total)
        self.assertIn("=== Code Coverage (Sources/) ===", plain)
        self.assertIn("PhaslitDSP", plain)
        self.assertIn("50.0% (   10/   20)", plain)
        self.assertIn("0.0% (    0/    0)", plain)

        notice = cov.format_github_notice(targets, total)
        self.assertTrue(notice.startswith("::notice title=Code Coverage::"))
        self.assertIn("Total: 50.0% (10/20) lines", notice)
        self.assertIn("PhaslitDSP: 50.0%", notice)

        summary = cov.format_github_step_summary(targets, file_buckets, total)
        self.assertIn("## Code Coverage", summary)
        self.assertIn("| `PhaslitDSP` | 50.0% (10/20) | 50.0% (2/4) | 50.0% (5/10) |", summary)
        self.assertIn("| **Total** | **50.0% (10/20)** |", summary)
        self.assertIn("<summary>File-by-file breakdown (2 files)</summary>", summary)

    def test_empty_data_raises_coverage_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(cov.CoverageError):
                cov.aggregate_coverage({"data": []}, tmp, [])

            with self.assertRaises(cov.CoverageError):
                cov.aggregate_coverage({"data": [{"files": []}]}, tmp, [])


class MainIntegrationTests(unittest.TestCase):
    def test_skip_tests_emits_report_notice_and_summary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts_dir = root / "scripts"
            scripts_dir.mkdir(parents=True)
            codecov_dir = root / ".build/debug/codecov"
            codecov_dir.mkdir(parents=True)
            codecov_json = codecov_dir / "Phaslit.json"

            src_file = root / "Sources/Core/PhaslitDSP/DSP.swift"
            src_file.parent.mkdir(parents=True)
            src_file.write_text("// stub\n", encoding="utf-8")

            codecov_json.write_text(
                json.dumps(
                    {
                        "data": [
                            {
                                "files": [
                                    {
                                        "filename": str(src_file),
                                        "summary": {
                                            "lines": {"covered": 3, "count": 4},
                                            "functions": {"covered": 1, "count": 1},
                                            "regions": {"covered": 3, "count": 4},
                                        },
                                    }
                                ]
                            }
                        ]
                    }
                ),
                encoding="utf-8",
            )

            # Stub scripts/run-tests.sh that returns codecov_json path
            run_tests_stub = scripts_dir / "run-tests.sh"
            run_tests_stub.write_text(
                f"#!/usr/bin/env bash\necho '{codecov_json}'\n",
                encoding="utf-8",
            )
            run_tests_stub.chmod(run_tests_stub.stat().st_mode | stat.S_IXUSR)

            summary_file = root / "step-summary.md"
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with mock.patch.object(cov, "find_llvm_cov", return_value=None), \
                mock.patch.object(cov, "load_package_target_paths", return_value=[]), \
                redirect_stdout(stdout_buf), \
                redirect_stderr(stderr_buf):
                code = cov.main(
                    ["--skip-tests"],
                    root_dir=root,
                    environ={
                        "GITHUB_ACTIONS": "true",
                        "GITHUB_STEP_SUMMARY": str(summary_file),
                    },
                )

            self.assertEqual(code, 0, msg=stderr_buf.getvalue())
            out = stdout_buf.getvalue()
            self.assertIn("=== Code Coverage (Sources/) ===", out)
            self.assertIn("::notice title=Code Coverage::", out)
            summary_content = summary_file.read_text(encoding="utf-8")
            self.assertIn("## Code Coverage", summary_content)
            self.assertIn("| `PhaslitDSP` | 75.0% (3/4) |", summary_content)


if __name__ == "__main__":
    unittest.main()
