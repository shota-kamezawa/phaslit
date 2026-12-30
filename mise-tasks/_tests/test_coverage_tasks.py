from __future__ import annotations

import importlib.util
import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from _loader import load_task_module

scov = load_task_module("run_script_coverage", "coverage/tasks.py")

TASKS_DIR = Path(__file__).resolve().parent.parent


class ThresholdConfigIntegrityTests(unittest.TestCase):
    def test_thresholds_are_within_valid_percentage_range(self) -> None:
        self.assertGreaterEqual(scov.MIN_TOTAL_LINE_COVERAGE, 0.0)
        self.assertLessEqual(scov.MIN_TOTAL_LINE_COVERAGE, 100.0)
        self.assertGreaterEqual(scov.MIN_FILE_LINE_COVERAGE, 0.0)
        self.assertLessEqual(scov.MIN_FILE_LINE_COVERAGE, 100.0)
        for key, threshold in scov.MIN_FILE_LINE_COVERAGE_OVERRIDES.items():
            with self.subTest(script=key):
                self.assertGreaterEqual(threshold, 0.0)
                self.assertLessEqual(threshold, 100.0)

    def test_override_keys_match_existing_tasks(self) -> None:
        existing_paths = scov.discover_task_files(TASKS_DIR)
        existing_names = {p.name for p in existing_paths}
        existing_rel = {f"mise-tasks/{p.relative_to(TASKS_DIR).as_posix()}" for p in existing_paths}
        for key in scov.MIN_FILE_LINE_COVERAGE_OVERRIDES:
            self.assertTrue(
                key in existing_names or key in existing_rel,
                msg=f"Unknown task in MIN_FILE_LINE_COVERAGE_OVERRIDES: {key}",
            )


class OptionsFromEnvTests(unittest.TestCase):
    def test_defaults(self) -> None:
        opts = scov.options_from_env({})
        self.assertTrue(opts.enforce_thresholds)
        self.assertFalse(opts.show_missing)
        self.assertEqual(opts.verbosity, 2)
        self.assertEqual(opts.pattern, "test_*.py")
        self.assertIsNone(opts.test_name_pattern)
        self.assertFalse(scov.is_partial_test_run(opts))

    def test_all_flags(self) -> None:
        opts = scov.options_from_env(
            {
                "usage_no_threshold": "true",
                "usage_show_missing": "true",
                "usage_quiet": "true",
                "usage_pattern": "test_build*.py",
                "usage_test_name_pattern": "OptionsFromEnv",
            }
        )
        self.assertFalse(opts.enforce_thresholds)
        self.assertTrue(opts.show_missing)
        self.assertEqual(opts.verbosity, 0)
        self.assertEqual(opts.pattern, "test_build*.py")
        self.assertEqual(opts.test_name_pattern, "OptionsFromEnv")
        self.assertTrue(scov.is_partial_test_run(opts))

    def test_verbose_overrides_quiet(self) -> None:
        opts = scov.options_from_env({"usage_quiet": "true", "usage_verbose": "true"})
        self.assertEqual(opts.verbosity, 2)


