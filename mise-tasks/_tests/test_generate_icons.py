from __future__ import annotations

import io
import stat
import struct
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

icons = load_task_module("generate_icons", "generate/icons.py")


def _make_executable(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class OptionsFromEnvTests(unittest.TestCase):
    def test_defaults(self) -> None:
        root = Path("/repo")
        opts = icons.options_from_env(root, {})
        self.assertEqual(opts.icon_bundle, root / "Resources" / "AppIcon.icon")
        self.assertEqual(opts.readme_dir, root / "docs" / "images")
        self.assertEqual(opts.icns_output, root / "Resources" / "AppIcon.icns")
        self.assertIsNone(opts.ictool_override)
        self.assertTrue(opts.generate_readme)
        self.assertTrue(opts.generate_icns)

    def test_custom_paths_and_modes(self) -> None:
        root = Path("/repo")
        opts = icons.options_from_env(
            root,
            {
                "usage_icon": "/work/Custom.icon",
                "usage_readme_dir": "/work/readme",
                "usage_icns_output": "/work/out.icns",
                "usage_ictool": "/work/ictool",
                "usage_readme_only": "true",
            },
        )
        self.assertEqual(opts.icon_bundle, Path("/work/Custom.icon"))
        self.assertEqual(opts.readme_dir, Path("/work/readme"))
        self.assertEqual(opts.icns_output, Path("/work/out.icns"))
        self.assertEqual(opts.ictool_override, Path("/work/ictool"))
        self.assertTrue(opts.generate_readme)
        self.assertFalse(opts.generate_icns)

        icns_only = icons.options_from_env(root, {"usage_icns_only": "true"})
        self.assertFalse(icns_only.generate_readme)
        self.assertTrue(icns_only.generate_icns)

    def test_conflicting_only_flags_exit_two(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
            icons.options_from_env(Path("/repo"), {"usage_readme_only": "true", "usage_icns_only": "true"})
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("cannot be used together", err.getvalue())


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
            ictool_exe = _make_executable(xcode_contents / icons.ICON_COMPOSER_RELATIVE_ICTOOL)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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

            def raising_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                raise OSError("xcode-select missing")

            found = icons.find_ictool(
                environ={},
                runner=raising_runner,
                fallback_paths=(fallback_exe,),
            )
            self.assertEqual(found, fallback_exe)

            def failing_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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

            def ok_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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

            def fail_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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
            def fail_ictool(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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
            def silent_ictool(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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
            def fail_swift(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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
            def fail_iconutil(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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

    def test_render_readme_icon_png_success_and_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src_png = root / "master.png"
            src_png.write_bytes(icons.PNG_SIGNATURE + b"MASTER")
            out_png = root / "docs" / "images" / "icon.png"
            captured: dict[str, list[str]] = {}

            def ok_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                captured["cmd"] = cmd
                out_png.write_bytes(icons.PNG_SIGNATURE + b"RESIZED")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            code = icons.render_readme_icon_png(src_png, out_png, runner=ok_runner)
            self.assertEqual(code, 0)
            self.assertEqual(captured["cmd"][0], "swift")
            self.assertEqual(captured["cmd"][2:], [str(src_png), str(out_png), str(icons.README_ICON_PIXEL_SIZE)])

            def fail_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 7, stdout="", stderr="swift err\n")

            self.assertEqual(icons.render_readme_icon_png(src_png, out_png, runner=fail_runner), 7)

    def test_build_compatibility_icns_reuses_provided_master_png(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            master_png = root / "Default-1024.png"
            master_png.write_bytes(icons.PNG_SIGNATURE + b"MASTER")
            icns_out = root / "Resources" / "AppIcon.icns"
            calls: list[list[str]] = []

            def ok_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                calls.append(cmd)
                if cmd[0] == "iconutil":
                    Path(cmd[cmd.index("-o") + 1]).write_bytes(icons.ICNS_SIGNATURE + b"ICNS")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            code = icons.build_compatibility_icns(
                Path("/ictool"),
                root / "AppIcon.icon",
                icns_out,
                master_png=master_png,
                runner=ok_runner,
            )
            self.assertEqual(code, 0)
            self.assertEqual([cmd[0] for cmd in calls], ["swift", "iconutil"])
            self.assertEqual(calls[0][2], str(master_png))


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

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                calls.append(cmd)
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"MASTER")
                elif cmd[0] == "swift" and len(cmd) == 5:
                    out_path = Path(cmd[3])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"PNGDATA")
                elif cmd[0] == "iconutil":
                    out_path = Path(cmd[cmd.index("-o") + 1])
                    out_path.write_bytes(icons.ICNS_SIGNATURE + b"ICNSDATA")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = icons.main(
                    root_dir=root,
                    environ={"usage_ictool": str(ictool_exe)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            # 2 master PNGs (Default reused by .icns, Dark) + 2 README downsamples + iconset swift + iconutil
            self.assertEqual(len(calls), 6)
            ictool_calls = [cmd for cmd in calls if cmd[0] == str(ictool_exe)]
            self.assertEqual(len(ictool_calls), 2)
            for ictool_cmd in ictool_calls:
                self.assertEqual(ictool_cmd[ictool_cmd.index("--width") + 1], "512")
                self.assertEqual(ictool_cmd[ictool_cmd.index("--height") + 1], "512")
                self.assertEqual(ictool_cmd[ictool_cmd.index("--scale") + 1], "2")
            readme_swift_calls = [cmd for cmd in calls if cmd[0] == "swift" and len(cmd) == 5]
            self.assertEqual(len(readme_swift_calls), 2)
            self.assertTrue(all(cmd[4] == "512" for cmd in readme_swift_calls))
            self.assertIn("phaslit-app-icon-light.png (15 bytes)", out.getvalue())
            self.assertIn("phaslit-app-icon-dark.png (15 bytes)", out.getvalue())
            self.assertIn("AppIcon.icns (12 bytes)", out.getvalue())

    def test_readme_only_and_icns_only_modes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ictool_exe = self._setup_repo(root)
            calls: list[list[str]] = []

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                calls.append(cmd)
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"M")
                elif cmd[0] == "swift" and len(cmd) == 5:
                    out_path = Path(cmd[3])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"X")
                elif cmd[0] == "iconutil":
                    out_path = Path(cmd[cmd.index("-o") + 1])
                    out_path.write_bytes(icons.ICNS_SIGNATURE + b"Y")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with redirect_stdout(io.StringIO()):
                code_readme = icons.main(
                    root_dir=root,
                    environ={"usage_ictool": str(ictool_exe), "usage_readme_only": "true"},
                    runner=fake_runner,
                )
            self.assertEqual(code_readme, 0)
            self.assertEqual(len(calls), 4)

            calls.clear()
            with redirect_stdout(io.StringIO()):
                code_icns = icons.main(
                    root_dir=root,
                    environ={"usage_ictool": str(ictool_exe), "usage_icns_only": "true"},
                    runner=fake_runner,
                )
            self.assertEqual(code_icns, 0)
            self.assertEqual(len(calls), 3)

    def test_error_conditions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            # Missing icon.json
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(icons.main(root_dir=root, environ={}), 1)
            self.assertIn("Icon Composer bundle not found", err.getvalue())

            # Missing ictool
            ictool_exe = self._setup_repo(root)
            ictool_exe.unlink()
            err = io.StringIO()

            def failing_xcode_select(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            with redirect_stderr(err):
                self.assertEqual(
                    icons.main(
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

            def fail_export(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 9, stdout="", stderr="export failed\n")

            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(
                    icons.main(
                        root_dir=root,
                        environ={"usage_ictool": str(ictool_exe), "usage_readme_only": "true"},
                        runner=fail_export,
                    ),
                    9,
                )

            # Propagate README downsample failure
            def fail_readme_render(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"M")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 8, stdout="", stderr="render failed\n")

            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(
                    icons.main(
                        root_dir=root,
                        environ={"usage_ictool": str(ictool_exe), "usage_readme_only": "true"},
                        runner=fail_readme_render,
                    ),
                    8,
                )

            # Propagate icns failure
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(
                    icons.main(
                        root_dir=root,
                        environ={"usage_ictool": str(ictool_exe), "usage_icns_only": "true"},
                        runner=fail_export,
                    ),
                    9,
                )

            # Corrupt output fails verification
            def corrupt_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[0] == str(ictool_exe):
                    out_path = Path(cmd[cmd.index("--output-file") + 1])
                    out_path.write_bytes(icons.PNG_SIGNATURE + b"M")
                elif cmd[0] == "swift" and len(cmd) == 5:
                    out_path = Path(cmd[3])
                    out_path.write_bytes(b"NOT_A_PNG")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                self.assertEqual(
                    icons.main(
                        root_dir=root,
                        environ={"usage_ictool": str(ictool_exe), "usage_readme_only": "true"},
                        runner=corrupt_runner,
                    ),
                    1,
                )
            self.assertIn("Unexpected file format", err.getvalue())


class RepositoryReadmeIconsTests(unittest.TestCase):
    def test_readme_icons_match_expected_pixel_size(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        expected_size = (icons.README_ICON_PIXEL_SIZE, icons.README_ICON_PIXEL_SIZE)
        for filename, _rendition in icons.README_ICON_SPECS:
            icon_path = repo_root / "docs" / "images" / filename
            self.assertTrue(icon_path.is_file(), f"Missing README icon: {icon_path}")
            data = icon_path.read_bytes()
            self.assertTrue(data.startswith(icons.PNG_SIGNATURE), f"Invalid PNG signature: {icon_path}")
            self.assertEqual(data[12:16], b"IHDR", f"Missing IHDR chunk: {icon_path}")
            self.assertEqual(struct.unpack(">II", data[16:24]), expected_size, f"Unexpected dimensions: {icon_path}")


if __name__ == "__main__":
    unittest.main()
