from __future__ import annotations

import io
import shlex
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from _loader import load_task_module

lint_shell = load_task_module("lint_shell", "lint/shell.py")
lint_swift = load_task_module("lint_swift", "lint/swift.py")
format_swift = load_task_module("format_swift", "format/swift.py")
lint_python = load_task_module("lint_python", "lint/python.py")
format_python = load_task_module("format_python", "format/python.py")


class LintShellTests(unittest.TestCase):
    def test_forwards_explicit_arguments_directly(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        code = lint_shell.main(
            environ={"usage_paths": "mise-tasks/foo.sh mise-tasks/bar.sh"},
            runner=fake_runner,
        )
        self.assertEqual(code, 0)
        self.assertEqual(recorded, [["shellcheck", "mise-tasks/foo.sh", "mise-tasks/bar.sh"]])

    def test_skips_cleanly_when_no_shell_scripts_exist(self) -> None:
        called = False

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            nonlocal called
            called = True
            return subprocess.CompletedProcess(cmd, 0)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Pruned directories should be ignored
            for pruned in (".git", ".build", "build"):
                d = root / pruned
                d.mkdir()
                (d / "ignored.sh").write_text("#!/bin/sh\n", encoding="utf-8")

            out = io.StringIO()
            with redirect_stdout(out):
                code = lint_shell.main(environ={}, root_dir=root, runner=fake_runner)

        self.assertEqual(code, 0)
        self.assertFalse(called)
        self.assertIn("No shell scripts found; skipping shellcheck.", out.getvalue())

    def test_discovers_non_pruned_shell_scripts_sorted(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 1)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "scripts" / "b.sh").write_text("", encoding="utf-8")
            (root / "scripts" / "a.sh").write_text("", encoding="utf-8")
            (root / "mise-tasks" / "build").mkdir(parents=True)
            (root / "mise-tasks" / "build" / "swift.sh").write_text("", encoding="utf-8")
            (root / "build").mkdir()
            (root / "build" / "skip.sh").write_text("", encoding="utf-8")

            code = lint_shell.main(environ={}, root_dir=root, runner=fake_runner)

        self.assertEqual(code, 1)
        self.assertEqual(
            recorded,
            [
                [
                    "shellcheck",
                    str(root / "mise-tasks" / "build" / "swift.sh"),
                    str(root / "scripts" / "a.sh"),
                    str(root / "scripts" / "b.sh"),
                ]
            ],
        )


class LintSwiftTests(unittest.TestCase):
    def test_runs_default_targets_and_format_check_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sources").mkdir()
            (root / "Tests").mkdir()
            src_file = root / "Sources" / "A.swift"
            test_file = root / "Tests" / "B.swift"
            pkg_file = root / "Package.swift"
            content_map = {
                str(src_file): "let a = 1\n",
                str(test_file): "let b = 2\n",
                str(pkg_file): "let pkg = 3\n",
            }
            for path_str, text in content_map.items():
                Path(path_str).write_text(text, encoding="utf-8")

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                recorded.append(cmd)
                if cmd[:3] == ["swift", "format", "format"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=content_map[cmd[3]], stderr="")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            code = lint_swift.main(environ={}, root_dir=root, runner=fake_runner, stderr=err)

        self.assertEqual(code, 0)
        self.assertEqual(err.getvalue(), "")
        self.assertEqual(
            recorded[0],
            [
                "swift",
                "format",
                "lint",
                "--strict",
                "-r",
                str(root / "Sources"),
                str(root / "Tests"),
                str(root / "Package.swift"),
            ],
        )
        self.assertEqual(
            sorted(recorded[1:]),
            sorted(
                [
                    ["swift", "format", "format", str(src_file)],
                    ["swift", "format", "format", str(test_file)],
                    ["swift", "format", "format", str(pkg_file)],
                ]
            ),
        )

    def test_forwards_explicit_files_and_dirs_and_propagates_lint_exit_code(self) -> None:
        recorded: list[list[str]] = []

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target_dir = root / "Sources"
            target_dir.mkdir()
            nested_file = target_dir / "Nested.swift"
            explicit_file = root / "Standalone.swift"
            content_map = {
                str(nested_file): "let n = 1\n",
                str(explicit_file): "let s = 2\n",
            }
            for path_str, text in content_map.items():
                Path(path_str).write_text(text, encoding="utf-8")

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                recorded.append(cmd)
                if cmd[:3] == ["swift", "format", "format"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout=content_map[cmd[3]], stderr="")
                return subprocess.CompletedProcess(cmd, 2)

            err = io.StringIO()
            code = lint_swift.main(
                environ={"usage_paths": shlex.join([str(target_dir), str(explicit_file)])},
                runner=fake_runner,
                stderr=err,
            )

        self.assertEqual(code, 2)
        self.assertEqual(err.getvalue(), "")
        self.assertEqual(
            recorded[0],
            ["swift", "format", "lint", "--strict", str(target_dir), str(explicit_file)],
        )
        self.assertEqual(
            sorted(recorded[1:]),
            sorted(
                [
                    ["swift", "format", "format", str(nested_file)],
                    ["swift", "format", "format", str(explicit_file)],
                ]
            ),
        )

    def test_detects_format_drift_and_prints_unified_diff(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            swift_file = Path(tmp) / "Drift.swift"
            swift_file.write_text("import Testing\n@testable import Foo\n", encoding="utf-8")

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:3] == ["swift", "format", "format"]:
                    return subprocess.CompletedProcess(
                        cmd,
                        0,
                        stdout="import Testing\n\n@testable import Foo\n",
                        stderr="",
                    )
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            code = lint_swift.main(
                environ={"usage_paths": shlex.join([str(swift_file)])},
                runner=fake_runner,
                stderr=err,
            )

        self.assertEqual(code, 1)
        output = err.getvalue()
        self.assertIn(f"--- {swift_file}", output)
        self.assertIn(f"+++ {swift_file} (formatted)", output)
        self.assertIn("Swift formatting drift detected in 1 file(s). Run 'mise run format:swift' to fix.", output)

    def test_reports_formatter_nonzero_exit_code(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            swift_file = Path(tmp) / "Bad.swift"
            swift_file.write_text("let x = (\n", encoding="utf-8")

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:3] == ["swift", "format", "format"]:
                    return subprocess.CompletedProcess(cmd, 3, stdout="", stderr="parse failure")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            code = lint_swift.main(
                environ={"usage_paths": shlex.join([str(swift_file)])},
                runner=fake_runner,
                stderr=err,
            )

        self.assertEqual(code, 3)
        self.assertIn(f"Error formatting {swift_file}: parse failure", err.getvalue())

    def test_reports_missing_explicit_file_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing_file = Path(tmp) / "Missing.swift"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            code = lint_swift.main(
                environ={"usage_paths": shlex.join([str(missing_file)])},
                runner=fake_runner,
                stderr=err,
            )

        self.assertEqual(code, 1)
        self.assertIn(f"Error formatting {missing_file}:", err.getvalue())

    def test_check_formatting_returns_zero_for_empty_list(self) -> None:
        self.assertEqual(lint_swift.check_formatting([]), 0)


