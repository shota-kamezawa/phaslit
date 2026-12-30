from __future__ import annotations

import io
import json
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from _loader import load_task_module

cov = load_task_module("run_coverage", "coverage/_default.py")
arch = load_task_module("check_architecture", "check/arch.py")


class ThresholdConfigIntegrityTests(unittest.TestCase):
    def test_thresholds_are_within_valid_percentage_range(self) -> None:
        self.assertGreaterEqual(cov.MIN_TOTAL_LINE_COVERAGE, 0.0)
        self.assertLessEqual(cov.MIN_TOTAL_LINE_COVERAGE, 100.0)
        for target, threshold in cov.MIN_TARGET_LINE_COVERAGE.items():
            with self.subTest(target=target):
                self.assertGreaterEqual(threshold, 0.0)
                self.assertLessEqual(threshold, 100.0)

    def test_target_thresholds_match_production_targets(self) -> None:
        self.assertEqual(
            set(cov.MIN_TARGET_LINE_COVERAGE.keys()),
            set(cov.PREFERRED_TARGET_ORDER),
        )
        self.assertEqual(
            set(cov.MIN_TARGET_LINE_COVERAGE.keys()),
            set(arch.TARGET_SPECS.keys()),
        )


class OptionsFromEnvTests(unittest.TestCase):
    def test_defaults(self) -> None:
        opts = cov.options_from_env({})
        self.assertTrue(opts.run_tests)
        self.assertTrue(opts.enforce_thresholds)
        self.assertEqual(opts.test_args, ())

    def test_skip_tests_no_threshold_and_filter_skip_flags(self) -> None:
        opts = cov.options_from_env(
            {
                "usage_skip_tests": "true",
                "usage_no_threshold": "true",
                "usage_filter": "PhaslitDSPTests PhaslitAppTests",
                "usage_skip": "SlowTests",
            }
        )
        self.assertFalse(opts.run_tests)
        self.assertFalse(opts.enforce_thresholds)
        self.assertEqual(
            opts.test_args,
            ("--filter", "PhaslitDSPTests", "--filter", "PhaslitAppTests", "--skip", "SlowTests"),
        )

    def test_has_partial_test_filter_detection(self) -> None:
        # Given
        cases = (
            ("--filter separate arg", ["--filter", "DSP"], True),
            ("--filter= inline arg", ["--filter=DSP"], True),
            ("--skip separate arg", ["--skip", "Slow"], True),
            ("--skip= inline arg", ["--skip=Slow"], True),
            ("--skip-build and --parallel are not filters", ["--skip-build", "--parallel"], False),
            ("--skip-update is not a filter", ["--skip-update"], False),
            ("empty args", [], False),
        )

        for label, args, expected in cases:
            with self.subTest(case=label):
                # When
                actual = cov.has_partial_test_filter(args)

                # Then
                self.assertEqual(actual, expected)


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

        plain_with_thresh = cov.format_plain_report(
            targets,
            file_buckets,
            total,
            min_total=50.0,
            min_targets={"PhaslitDSP": 50.0, "PhaslitApp": 10.0},
        )
        self.assertIn("Min Lines", plain_with_thresh)
        self.assertIn(">= 50.0% [PASS]", plain_with_thresh)
        self.assertIn(">= 10.0% [FAIL]", plain_with_thresh)

        violations = cov.evaluate_thresholds(
            targets,
            total,
            min_total=50.0,
            min_targets={"PhaslitDSP": 50.0, "PhaslitApp": 10.0},
        )
        summary_with_thresh = cov.format_github_step_summary(
            targets,
            file_buckets,
            total,
            min_total=50.0,
            min_targets={"PhaslitDSP": 50.0, "PhaslitApp": 10.0},
            violations=violations,
        )
        self.assertIn("| Target | Lines | Min Lines | Functions | Regions |", summary_with_thresh)
        self.assertIn(">=50.0% (PASS)", summary_with_thresh)
        self.assertIn(">=10.0% (FAIL)", summary_with_thresh)
        self.assertIn("### Threshold Violations", summary_with_thresh)
        self.assertIn("PhaslitApp: 0.00% (0/0) < minimum 10.0%", summary_with_thresh)

    def test_empty_data_raises_coverage_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(cov.CoverageError):
                cov.aggregate_coverage({"data": []}, tmp, [])

            with self.assertRaises(cov.CoverageError):
                cov.aggregate_coverage({"data": [{"files": []}]}, tmp, [])


