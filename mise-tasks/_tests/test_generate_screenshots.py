from __future__ import annotations

import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

screenshots = load_task_module("generate_screenshots", "generate/screenshots.py")


class OutputDirFromEnvTests(unittest.TestCase):
    def test_defaults_to_docs_images(self) -> None:
        default = Path("/repo/docs/images")
        self.assertEqual(screenshots.output_dir_from_env(default, {}), default)

    def test_custom_output_dir(self) -> None:
        self.assertEqual(
            screenshots.output_dir_from_env(Path("/repo/docs/images"), {"usage_output_dir": "/work/out"}),
            Path("/work/out"),
        )


class MainTests(unittest.TestCase):
    def test_runs_screenshot_test_and_verifies_all_expected_localized_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "custom-out"
            captured: dict[str, object] = {}

            def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                captured["cmd"] = cmd
                captured["env"] = kwargs.get("env")
                for rel_path in screenshots.expected_relative_paths():
                    target = out_dir / rel_path
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(b"PNGDATA")
                return subprocess.CompletedProcess(cmd, 0)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = screenshots.main(
                    root_dir=root,
                    environ={"EXISTING": "1", "usage_output_dir": str(out_dir)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(screenshots.expected_relative_paths()), 8)
            cmd = captured["cmd"]
            self.assertIsInstance(cmd, list)
            assert isinstance(cmd, list)
            self.assertEqual(cmd[:4], ["swift", "test", "--package-path", str(root)])
            self.assertEqual(cmd[-2:], ["--filter", "ReadmeScreenshotGeneratorTests"])
            env = captured["env"]
            self.assertIsInstance(env, dict)
            assert isinstance(env, dict)
            self.assertEqual(env["PHASLIT_SCREENSHOT_OUTPUT_DIR"], str(out_dir))
            self.assertEqual(env["EXISTING"], "1")
            for rel_path in screenshots.expected_relative_paths():
                self.assertIn(f"{rel_path} (7 bytes)", out.getvalue())

    def test_fails_when_expected_screenshot_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                first = out_dir / screenshots.expected_relative_paths()[0]
                first.parent.mkdir(parents=True, exist_ok=True)
                first.write_bytes(b"PNG")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = screenshots.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(out_dir)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Expected screenshot was not created", err.getvalue())

    def test_fails_when_generated_screenshot_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                for rel_path in screenshots.expected_relative_paths():
                    target = out_dir / rel_path
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(b"")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = screenshots.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(out_dir)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Generated screenshot is empty", err.getvalue())

    def test_propagates_test_runner_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 3)

            with redirect_stdout(io.StringIO()):
                code = screenshots.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(root / "out")},
                    runner=fake_runner,
                )
            self.assertEqual(code, 3)


if __name__ == "__main__":
    unittest.main()