class FormatSwiftTests(unittest.TestCase):
    def test_runs_default_targets_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        root = Path("/work/phaslit")
        code = format_swift.main(environ={}, root_dir=root, runner=fake_runner)
        self.assertEqual(code, 0)
        self.assertEqual(
            recorded,
            [
                [
                    "swift",
                    "format",
                    "format",
                    "--in-place",
                    "-r",
                    str(root / "Sources"),
                    str(root / "Tests"),
                    str(root / "Package.swift"),
                ]
            ],
        )

    def test_formats_only_explicit_files_and_propagates_exit_code(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 3)

        code = format_swift.main(
            environ={"usage_paths": "Sources/Foo.swift Tests/Bar.swift"},
            runner=fake_runner,
        )
        self.assertEqual(code, 3)
        self.assertEqual(
            recorded,
            [["swift", "format", "format", "--in-place", "Sources/Foo.swift", "Tests/Bar.swift"]],
        )


class LintPythonTests(unittest.TestCase):
    def test_runs_default_root_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        root = Path("/work/phaslit")
        code = lint_python.main(environ={}, root_dir=root, runner=fake_runner)
        self.assertEqual(code, 0)
        self.assertEqual(
            recorded,
            [
                ["ruff", "check", str(root)],
                ["ruff", "format", "--check", str(root)],
            ],
        )

    def test_forwards_explicit_files_and_propagates_first_nonzero_exit_code(self) -> None:
        recorded: list[list[str]] = []
        return_codes = iter([1, 2])

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, next(return_codes))

        code = lint_python.main(
            environ={"usage_paths": "mise-tasks/a.py mise-tasks/b.py"},
            runner=fake_runner,
        )
        self.assertEqual(code, 1)
        self.assertEqual(
            recorded,
            [
                ["ruff", "check", "mise-tasks/a.py", "mise-tasks/b.py"],
                ["ruff", "format", "--check", "mise-tasks/a.py", "mise-tasks/b.py"],
            ],
        )

    def test_propagates_format_check_failure_when_lint_passes(self) -> None:
        return_codes = iter([0, 1])

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, next(return_codes))

        code = lint_python.main(environ={"usage_paths": "mise-tasks/a.py"}, runner=fake_runner)
        self.assertEqual(code, 1)


class FormatPythonTests(unittest.TestCase):
    def test_runs_default_root_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        root = Path("/work/phaslit")
        code = format_python.main(environ={}, root_dir=root, runner=fake_runner)
        self.assertEqual(code, 0)
        self.assertEqual(
            recorded,
            [
                ["ruff", "check", "--fix-only", str(root)],
                ["ruff", "format", str(root)],
            ],
        )

    def test_formats_only_explicit_files_and_propagates_exit_code(self) -> None:
        recorded: list[list[str]] = []
        return_codes = iter([0, 3])

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, next(return_codes))

        code = format_python.main(
            environ={"usage_paths": "mise-tasks/a.py mise-tasks/b.py"},
            runner=fake_runner,
        )
        self.assertEqual(code, 3)
        self.assertEqual(
            recorded,
            [
                ["ruff", "check", "--fix-only", "mise-tasks/a.py", "mise-tasks/b.py"],
                ["ruff", "format", "mise-tasks/a.py", "mise-tasks/b.py"],
            ],
        )


if __name__ == "__main__":
    unittest.main()
