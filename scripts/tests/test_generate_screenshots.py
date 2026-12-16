from __future__ import annotations

import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_script_module

screenshots = load_script_module("generate_screenshots", "generate-screenshots.py")


class ParseArgsTests(unittest.TestCase):
    def test_defaults_to_docs_images(self) -> None:
        default = Path("/repo/docs/images")
        self.assertEqual(screenshots.parse_args([], default), default)

    def test_custom_output_dir(self) -> None:
        self.assertEqual(
            screenshots.parse_args(["--output-dir", "/tmp/out"], Path("/repo/docs/images")),
            Path("/tmp/out"),
        )

    def test_missing_output_dir_value_exits_two(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            with self.assertRaises(SystemExit) as ctx:
                screenshots.parse_args(["--output-dir"], Path("/repo/docs/images"))
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("requires a directory path", err.getvalue())

    def test_unknown_arg_exits_two(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            with self.assertRaises(SystemExit) as ctx:
                screenshots.parse_args(["--bogus"], Path("/repo/docs/images"))
        self.assertEqual(ctx.exception.code, 2)


class MainTests(unittest.TestCase):
    def test_runs_screenshot_test_and_verifies_all_expected_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "custom-out"
            captured: dict[str, object] = {}

            def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
                captured["cmd"] = cmd
                captured["env"] = kwargs.get("env")
                for filename in screenshots.EXPECTED_FILES:
                    (out_dir / filename).write_bytes(b"PNGDATA")
                return subprocess.CompletedProcess(cmd, 0)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = screenshots.main(
                    ["--output-dir", str(out_dir)],
                    root_dir=root,
                    environ={"EXISTING": "1"},
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(
                captured["cmd"],
                [
                    sys.executable,
                    str(root / "scripts" / "run-tests.py"),
                    "--filter",
                    "ReadmeScreenshotGeneratorTests",
                ],
            )
            env = captured["env"]
            self.assertIsInstance(env, dict)
            assert isinstance(env, dict)
            self.assertEqual(env["PHASLIT_SCREENSHOT_OUTPUT_DIR"], str(out_dir))
            self.assertEqual(env["EXISTING"], "1")
            for filename in screenshots.EXPECTED_FILES:
                self.assertIn(f"{filename} (7 bytes)", out.getvalue())

    def test_fails_when_expected_screenshot_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                (out_dir / screenshots.EXPECTED_FILES[0]).write_bytes(b"PNG")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = screenshots.main(
                    ["--output-dir", str(out_dir)],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Expected screenshot was not created", err.getvalue())

    def test_propagates_test_runner_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 3)

            with redirect_stdout(io.StringIO()):
                code = screenshots.main(
                    ["--output-dir", str(root / "out")],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )
            self.assertEqual(code, 3)


if __name__ == "__main__":
    unittest.main()
