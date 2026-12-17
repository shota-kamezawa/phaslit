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

icons = load_script_module("generate_icons", "generate-icons.py")


def _make_executable(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class ParseArgsTests(unittest.TestCase):
    def test_defaults(self) -> None:
        root = Path("/repo")
        opts = icons.parse_args([], root)
        self.assertEqual(opts.icon_bundle, root / "Resources" / "AppIcon.icon")
        self.assertEqual(opts.readme_dir, root / "docs" / "images")
        self.assertEqual(opts.icns_output, root / "Resources" / "AppIcon.icns")
        self.assertIsNone(opts.ictool_override)
        self.assertTrue(opts.generate_readme)
        self.assertTrue(opts.generate_icns)

    def test_custom_paths_and_modes(self) -> None:
        root = Path("/repo")
        opts = icons.parse_args(
            [
                "--icon",
                "/tmp/Custom.icon",
                "--readme-dir",
                "/tmp/readme",
                "--icns-output",
                "/tmp/out.icns",
                "--ictool",
                "/tmp/ictool",
                "--readme-only",
            ],
            root,
        )
        self.assertEqual(opts.icon_bundle, Path("/tmp/Custom.icon"))
        self.assertEqual(opts.readme_dir, Path("/tmp/readme"))
        self.assertEqual(opts.icns_output, Path("/tmp/out.icns"))
        self.assertEqual(opts.ictool_override, Path("/tmp/ictool"))
        self.assertTrue(opts.generate_readme)
        self.assertFalse(opts.generate_icns)

        icns_only = icons.parse_args(["--icns-only"], root)
        self.assertFalse(icns_only.generate_readme)
        self.assertTrue(icns_only.generate_icns)

    def test_conflicting_only_flags_exit_two(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            with self.assertRaises(SystemExit) as ctx:
                icons.parse_args(["--readme-only", "--icns-only"], Path("/repo"))
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("cannot be used together", err.getvalue())

    def test_missing_option_values_and_unknown_args_exit_two(self) -> None:
        for flag in ("--icon", "--readme-dir", "--icns-output", "--ictool"):
            with self.subTest(flag=flag):
                err = io.StringIO()
                with redirect_stderr(err):
                    with self.assertRaises(SystemExit) as ctx:
                        icons.parse_args([flag], Path("/repo"))
                self.assertEqual(ctx.exception.code, 2)
                self.assertIn("requires a path value", err.getvalue())

        err = io.StringIO()
        with redirect_stderr(err):
            with self.assertRaises(SystemExit) as ctx:
                icons.parse_args(["--bogus"], Path("/repo"))
        self.assertEqual(ctx.exception.code, 2)

    def test_help_exits_zero(self) -> None:
        out = io.StringIO()
        with redirect_stdout(out):
            with self.assertRaises(SystemExit) as ctx:
                icons.parse_args(["--help"], Path("/repo"))
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("Usage: python3 scripts/generate-icons.py", out.getvalue())


class FindIctoolTests(unittest.TestCase):
    def test_uses_explicit_override_and_rejects_invalid(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            exe = _make_executable(Path(tmp) / "ictool")
            self.assertEqual(icons.find_ictool(override=exe, environ={}), exe)
            with self.assertRaises(FileNotFoundError):
                icons.find_ictool(override=Path(tmp) / "missing", environ={})

    def test_uses_env_variable_and_rejects_invalid(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            exe = _make_executable(Path(tmp) / "ictool")
            self.assertEqual(
                icons.find_ictool(environ={"ICTOOL_PATH": str(exe)}),
                exe,
            )
            with self.assertRaises(FileNotFoundError):
                icons.find_ictool(environ={"ICTOOL_PATH": str(Path(tmp) / "missing")})

    def test_resolves_from_xcode_select_developer_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            xcode_contents = Path(tmp) / "Xcode.app" / "Contents"
            dev_dir = xcode_contents / "Developer"
            dev_dir.mkdir(parents=True)
            ictool_exe = _make_executable(
                xcode_contents / icons.ICON_COMPOSER_RELATIVE_ICTOOL
            )

            def fake_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                self.assertEqual(cmd, ["xcode-select", "-p"])
                return subprocess.CompletedProcess(cmd, 0, stdout=f"{dev_dir}\n", stderr="")

            found = icons.find_ictool(
                environ={},
                runner=fake_runner,
                fallback_paths=(),
            )
            self.assertEqual(found, ictool_exe)

    def test_falls_back_when_xcode_select_fails_or_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fallback_exe = _make_executable(Path(tmp) / "fallback-ictool")

            def raising_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                raise OSError("xcode-select missing")

            found = icons.find_ictool(
                environ={},
                runner=raising_runner,
                fallback_paths=(fallback_exe,),
            )
            self.assertEqual(found, fallback_exe)

            def failing_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="err")

            with self.assertRaises(FileNotFoundError):
                icons.find_ictool(
                    environ={},
                    runner=failing_runner,
                    fallback_paths=(Path(tmp) / "nonexistent",),
                )


class ExportAndIcnsTests(unittest.TestCase):
    def test_export_icon_png_success_and_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_png = root / "nested" / "icon.png"
            captured: dict[str, list[str]] = {}

            def ok_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                captured["cmd"] = cmd
                out_png.write_bytes(icons.PNG_SIGNATURE + b"DATA")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            code = icons.export_icon_png(
                Path("/usr/bin/ictool"),
                root / "AppIcon.icon",
                out_png,
                rendition="Dark",
                width=128,
                height=128,
                scale=2,
                runner=ok_runner,
            )
            self.assertEqual(code, 0)
            self.assertEqual(
                captured["cmd"],
                [
                    "/usr/bin/ictool",
                    str(root / "AppIcon.icon"),
                    "--export-image",
                    "--output-file",
                    str(out_png),
                    "--platform",
                    "macOS",
                    "--rendition",
                    "Dark",
                    "--width",
                    "128",
                    "--height",
                    "128",
                    "--scale",
                    "2",
                ],
            )

            def fail_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 255, stdout="", stderr="boom\n")

            err = io.StringIO()
            with redirect_stderr(err):
                fail_code = icons.export_icon_png(
                    Path("/usr/bin/ictool"),
                    root / "AppIcon.icon",
                    out_png,
                    rendition="Default",
                    width=128,
                    height=128,
                    scale=2,
                    runner=fail_runner,
                )
            self.assertEqual(fail_code, 255)
            self.assertIn("boom", err.getvalue())

    def test_build_compatibility_icns_error_paths(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            icns_out = root / "Resources" / "AppIcon.icns"

            # 1. ictool non-zero
            def fail_ictool(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 4, stdout="", stderr="ictool err\n")

            with redirect_stderr(io.StringIO()):
                self.assertEqual(
                    icons.build_compatibility_icns(
                        Path("/ictool"),
                        root / "AppIcon.icon",
                        icns_out,
                        runner=fail_ictool,
                    ),
                    4,
                )

            # 2. ictool succeeds without creating master PNG
            def silent_ictool(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(
                    icons.build_compatibility_icns(
                        Path("/ictool"),
                        root / "AppIcon.icon",
                        icns_out,
                        runner=silent_ictool,
                    ),
                    1,
                )
            self.assertIn("did not create", err.getvalue())

            # 3. swift fails
            def fail_swift(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                if cmd[0] == "/ictool":
                    out_idx = cmd.index("--output-file") + 1
                    Path(cmd[out_idx]).write_bytes(icons.PNG_SIGNATURE + b"MASTER")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 5, stdout="", stderr="")

            self.assertEqual(
                icons.build_compatibility_icns(
                    Path("/ictool"),
                    root / "AppIcon.icon",
                    icns_out,
                    runner=fail_swift,
                ),
                5,
            )

            # 4. iconutil fails
            def fail_iconutil(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                if cmd[0] == "/ictool":
                    out_idx = cmd.index("--output-file") + 1
                    Path(cmd[out_idx]).write_bytes(icons.PNG_SIGNATURE + b"MASTER")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                if cmd[0] == "swift":
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 6, stdout="", stderr="")

            self.assertEqual(
                icons.build_compatibility_icns(
                    Path("/ictool"),
                    root / "AppIcon.icon",
                    icns_out,
                    runner=fail_iconutil,
                ),
                6,
            )


class VerifyGeneratedFileTests(unittest.TestCase):
    def test_valid_missing_and_corrupt_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            png = root / "ok.png"
            png.write_bytes(icons.PNG_SIGNATURE + b"1234")
            self.assertEqual(icons.verify_generated_file(png, icons.PNG_SIGNATURE), 12)

            with self.assertRaises(FileNotFoundError):
                icons.verify_generated_file(root / "missing.png", icons.PNG_SIGNATURE)

            bad = root / "bad.icns"
            bad.write_bytes(b"NOT_ICNS")
            with self.assertRaises(ValueError):
                icons.verify_generated_file(bad, icons.ICNS_SIGNATURE)


class MainTests(unittest.TestCase):
    def _setup_repo(self, root: Path) -> Path:
        icon_bundle = root / "Resources" / "AppIcon.icon"
        icon_bundle.mkdir(parents=True)
        (icon_bundle / "icon.json").write_text("{}", encoding="utf-8")
        return _make_executable(root / "tools" / "ictool")

    def test_full_generation_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ictool_exe = self._setup_repo(root)
            calls: list[list[str]] = []

            def fake_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                calls.append(cmd)
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"PNGDATA")
                elif cmd[0] == "iconutil":
                    out_path = Path(cmd[cmd.index("-o") + 1])
                    out_path.write_bytes(icons.ICNS_SIGNATURE + b"ICNSDATA")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = icons.main(
                    ["--ictool", str(ictool_exe)],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(calls), 5)  # 2 README PNG + 1 master PNG + swift + iconutil
            self.assertIn("phaslit-app-icon-light.png (15 bytes)", out.getvalue())
            self.assertIn("phaslit-app-icon-dark.png (15 bytes)", out.getvalue())
            self.assertIn("AppIcon.icns (12 bytes)", out.getvalue())

    def test_readme_only_and_icns_only_modes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ictool_exe = self._setup_repo(root)
            calls: list[list[str]] = []

            def fake_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                calls.append(cmd)
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"X")
                elif cmd[0] == "iconutil":
                    out_path = Path(cmd[cmd.index("-o") + 1])
                    out_path.write_bytes(icons.ICNS_SIGNATURE + b"Y")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with redirect_stdout(io.StringIO()):
                code_readme = icons.main(
                    ["--ictool", str(ictool_exe), "--readme-only"],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )
            self.assertEqual(code_readme, 0)
            self.assertEqual(len(calls), 2)

            calls.clear()
            with redirect_stdout(io.StringIO()):
                code_icns = icons.main(
                    ["--ictool", str(ictool_exe), "--icns-only"],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )
            self.assertEqual(code_icns, 0)
            self.assertEqual(len(calls), 3)

    def test_error_conditions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            # Help returns 0
            with redirect_stdout(io.StringIO()):
                self.assertEqual(icons.main(["--help"], root_dir=root), 0)

            # Missing icon.json
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(icons.main([], root_dir=root), 1)
            self.assertIn("Icon Composer bundle not found", err.getvalue())

            # Missing ictool
            ictool_exe = self._setup_repo(root)
            os.unlink(ictool_exe)
            err = io.StringIO()

            def failing_xcode_select(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            with redirect_stderr(err):
                self.assertEqual(
                    icons.main(
                        [],
                        root_dir=root,
                        environ={},
                        runner=failing_xcode_select,
                        fallback_ictool_paths=(),
                    ),
                    1,
                )
            self.assertIn("ictool not found", err.getvalue())

            # Propagate README export failure
            ictool_exe = _make_executable(ictool_exe)

            def fail_export(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 9, stdout="", stderr="export failed\n")

            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(
                    icons.main(
                        ["--ictool", str(ictool_exe), "--readme-only"],
                        root_dir=root,
                        environ={},
                        runner=fail_export,
                    ),
                    9,
                )

            # Propagate icns failure
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(
                    icons.main(
                        ["--ictool", str(ictool_exe), "--icns-only"],
                        root_dir=root,
                        environ={},
                        runner=fail_export,
                    ),
                    9,
                )

            # Corrupt output fails verification
            def corrupt_runner(
                cmd: list[str], **_kwargs: object
            ) -> subprocess.CompletedProcess[str]:
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(b"NOT_A_PNG")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                self.assertEqual(
                    icons.main(
                        ["--ictool", str(ictool_exe), "--readme-only"],
                        root_dir=root,
                        environ={},
                        runner=corrupt_runner,
                    ),
                    1,
                )
            self.assertIn("Unexpected file format", err.getvalue())


if __name__ == "__main__":
    unittest.main()
