from __future__ import annotations

import io
import os
import stat
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_script_module

build_app = load_script_module("build_app", "build-app.py")


class ParseArgsTests(unittest.TestCase):
    def test_defaults_to_release(self) -> None:
        self.assertEqual(build_app.parse_args([]), "release")

    def test_accepts_debug_and_release(self) -> None:
        self.assertEqual(build_app.parse_args(["debug"]), "debug")
        self.assertEqual(build_app.parse_args(["release"]), "release")

    def test_help_exits_zero(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf):
            with self.assertRaises(SystemExit) as ctx:
                build_app.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("Usage:", buf.getvalue())

    def test_invalid_configuration_or_extra_args_exit_one(self) -> None:
        for argv in (["staging"], ["debug", "extra"]):
            with self.subTest(argv=argv):
                buf = io.StringIO()
                with redirect_stderr(buf):
                    with self.assertRaises(SystemExit) as ctx:
                        build_app.parse_args(argv)
                self.assertEqual(ctx.exception.code, 1)


class MainTests(unittest.TestCase):
    def test_missing_info_plist_fails_before_running_swift(self) -> None:
        called = False

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            nonlocal called
            called = True
            return subprocess.CompletedProcess(cmd, 0)

        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = build_app.main(["debug"], root_dir=Path(tmp), runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertFalse(called)
            self.assertIn("Info.plist not found", err.getvalue())

    def test_assembles_bundle_and_runs_codesign_in_order(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plist = root / "Resources" / "Info.plist"
            plist.parent.mkdir(parents=True)
            plist.write_text("<plist/>", encoding="utf-8")

            bin_dir = root / ".build" / "debug"
            bin_dir.mkdir(parents=True)
            exe = bin_dir / "PhaslitApp"
            exe.write_bytes(b"#!/bin/sh\n")
            exe.chmod(exe.stat().st_mode | stat.S_IXUSR)

            # Create stale file to confirm clean reassembly
            stale = root / "build" / "Phaslit.app" / "Contents" / "stale.txt"
            stale.parent.mkdir(parents=True)
            stale.write_text("stale", encoding="utf-8")

            commands: list[list[str]] = []

            def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = build_app.main(["debug"], root_dir=root, runner=fake_runner)

            self.assertEqual(code, 0, msg=err.getvalue())
            app_bundle = root / "build" / "Phaslit.app"
            self.assertFalse(stale.exists())
            self.assertTrue((app_bundle / "Contents" / "Resources").is_dir())
            self.assertEqual((app_bundle / "Contents" / "Info.plist").read_text(encoding="utf-8"), "<plist/>")
            self.assertEqual((app_bundle / "Contents" / "PkgInfo").read_bytes(), b"APPL????")
            bundled_exe = app_bundle / "Contents" / "MacOS" / "Phaslit"
            self.assertTrue(bundled_exe.is_file())
            self.assertTrue(os.access(bundled_exe, os.X_OK))

            self.assertEqual(
                commands,
                [
                    ["swift", "build", "--package-path", str(root), "-c", "debug", "--product", "PhaslitApp"],
                    ["swift", "build", "--package-path", str(root), "-c", "debug", "--show-bin-path"],
                    ["codesign", "--force", "--deep", "--sign", "-", str(app_bundle)],
                    ["codesign", "--verify", "--strict", "--verbose=2", str(app_bundle)],
                ],
            )

    def test_missing_built_executable_returns_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plist = root / "Resources" / "Info.plist"
            plist.parent.mkdir(parents=True)
            plist.write_text("<plist/>", encoding="utf-8")

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{root / 'missing'}\n", stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = build_app.main(["release"], root_dir=root, runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertIn("Built executable not found", err.getvalue())

    def test_propagates_swift_build_and_codesign_failures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plist = root / "Resources" / "Info.plist"
            plist.parent.mkdir(parents=True)
            plist.write_text("<plist/>", encoding="utf-8")

            def fail_build(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 7)

            with redirect_stdout(io.StringIO()):
                self.assertEqual(build_app.main(["debug"], root_dir=root, runner=fail_build), 7)


if __name__ == "__main__":
    unittest.main()
