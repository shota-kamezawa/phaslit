from __future__ import annotations

import io
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from _loader import load_script_module

compliance = load_script_module("check_compliance", "check-compliance.py")


def _sanitized_git_env() -> dict[str, str]:
    return {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}


def _git(repo: Path, *args: str) -> None:
    subprocess.run(  # noqa: S603  # fixed git command against temporary test repository
        ["git", "-C", str(repo), *args],  # noqa: S607  # uses git from PATH
        check=True,
        capture_output=True,
        text=True,
        env=_sanitized_git_env(),
    )


def _init_git_repo(repo: Path) -> None:
    _git(repo, "init")
    _git(repo, "config", "user.email", "test@example.com")
    _git(repo, "config", "user.name", "Test User")
    _git(repo, "config", "commit.gpgsign", "false")


class ParseArgsTests(unittest.TestCase):
    def test_defaults_to_repository_mode(self) -> None:
        self.assertEqual(compliance.parse_args([]).mode, "repository")

    def test_staged_flag(self) -> None:
        self.assertEqual(compliance.parse_args(["--staged"]).mode, "staged")

    def test_help_exits_zero(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf), self.assertRaises(SystemExit) as ctx:
            compliance.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("Usage:", buf.getvalue())

    def test_unknown_arg_exits_two(self) -> None:
        buf = io.StringIO()
        with redirect_stderr(buf), self.assertRaises(SystemExit) as ctx:
            compliance.parse_args(["--unknown"])
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("Unknown argument", buf.getvalue())


class PatternAndExtensionTests(unittest.TestCase):
    def test_private_api_pattern_respects_identifier_boundaries(self) -> None:
        self.assertIsNotNone(compliance.PRIVATE_API_PATTERN.search("/System/Library/PrivateFrameworks/Foo"))
        self.assertIsNotNone(compliance.PRIVATE_API_PATTERN.search("let h = dlopen(path, 0)"))
        self.assertIsNotNone(compliance.PRIVATE_API_PATTERN.search("dlsym(h, name)"))
        self.assertIsNone(compliance.PRIVATE_API_PATTERN.search("let my_dlopen_wrapper = 1"))
        self.assertIsNone(compliance.PRIVATE_API_PATTERN.search("func customdlsym() {}"))

    def test_audio_extension_detection_is_case_insensitive(self) -> None:
        for name in (
            "a.mp3",
            "B.MP3",
            "dir/clip.WaV",
            "x.m4a",
            "x.FLAC",
            "x.aiff",
            "x.AAC",
        ):
            with self.subTest(name=name):
                self.assertTrue(compliance.is_audio_asset(name))

        for name in ("a.swift", "mp3.txt", "README.md", "icon.png", "audio.wav.bak"):
            with self.subTest(name=name):
                self.assertFalse(compliance.is_audio_asset(name))


class RepositoryComplianceIntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        patcher = mock.patch.dict(os.environ, _sanitized_git_env(), clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_non_git_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = compliance.main([], root_dir=Path(tmp))
            self.assertEqual(code, 1)
            self.assertIn("not inside a git repository", err.getvalue())

    def test_clean_repository_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _init_git_repo(repo)
            (repo / "Sources").mkdir()
            (repo / "Sources/Clean.swift").write_text(
                'import Foundation\nlet safe_dlopen_name = "ok"\n',
                encoding="utf-8",
            )
            (repo / "Sources/Binary.dat").write_bytes(b"\x00PrivateFrameworks\x00dlopen")
            _git(repo, "add", ".")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = compliance.main([], root_dir=repo)
            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertIn("OK: compliance checks passed (mode: repository)", out.getvalue())

    def test_repository_mode_detects_private_api_and_audio_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _init_git_repo(repo)
            (repo / "Sources").mkdir()
            (repo / "Resources").mkdir()
            (repo / "Sources/Bad.swift").write_text("let handle = dlopen(nil, 0)\n", encoding="utf-8")
            (repo / "Resources/Info.plist").write_text("PrivateFrameworks", encoding="utf-8")
            (repo / "sample.WAV").write_bytes(b"RIFF")
            _git(repo, "add", ".")

            err = io.StringIO()
            with redirect_stderr(err):
                code = compliance.main([], root_dir=repo)
            self.assertEqual(code, 1)
            msg = err.getvalue()
            self.assertIn("Sources/Bad.swift:1:", msg)
            self.assertIn("Resources/Info.plist:1:", msg)
            self.assertIn("sample.WAV", msg)

    def test_staged_mode_only_flags_staged_violations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _init_git_repo(repo)
            (repo / "Sources").mkdir()
            (repo / "Sources/App.swift").write_text("let x = 1\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "initial")

            # Unstaged private API and audio file should NOT fail --staged
            (repo / "Sources/App.swift").write_text('let h = dlsym(nil, "x")\n', encoding="utf-8")
            (repo / "untracked.mp3").write_bytes(b"ID3")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = compliance.main(["--staged"], root_dir=repo)
            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertIn("mode: staged", out.getvalue())

            # Once staged, both violations must be caught
            _git(repo, "add", "Sources/App.swift", "untracked.mp3")
            err2 = io.StringIO()
            with redirect_stderr(err2):
                code2 = compliance.main(["--staged"], root_dir=repo)
            self.assertEqual(code2, 1)
            self.assertIn("Sources/App.swift", err2.getvalue())
            self.assertIn("untracked.mp3", err2.getvalue())

    def test_real_repository_passes(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        out = io.StringIO()
        err = io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = compliance.main([], root_dir=repo_root)
        self.assertEqual(code, 0, msg=err.getvalue())


class GitEnvironmentIsolationTests(unittest.TestCase):
    def test_integration_suite_isolates_inherited_git_env_vars(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        with (
            tempfile.TemporaryDirectory() as tmp,
            mock.patch.dict(
                os.environ,
                {
                    "GIT_DIR": str(repo_root / ".git"),
                    "GIT_INDEX_FILE": str(repo_root / ".git" / "index"),
                    "GIT_WORK_TREE": str(repo_root),
                },
            ),
        ):
            suite_case = RepositoryComplianceIntegrationTests("test_non_git_directory_fails")
            suite_case.setUp()
            try:
                err = io.StringIO()
                with redirect_stderr(err):
                    code = compliance.main([], root_dir=Path(tmp))
                self.assertEqual(code, 1)
                self.assertIn("not inside a git repository", err.getvalue())
            finally:
                suite_case.doCleanups()


if __name__ == "__main__":
    unittest.main()
