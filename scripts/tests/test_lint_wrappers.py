from __future__ import annotations

import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from _loader import load_script_module

lint_shell = load_script_module("lint_shell", "lint-shell.py")
lint_swift = load_script_module("lint_swift", "lint-swift.py")
format_swift = load_script_module("format_swift", "format-swift.py")
lint_python = load_script_module("lint_python", "lint-python.py")
format_python = load_script_module("format_python", "format-python.py")


class LintShellTests(unittest.TestCase):
    def test_forwards_explicit_arguments_directly(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        code = lint_shell.main(["scripts/foo.sh", "scripts/bar.sh"], runner=fake_runner)
        self.assertEqual(code, 0)
        self.assertEqual(recorded, [["shellcheck", "scripts/foo.sh", "scripts/bar.sh"]])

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
                code = lint_shell.main([], root_dir=root, runner=fake_runner)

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
            (root / "build").mkdir()
            (root / "build" / "skip.sh").write_text("", encoding="utf-8")

            code = lint_shell.main([], root_dir=root, runner=fake_runner)

        self.assertEqual(code, 1)
        self.assertEqual(
            recorded,
            [["shellcheck", str(root / "scripts" / "a.sh"), str(root / "scripts" / "b.sh")]],
        )


class LintSwiftTests(unittest.TestCase):
    def test_runs_default_targets_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        root = Path("/work/phaslit")
        code = lint_swift.main([], root_dir=root, runner=fake_runner)
        self.assertEqual(code, 0)
        self.assertEqual(
            recorded,
            [
                [
                    "swift",
                    "format",
                    "lint",
                    "--strict",
                    "-r",
                    str(root / "Sources"),
                    str(root / "Tests"),
                    str(root / "Package.swift"),
                ]
            ],
        )

    def test_forwards_explicit_files_and_propagates_exit_code(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 2)

        code = lint_swift.main(["Sources/Foo.swift", "Tests/Bar.swift"], runner=fake_runner)
        self.assertEqual(code, 2)
        self.assertEqual(
            recorded,
            [["swift", "format", "lint", "--strict", "Sources/Foo.swift", "Tests/Bar.swift"]],
        )


class FormatSwiftTests(unittest.TestCase):
    def test_runs_default_targets_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        root = Path("/work/phaslit")
        code = format_swift.main([], root_dir=root, runner=fake_runner)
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

        code = format_swift.main(["Sources/Foo.swift", "Tests/Bar.swift"], runner=fake_runner)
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
        code = lint_python.main([], root_dir=root, runner=fake_runner)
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

        code = lint_python.main(["scripts/a.py", "scripts/b.py"], runner=fake_runner)
        self.assertEqual(code, 1)
        self.assertEqual(
            recorded,
            [
                ["ruff", "check", "scripts/a.py", "scripts/b.py"],
                ["ruff", "format", "--check", "scripts/a.py", "scripts/b.py"],
            ],
        )

    def test_propagates_format_check_failure_when_lint_passes(self) -> None:
        return_codes = iter([0, 1])

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, next(return_codes))

        code = lint_python.main(["scripts/a.py"], runner=fake_runner)
        self.assertEqual(code, 1)


class FormatPythonTests(unittest.TestCase):
    def test_runs_default_root_when_no_args(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            return subprocess.CompletedProcess(cmd, 0)

        root = Path("/work/phaslit")
        code = format_python.main([], root_dir=root, runner=fake_runner)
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

        code = format_python.main(["scripts/a.py", "scripts/b.py"], runner=fake_runner)
        self.assertEqual(code, 3)
        self.assertEqual(
            recorded,
            [
                ["ruff", "check", "--fix-only", "scripts/a.py", "scripts/b.py"],
                ["ruff", "format", "scripts/a.py", "scripts/b.py"],
            ],
        )


if __name__ == "__main__":
    unittest.main()