class LineCollectionTests(unittest.TestCase):
    def test_excludes_main_guard_type_checking_and_pragma_blocks(self) -> None:
        source = "\n".join(
            [
                "from __future__ import annotations",  # 1
                "import typing",  # 2
                "from typing import TYPE_CHECKING",  # 3
                "",  # 4
                "if TYPE_CHECKING:",  # 5
                "    AliasA = int",  # 6 (excluded)
                "if typing.TYPE_CHECKING:",  # 7
                "    AliasB = str",  # 8 (excluded)
                "",  # 9
                "def compute(",  # 10
                "    value: int,",  # 11 (annotation only)
                ") -> int:",  # 12 (annotation only)
                "    if value < 0:  # pragma: no cover",  # 13 (excluded)
                "        return -1",  # 14 (excluded)
                "    x = value + 1",  # 15
                "    return x",  # 16
                "",  # 17
                'if __name__ == "__main__":',  # 18
                "    raise SystemExit(0)",  # 19 (excluded)
                'if "__main__" == __name__:',  # 20
                "    raise SystemExit(1)",  # 21 (excluded)
            ]
        )
        excluded = scov.collect_excluded_lines(source)
        self.assertTrue({6, 8, 13, 14, 19, 21}.issubset(excluded))
        self.assertNotIn(15, excluded)
        self.assertNotIn(16, excluded)
        self.assertNotIn(18, excluded)

        exec_lines = scov.collect_executable_lines(source, "<sample>")
        self.assertIn(15, exec_lines)
        self.assertIn(16, exec_lines)
        for should_exclude in (6, 8, 11, 12, 13, 14, 19, 21):
            self.assertNotIn(should_exclude, exec_lines)

    def test_format_line_ranges(self) -> None:
        # Given
        cases = (
            ("empty list -> dash", [], "-"),
            ("single line", [5], "5"),
            ("unsorted with duplicates and runs", [10, 2, 3, 4, 7, 11, 12, 3], "2-4, 7, 10-12"),
        )

        for label, lines, expected in cases:
            with self.subTest(case=label):
                # When
                actual = scov.format_line_ranges(lines)

                # Then
                self.assertEqual(actual, expected)

    def test_normalize_test_name_pattern(self) -> None:
        # Given
        cases = (
            ("plain substring wrapped with wildcards", "ParseArgs", "*ParseArgs*"),
            ("existing asterisk preserved", "test_*", "test_*"),
            ("existing question mark preserved", "test_?", "test_?"),
        )

        for label, pattern, expected in cases:
            with self.subTest(case=label):
                # When
                actual = scov.normalize_test_name_pattern(pattern)

                # Then
                self.assertEqual(actual, expected)

    def test_discover_task_files_missing_dir(self) -> None:
        self.assertEqual(scov.discover_task_files(Path("/nonexistent/mise-tasks/dir")), [])

    def test_discover_task_files_includes_lib_and_excludes_tests_and_pycache(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tasks_dir = Path(tmp) / "mise-tasks"
            for rel in (
                "zeta.py",
                "alpha.py",
                "_lib/shared.py",
                "_lib/__pycache__/shared.cpython-315.py",
                "_tests/test_alpha.py",
                "__pycache__/alpha.cpython-315.py",
            ):
                target = tasks_dir / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("VALUE = 1\n", encoding="utf-8")
            (tasks_dir / "nested.py").mkdir()

            found = [p.relative_to(tasks_dir).as_posix() for p in scov.discover_task_files(tasks_dir)]
            self.assertEqual(found, ["_lib/shared.py", "alpha.py", "zeta.py"])


class LineTracingTests(unittest.TestCase):
    def _run_dynamic_sample(self, prefer_monitoring: bool) -> tuple[set[int], set[int]]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            target = tmp_path / "sample-target.py"
            other = tmp_path / "untouched.py"
            target.write_text(
                "\n".join(
                    [
                        "def branch(flag: bool) -> int:",
                        "    if flag:",
                        "        return 10",
                        "    return 20",
                        "",
                        'if __name__ == "__main__":',
                        "    raise SystemExit(0)",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            other.write_text("VALUE = 42\n", encoding="utf-8")

            mod_name = f"_cov_sample_{id(self)}_{prefer_monitoring}"

            def exercise() -> int:
                spec = importlib.util.spec_from_file_location(mod_name, target)
                assert spec is not None and spec.loader is not None
                mod = importlib.util.module_from_spec(spec)
                sys.modules[mod_name] = mod
                try:
                    spec.loader.exec_module(mod)
                    return mod.branch(True)
                finally:
                    sys.modules.pop(mod_name, None)

            val, hits = scov.run_with_line_tracing(
                {str(target)},
                exercise,
                prefer_monitoring=prefer_monitoring,
            )
            self.assertEqual(val, 10)
            target_real = os.path.realpath(target)
            exec_lines = scov.collect_executable_lines(target.read_text(encoding="utf-8"), target_real)
            return hits[target_real], exec_lines

    def test_sys_monitoring_records_executed_lines_accurately(self) -> None:
        hit, exec_lines = self._run_dynamic_sample(prefer_monitoring=True)
        self.assertIn(1, hit)
        self.assertIn(2, hit)
        self.assertIn(3, hit)
        self.assertNotIn(4, hit)
        self.assertEqual(sorted(exec_lines - hit), [4])

    def test_trace_fallback_records_executed_lines_accurately(self) -> None:
        hit, exec_lines = self._run_dynamic_sample(prefer_monitoring=False)
        self.assertIn(1, hit)
        self.assertIn(2, hit)
        self.assertIn(3, hit)
        self.assertNotIn(4, hit)
        self.assertEqual(sorted(exec_lines - hit), [4])

    def test_falls_back_to_trace_when_no_monitoring_tool_id_available(self) -> None:
        with (
            mock.patch.object(scov, "_acquire_monitoring_tool_id", return_value=None),
            mock.patch.object(scov, "_run_with_trace", return_value=("ok", {})) as trace_mock,
        ):
            result, hits = scov.run_with_line_tracing(set(), lambda: "ok")
        self.assertEqual(result, "ok")
        self.assertEqual(hits, {})
        trace_mock.assert_called_once()


class ThresholdEvaluationTests(unittest.TestCase):
    def _file_cov(self, rel_path: str, covered: int, count: int) -> scov.FileCoverage:
        exec_lines = frozenset(range(1, count + 1))
        cov_lines = frozenset(range(1, covered + 1))
        missing = tuple(range(covered + 1, count + 1))
        return scov.FileCoverage(
            rel_path=rel_path,
            executable_lines=exec_lines,
            covered_lines=cov_lines,
            missing_lines=missing,
        )

    def test_exact_boundary_passes(self) -> None:
        files = [
            self._file_cov("mise-tasks/a.py", 80, 100),
            self._file_cov("mise-tasks/b.py", 75, 100),
        ]
        violations = scov.evaluate_thresholds(
            files,
            155,
            200,
            min_total=77.5,
            min_file=75.0,
            min_files={"a.py": 80.0},
        )
        self.assertEqual(violations, [])

    def test_reports_total_file_and_missing_override_violations(self) -> None:
        files = [
            self._file_cov("mise-tasks/a.py", 74, 100),
            self._file_cov("mise-tasks/b.py", 84, 100),
        ]
        violations = scov.evaluate_thresholds(
            files,
            158,
            200,
            min_total=80.0,
            min_file=75.0,
            min_files={"mise-tasks/b.py": 85.0, "mise-tasks/missing.py": 70.0},
        )
        scopes = [v.scope for v in violations]
        self.assertEqual(scopes, ["Total", "mise-tasks/a.py", "mise-tasks/b.py", "mise-tasks/missing.py"])
        self.assertIn("79.00% (158/200) < minimum 80.0%", violations[0].format_message())
        self.assertIn("missing from coverage data", violations[3].format_message())

    def test_zero_lines_returns_100_percent(self) -> None:
        self.assertEqual(scov.pct(0, 0), 100.0)
        empty = self._file_cov("mise-tasks/empty.py", 0, 0)
        self.assertEqual(empty.percentage, 100.0)


class FormattingTests(unittest.TestCase):
    def _sample_files(self) -> list[scov.FileCoverage]:
        return [
            scov.FileCoverage(
                rel_path="mise-tasks/alpha.py",
                executable_lines=frozenset({1, 2, 3, 4}),
                covered_lines=frozenset({1, 2, 3}),
                missing_lines=(4,),
            ),
            scov.FileCoverage(
                rel_path="mise-tasks/beta.py",
                executable_lines=frozenset({1, 2}),
                covered_lines=frozenset({1, 2}),
                missing_lines=(),
            ),
        ]

    def test_plain_report_with_thresholds_and_missing(self) -> None:
        report = scov.format_plain_report(
            self._sample_files(),
            5,
            6,
            min_total=80.0,
            min_file=80.0,
            show_missing=True,
        )
        self.assertIn("=== Python Task Coverage (mise-tasks/, 2 files) ===", report)
        self.assertIn("Min Lines", report)
        self.assertIn("Missing", report)
        self.assertIn(">= 80.0% [FAIL]", report)
        self.assertIn(">= 80.0% [PASS]", report)
        self.assertIn("4", report)

    def test_plain_report_without_thresholds(self) -> None:
        report = scov.format_plain_report(self._sample_files(), 5, 6)
        self.assertNotIn("Min Lines", report)
        self.assertNotIn("Missing", report)

    def test_github_notice_error_and_summary(self) -> None:
        files = self._sample_files()
        notice = scov.format_github_notice(files, 5, 6)
        self.assertIn("::notice title=Python Task Coverage::", notice)
        self.assertIn("alpha.py: 75.0%", notice)

        violations = [scov.ThresholdViolation("mise-tasks/alpha.py", 75.0, 3, 4, 80.0)]
        err = scov.format_github_threshold_error(violations)
        self.assertIn("::error title=Python Task Coverage Threshold::", err)

        summary_with = scov.format_github_step_summary(
            files,
            5,
            6,
            min_total=80.0,
            min_file=80.0,
            violations=violations,
        )
        self.assertIn("## Python Task Coverage", summary_with)
        self.assertIn("| File | Lines | Min Lines |", summary_with)
        self.assertIn("### Threshold Violations", summary_with)

        summary_without = scov.format_github_step_summary(files, 5, 6)
        self.assertIn("| File | Lines |", summary_without)
        self.assertNotIn("Min Lines", summary_without)

    def test_threshold_format_helpers_with_none(self) -> None:
        self.assertEqual(scov.fmt_threshold_plain(90.0, None), "-")
        self.assertEqual(scov.fmt_threshold_md(90.0, None), "-")


class MainIntegrationTests(unittest.TestCase):
    def _create_mini_repo(
        self,
        root: Path,
        *,
        cover_branch: bool = True,
        failing_test: bool = False,
        tag: str = "demo",
    ) -> None:
        scripts_dir = root / "mise-tasks"
        tests_dir = scripts_dir / "_tests"
        tests_dir.mkdir(parents=True, exist_ok=True)

        (scripts_dir / "mini-tool.py").write_text(
            "\n".join(
                [
                    "#!/usr/bin/env python3",
                    "def run(flag: bool) -> int:",
                    "    if flag:",
                    "        x = 1",
                    "        return x",
                    "    y = 2",
                    "    z = y + 1",
                    "    return z",
                    "",
                    'if __name__ == "__main__":',
                    "    raise SystemExit(0)",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        mod_key = f"mini_tool_{tag}"
        test_lines = [
            "import importlib.util",
            "import sys",
            "import unittest",
            "from pathlib import Path",
            "",
            f'MOD_KEY = "{mod_key}"',
            'SCRIPT = Path(__file__).resolve().parent.parent / "mini-tool.py"',
            "spec = importlib.util.spec_from_file_location(MOD_KEY, SCRIPT)",
            "mod = importlib.util.module_from_spec(spec)",
            "sys.modules[MOD_KEY] = mod",
            "spec.loader.exec_module(mod)",
            "",
            "class MiniToolTests(unittest.TestCase):",
            "    def test_true_branch(self):",
            f"        self.assertEqual(mod.run(True), {'999' if failing_test else '1'})",
        ]
        if cover_branch:
            test_lines.extend(
                [
                    "    def test_false_branch(self):",
                    "        self.assertEqual(mod.run(False), 3)",
                ]
            )
        (tests_dir / f"test_mini_{tag}.py").write_text("\n".join(test_lines) + "\n", encoding="utf-8")

    def _cleanup_mini_modules(self, tag: str) -> None:
        for key in (f"mini_tool_{tag}", f"test_mini_{tag}"):
            sys.modules.pop(key, None)

    def test_passes_and_emits_github_notice_and_summary(self) -> None:
        tag = "pass_gh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._create_mini_repo(root, cover_branch=True, tag=tag)
            summary_file = root / "summary.md"
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            test_buf = io.StringIO()
            try:
                with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
                    code = scov.main(
                        root_dir=root,
                        environ={
                            "usage_quiet": "true",
                            "usage_show_missing": "true",
                            "GITHUB_ACTIONS": "true",
                            "GITHUB_STEP_SUMMARY": str(summary_file),
                        },
                        min_total=90.0,
                        min_file=90.0,
                        test_stream=test_buf,
                    )
            finally:
                self._cleanup_mini_modules(tag)

            self.assertEqual(code, 0, msg=stderr_buf.getvalue())
            out = stdout_buf.getvalue()
            self.assertIn("mise-tasks/mini-tool.py", out)
            self.assertIn("100.0%", out)
            self.assertIn("::notice title=Python Task Coverage::", out)
            summary_text = summary_file.read_text(encoding="utf-8")
            self.assertIn("## Python Task Coverage", summary_text)
            self.assertIn("mise-tasks/mini-tool.py", summary_text)

    def test_threshold_failure_returns_one_and_emits_error_annotation(self) -> None:
        tag = "fail_thresh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._create_mini_repo(root, cover_branch=False, tag=tag)
            summary_file = root / "summary.md"
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            test_buf = io.StringIO()
            try:
                with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
                    code = scov.main(
                        root_dir=root,
                        environ={
                            "usage_quiet": "true",
                            "GITHUB_ACTIONS": "true",
                            "GITHUB_STEP_SUMMARY": str(summary_file),
                        },
                        min_total=95.0,
                        min_file=95.0,
                        test_stream=test_buf,
                    )
            finally:
                self._cleanup_mini_modules(tag)

            self.assertEqual(code, 1)
            self.assertIn("::error title=Python Task Coverage Threshold::", stdout_buf.getvalue())
            self.assertIn("threshold check failed", stderr_buf.getvalue())
            self.assertIn("### Threshold Violations", summary_file.read_text(encoding="utf-8"))

    def test_no_threshold_and_partial_filter_skip_threshold_checks(self) -> None:
        tag = "partial"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._create_mini_repo(root, cover_branch=False, tag=tag)
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            test_buf = io.StringIO()
            try:
                with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
                    code_no_thresh = scov.main(
                        root_dir=root,
                        environ={"usage_quiet": "true", "usage_no_threshold": "true"},
                        min_total=99.0,
                        min_file=99.0,
                        test_stream=test_buf,
                    )
                self._cleanup_mini_modules(tag)
                stdout_buf2 = io.StringIO()
                stderr_buf2 = io.StringIO()
                with redirect_stdout(stdout_buf2), redirect_stderr(stderr_buf2):
                    code_partial = scov.main(
                        root_dir=root,
                        environ={"usage_quiet": "true", "usage_test_name_pattern": "test_true_branch"},
                        min_total=99.0,
                        min_file=99.0,
                        test_stream=test_buf,
                    )
            finally:
                self._cleanup_mini_modules(tag)

            self.assertEqual(code_no_thresh, 0)
            self.assertNotIn("Min Lines", stdout_buf.getvalue())
            self.assertEqual(code_partial, 0)
            self.assertNotIn("Min Lines", stdout_buf2.getvalue())
            self.assertIn("Skipping coverage threshold checks", stderr_buf2.getvalue())

    def test_failing_unit_test_returns_one_without_coverage_report(self) -> None:
        tag = "fail_unit"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._create_mini_repo(root, cover_branch=False, failing_test=True, tag=tag)
            stdout_buf = io.StringIO()
            stderr_buf = io.StringIO()
            test_buf = io.StringIO()
            try:
                with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
                    code = scov.main(
                        root_dir=root,
                        environ={"usage_quiet": "true"},
                        test_stream=test_buf,
                    )
            finally:
                self._cleanup_mini_modules(tag)

            self.assertEqual(code, 1)
            self.assertNotIn("=== Python Task Coverage", stdout_buf.getvalue())

    def test_missing_tasks_or_tests_dir_or_zero_tests_returns_one(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(scov.main(root_dir=root, environ={"usage_quiet": "true"}), 1)
            self.assertIn("No Python task files found", err.getvalue())

            (root / "mise-tasks").mkdir()
            (root / "mise-tasks" / "only.py").write_text("X = 1\n", encoding="utf-8")
            err2 = io.StringIO()
            with redirect_stderr(err2):
                self.assertEqual(scov.main(root_dir=root, environ={"usage_quiet": "true"}), 1)
            self.assertIn("Tests directory not found", err2.getvalue())

            (root / "mise-tasks" / "_tests").mkdir()
            err3 = io.StringIO()
            with redirect_stderr(err3):
                self.assertEqual(
                    scov.main(
                        root_dir=root,
                        environ={"usage_quiet": "true", "usage_test_name_pattern": "does_not_match_anything"},
                        test_stream=io.StringIO(),
                    ),
                    1,
                )
            self.assertIn("No tests were discovered", err3.getvalue())


if __name__ == "__main__":
    unittest.main()
