from __future__ import annotations

import hashlib
import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_script_module

ci_helpers = load_script_module("ci_helpers", "ci-helpers.py")


class SwiftVersionHashTests(unittest.TestCase):
    def test_prints_version_and_writes_sha256_to_github_output(self) -> None:
        sample = "Apple Swift version 6.2 (swiftlang-6.2)\nTarget: arm64-apple-macosx26.0\n"
        expected_hash = hashlib.sha256(sample.encode("utf-8")).hexdigest()

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            self.assertEqual(cmd, ["swift", "--version"])
            return subprocess.CompletedProcess(cmd, 0, stdout=sample, stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            gh_output = Path(tmp) / "github-output.txt"
            out = io.StringIO()
            with redirect_stdout(out):
                code = ci_helpers.main(
                    ["swift-version-hash"],
                    environ={"GITHUB_OUTPUT": str(gh_output)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 0)
            self.assertEqual(out.getvalue(), sample)
            self.assertEqual(gh_output.read_text(encoding="utf-8"), f"hash={expected_hash}\n")

    def test_propagates_swift_command_failure(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 127, stdout="", stderr="swift: not found\n")

        err = io.StringIO()
        with redirect_stderr(err):
            code = ci_helpers.main(["swift-version-hash"], environ={}, runner=fake_runner)
        self.assertEqual(code, 127)
        self.assertIn("swift: not found", err.getvalue())


class PrepareMiseUpdatePRTests(unittest.TestCase):
    def test_writes_diff_when_mise_toml_changed(self) -> None:
        diff_text = '-shellcheck = "0.10.0"\n+shellcheck = "0.11.0"\n'

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            self.assertEqual(cmd[-3:], ["diff", "--", "mise.toml"])
            return subprocess.CompletedProcess(cmd, 0, stdout=diff_text, stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            runner_temp = Path(tmp)
            code = ci_helpers.main(
                ["prepare-mise-update-pr"],
                root_dir=Path(tmp),
                environ={"RUNNER_TEMP": str(runner_temp)},
                runner=fake_runner,
            )
            self.assertEqual(code, 0)
            body = (runner_temp / "pr-body.md").read_text(encoding="utf-8")
            self.assertIn('```diff\n-shellcheck = "0.10.0"\n+shellcheck = "0.11.0"\n```', body)
            self.assertIn("Approve and run", body)

    def test_writes_fallback_message_when_only_lockfile_changed(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "custom" / "body.md"
            code = ci_helpers.main(
                ["prepare-mise-update-pr", "--output", str(out_file)],
                root_dir=Path(tmp),
                environ={},
                runner=fake_runner,
            )
            self.assertEqual(code, 0)
            body = out_file.read_text(encoding="utf-8")
            self.assertIn("(mise.toml に差分はありません。mise.lock のみ更新されました)", body)

    def test_errors_without_runner_temp_or_output(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            code = ci_helpers.main(["prepare-mise-update-pr"], environ={})
        self.assertEqual(code, 1)
        self.assertIn("RUNNER_TEMP", err.getvalue())


class PrepareDprintUpdatePRTests(unittest.TestCase):
    def test_writes_diff_when_dprint_json_changed(self) -> None:
        diff_text = '-    "npm:@dprint/json@0.28.2@old",\n+    "npm:@dprint/json@0.28.3@new",\n'

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            self.assertEqual(cmd[-3:], ["diff", "--", "dprint.json"])
            return subprocess.CompletedProcess(cmd, 0, stdout=diff_text, stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            runner_temp = Path(tmp)
            code = ci_helpers.main(
                ["prepare-dprint-update-pr"],
                root_dir=Path(tmp),
                environ={"RUNNER_TEMP": str(runner_temp)},
                runner=fake_runner,
            )
            self.assertEqual(code, 0)
            body = (runner_temp / "pr-body.md").read_text(encoding="utf-8")
            self.assertIn("dprint config update --yes --minimum-dependency-age P3D", body)
            self.assertIn(f"```diff\n{diff_text.rstrip()}\n```", body)
            self.assertIn("Approve and run", body)

    def test_writes_fallback_message_when_diff_is_empty(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "custom" / "body.md"
            code = ci_helpers.main(
                ["prepare-dprint-update-pr", "--output", str(out_file)],
                root_dir=Path(tmp),
                environ={},
                runner=fake_runner,
            )
            self.assertEqual(code, 0)
            body = out_file.read_text(encoding="utf-8")
            self.assertIn("(dprint.json に差分はありません)", body)

    def test_errors_without_runner_temp_or_output(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            code = ci_helpers.main(["prepare-dprint-update-pr"], environ={})
        self.assertEqual(code, 1)
        self.assertIn("RUNNER_TEMP", err.getvalue())

    def test_propagates_git_diff_failure(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 128, stdout="", stderr="fatal: not a git repo\n")

        err = io.StringIO()
        with redirect_stderr(err):
            code = ci_helpers.main(
                ["prepare-dprint-update-pr", "--output", "/work/unused.md"],
                environ={},
                runner=fake_runner,
            )
        self.assertEqual(code, 128)
        self.assertIn("not a git repo", err.getvalue())


if __name__ == "__main__":
    unittest.main()