class EvaluateThresholdsTests(unittest.TestCase):
    def _bucket(self, covered: int, count: int) -> dict[str, int]:
        return {
            "lines_covered": covered,
            "lines_count": count,
            "functions_covered": 0,
            "functions_count": 0,
            "regions_covered": 0,
            "regions_count": 0,
        }

    def test_exact_boundary_passes(self) -> None:
        targets = {"PhaslitDSP": self._bucket(90, 100)}
        total = self._bucket(75, 100)
        violations = cov.evaluate_thresholds(
            targets,
            total,
            min_total=75.0,
            min_targets={"PhaslitDSP": 90.0},
        )
        self.assertEqual(violations, [])

    def test_slightly_below_threshold_fails_with_two_decimal_precision(self) -> None:
        targets = {"PhaslitDSP": self._bucket(8999, 10000)}
        total = self._bucket(7499, 10000)
        violations = cov.evaluate_thresholds(
            targets,
            total,
            min_total=75.0,
            min_targets={"PhaslitDSP": 90.0},
        )
        self.assertEqual([v.scope for v in violations], ["Total", "PhaslitDSP"])
        self.assertEqual(
            violations[0].format_message(),
            "Total: 74.99% (7499/10000) < minimum 75.0%",
        )
        self.assertEqual(
            violations[1].format_message(),
            "PhaslitDSP: 89.99% (8999/10000) < minimum 90.0%",
        )

    def test_reports_all_violations_including_missing_and_zero_line_targets(self) -> None:
        targets = {
            "PhaslitDSP": self._bucket(80, 100),
            "PhaslitApp": self._bucket(0, 0),
        }
        total = self._bucket(80, 100)
        violations = cov.evaluate_thresholds(
            targets,
            total,
            min_total=85.0,
            min_targets={
                "PhaslitDSP": 90.0,
                "PhaslitApp": 60.0,
                "PhaslitBenchmark": 90.0,
            },
        )
        self.assertEqual(
            [v.scope for v in violations],
            ["Total", "PhaslitDSP", "PhaslitApp", "PhaslitBenchmark"],
        )
        self.assertIn("0.00% (0/0) < minimum 60.0%", violations[2].format_message())
        self.assertIn(
            "PhaslitBenchmark: missing from coverage data (minimum 90.0%)",
            violations[3].format_message(),
        )


class MainIntegrationTests(unittest.TestCase):
    def _setup_fixture(self, root: Path, covered: int, count: int) -> Path:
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
                                        "lines": {"covered": covered, "count": count},
                                        "functions": {"covered": 1, "count": 1},
                                        "regions": {"covered": covered, "count": count},
                                    },
                                }
                            ]
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        return codecov_json

    def _fake_subprocess_run(
        self,
        codecov_json: Path,
        *,
        payload_backup: str | None = None,
        recorded: list[list[str]] | None = None,
    ):
        def fake_run(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if recorded is not None:
                recorded.append(cmd)
            if "--show-codecov-path" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout=f"{codecov_json}\n", stderr="")
            if payload_backup is not None:
                codecov_json.write_text(payload_backup, encoding="utf-8")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        return fake_run

    def test_skip_tests_passes_and_emits_report_notice_and_summary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            codecov_json = self._setup_fixture(root, covered=3, count=4)

            summary_file = root / "step-summary.md"
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with (
                mock.patch.object(cov, "find_swiftc", return_value=None),
                mock.patch.object(cov.subprocess, "run", side_effect=self._fake_subprocess_run(codecov_json)),
                mock.patch.object(cov, "find_llvm_cov", return_value=None),
                mock.patch.object(cov, "load_package_target_paths", return_value=[]),
                redirect_stdout(stdout_buf),
                redirect_stderr(stderr_buf),
            ):
                code = cov.main(
                    root_dir=root,
                    environ={
                        "usage_skip_tests": "true",
                        "GITHUB_ACTIONS": "true",
                        "GITHUB_STEP_SUMMARY": str(summary_file),
                    },
                    min_total=75.0,
                    min_targets={"PhaslitDSP": 75.0},
                )

            self.assertEqual(code, 0, msg=stderr_buf.getvalue())
            out = stdout_buf.getvalue()
            self.assertIn("=== Code Coverage (Sources/) ===", out)
            self.assertIn(">= 75.0% [PASS]", out)
            self.assertIn("::notice title=Code Coverage::", out)
            self.assertNotIn("::error title=Code Coverage Threshold::", out)
            summary_content = summary_file.read_text(encoding="utf-8")
            self.assertIn("## Code Coverage", summary_content)
            self.assertIn("| `PhaslitDSP` | 75.0% (3/4) | >=75.0% (PASS) |", summary_content)

    def test_threshold_failure_still_emits_report_summary_and_annotations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            codecov_json = self._setup_fixture(root, covered=3, count=4)

            summary_file = root / "step-summary.md"
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with (
                mock.patch.object(cov, "find_swiftc", return_value=None),
                mock.patch.object(cov.subprocess, "run", side_effect=self._fake_subprocess_run(codecov_json)),
                mock.patch.object(cov, "find_llvm_cov", return_value=None),
                mock.patch.object(cov, "load_package_target_paths", return_value=[]),
                redirect_stdout(stdout_buf),
                redirect_stderr(stderr_buf),
            ):
                code = cov.main(
                    root_dir=root,
                    environ={
                        "usage_skip_tests": "true",
                        "GITHUB_ACTIONS": "true",
                        "GITHUB_STEP_SUMMARY": str(summary_file),
                    },
                    min_total=80.0,
                    min_targets={"PhaslitDSP": 90.0},
                )

            self.assertEqual(code, 1)
            out = stdout_buf.getvalue()
            err = stderr_buf.getvalue()
            self.assertIn("=== Code Coverage (Sources/) ===", out)
            self.assertIn(">= 90.0% [FAIL]", out)
            self.assertIn("::notice title=Code Coverage::", out)
            self.assertIn("::error title=Code Coverage Threshold::", out)
            self.assertIn("Total: 75.00% (3/4) < minimum 80.0%", err)
            self.assertIn("PhaslitDSP: 75.00% (3/4) < minimum 90.0%", err)
            summary_content = summary_file.read_text(encoding="utf-8")
            self.assertIn("### Threshold Violations", summary_content)
            self.assertIn("PhaslitDSP: 75.00% (3/4) < minimum 90.0%", summary_content)

    def test_no_threshold_flag_allows_below_minimum(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            codecov_json = self._setup_fixture(root, covered=1, count=4)

            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with (
                mock.patch.object(cov, "find_swiftc", return_value=None),
                mock.patch.object(cov.subprocess, "run", side_effect=self._fake_subprocess_run(codecov_json)),
                mock.patch.object(cov, "find_llvm_cov", return_value=None),
                mock.patch.object(cov, "load_package_target_paths", return_value=[]),
                redirect_stdout(stdout_buf),
                redirect_stderr(stderr_buf),
            ):
                code = cov.main(
                    root_dir=root,
                    environ={"usage_skip_tests": "true", "usage_no_threshold": "true"},
                    min_total=80.0,
                    min_targets={"PhaslitDSP": 90.0},
                )

            self.assertEqual(code, 0, msg=stderr_buf.getvalue())
            self.assertNotIn("Min Lines", stdout_buf.getvalue())
            self.assertEqual(stderr_buf.getvalue(), "")

    def test_filter_args_automatically_skip_thresholds_with_notice(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            codecov_json = self._setup_fixture(root, covered=1, count=4)

            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with (
                mock.patch.object(cov, "find_swiftc", return_value=None),
                mock.patch.object(cov.subprocess, "run", side_effect=self._fake_subprocess_run(codecov_json)),
                mock.patch.object(cov, "find_llvm_cov", return_value=None),
                mock.patch.object(cov, "load_package_target_paths", return_value=[]),
                redirect_stdout(stdout_buf),
                redirect_stderr(stderr_buf),
            ):
                code = cov.main(
                    root_dir=root,
                    environ={"usage_skip_tests": "true", "usage_filter": "PhaslitDSPTests"},
                    min_total=80.0,
                    min_targets={"PhaslitDSP": 90.0},
                )

            self.assertEqual(code, 0)
            self.assertNotIn("Min Lines", stdout_buf.getvalue())
            self.assertIn("Skipping coverage threshold checks", stderr_buf.getvalue())

    def test_run_tests_passes_clang_coverage_flags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            codecov_json = self._setup_fixture(root, covered=4, count=4)
            payload_backup = codecov_json.read_text(encoding="utf-8")
            recorded: list[list[str]] = []

            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            with (
                mock.patch.object(cov, "find_swiftc", return_value=None),
                mock.patch.object(
                    cov.subprocess,
                    "run",
                    side_effect=self._fake_subprocess_run(
                        codecov_json,
                        payload_backup=payload_backup,
                        recorded=recorded,
                    ),
                ),
                mock.patch.object(cov, "find_llvm_cov", return_value=None),
                mock.patch.object(cov, "load_package_target_paths", return_value=[]),
                redirect_stdout(stdout_buf),
                redirect_stderr(stderr_buf),
            ):
                code = cov.main(
                    root_dir=root,
                    environ={"usage_filter": "PhaslitDSPTests"},
                    min_total=75.0,
                    min_targets={"PhaslitDSP": 90.0},
                )

            self.assertEqual(code, 0, msg=stderr_buf.getvalue())
            self.assertEqual(len(recorded), 2)
            self.assertEqual(
                recorded[1],
                [
                    "swift",
                    "test",
                    "--package-path",
                    str(root),
                    "--enable-code-coverage",
                    "-Xcc",
                    "-fprofile-instr-generate",
                    "-Xcc",
                    "-fcoverage-mapping",
                    "--filter",
                    "PhaslitDSPTests",
                ],
            )


if __name__ == "__main__":
    unittest.main()
