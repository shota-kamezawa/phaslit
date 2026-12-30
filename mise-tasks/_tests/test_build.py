from __future__ import annotations

import io
import json
import os
import plistlib
import stat
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

build_app = load_task_module("build_app", "build/_default.py")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _populate_resources(
    root: Path,
    *,
    include_plist: bool = True,
    include_license: bool = True,
    include_icon_bundle: bool = True,
    include_icns: bool = True,
    include_lproj: bool = True,
    include_info_plist_strings: bool = True,
) -> None:
    resources = root / "Resources"
    resources.mkdir(parents=True, exist_ok=True)
    if include_plist:
        (resources / "Info.plist").write_text("<plist/>", encoding="utf-8")
    if include_license:
        (root / "LICENSE").write_text("MIT License\n", encoding="utf-8")
    if include_icon_bundle:
        icon_bundle = resources / "AppIcon.icon"
        (icon_bundle / "Assets").mkdir(parents=True, exist_ok=True)
        (icon_bundle / "icon.json").write_text('{"groups":[]}', encoding="utf-8")
    if include_icns:
        (resources / "AppIcon.icns").write_bytes(b"icnsCUSTOM_FALLBACK")
    if include_lproj:
        for lang_code, desc in (
            ("en", "Capture audio."),
            ("ja", "音声をキャプチャします。"),
        ):
            lproj_dir = resources / f"{lang_code}.lproj"
            lproj_dir.mkdir(parents=True, exist_ok=True)
            if include_info_plist_strings:
                (lproj_dir / "InfoPlist.strings").write_text(
                    f'"NSAudioCaptureUsageDescription" = "{desc}";\n',
                    encoding="utf-8",
                )


def _create_fake_executable(
    root: Path,
    config: str = "debug",
    *,
    include_localization_bundle: bool = True,
) -> tuple[Path, Path]:
    bin_dir = root / ".build" / config
    bin_dir.mkdir(parents=True, exist_ok=True)
    exe = bin_dir / "PhaslitApp"
    exe.write_bytes(b"#!/bin/sh\n")
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR)
    if include_localization_bundle:
        l10n_bundle = bin_dir / build_app.LOCALIZATION_BUNDLE_NAME
        for lang_code, text in (("en", "Cancel"), ("ja", "キャンセル")):
            lproj = l10n_bundle / f"{lang_code}.lproj"
            lproj.mkdir(parents=True, exist_ok=True)
            (lproj / "Localizable.strings").write_text(
                f'"common.cancel" = "{text}";\n',
                encoding="utf-8",
            )
    return bin_dir, exe


class ConfigurationFromEnvTests(unittest.TestCase):
    def test_defaults_to_release(self) -> None:
        self.assertEqual(build_app.configuration_from_env({}), "release")

    def test_accepts_debug_and_release(self) -> None:
        self.assertEqual(build_app.configuration_from_env({"usage_configuration": "debug"}), "debug")
        self.assertEqual(build_app.configuration_from_env({"usage_configuration": "release"}), "release")

    def test_invalid_configuration_exits_one(self) -> None:
        buf = io.StringIO()
        with redirect_stderr(buf), self.assertRaises(SystemExit) as ctx:
            build_app.configuration_from_env({"usage_configuration": "staging"})
        self.assertEqual(ctx.exception.code, 1)


class IconHelpersTests(unittest.TestCase):
    def test_is_actool_available_true_when_xcrun_succeeds(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            self.assertEqual(cmd, ["xcrun", "--find", "actool"])
            return subprocess.CompletedProcess(cmd, 0, stdout="/usr/bin/actool\n", stderr="")

        self.assertTrue(build_app.is_actool_available(runner=fake_runner))

    def test_is_actool_available_false_when_missing_or_oserror(self) -> None:
        def fail_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="not found")

        def raise_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            raise FileNotFoundError("xcrun")

        self.assertFalse(build_app.is_actool_available(runner=fail_runner))
        self.assertFalse(build_app.is_actool_available(runner=raise_runner))

    def test_compile_app_icon_with_actool_errors_when_assets_car_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            icon_src = root / "AppIcon.icon"
            icon_src.mkdir()
            resources_dir = root / "Resources"
            resources_dir.mkdir()

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stderr(err):
                code = build_app.compile_app_icon_with_actool(
                    icon_src,
                    resources_dir,
                    runner=fake_runner,
                )
            self.assertEqual(code, 1)
            self.assertIn("Assets.car was not generated", err.getvalue())

    def test_compile_app_icon_with_actool_propagates_nonzero_exit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            icon_src = root / "AppIcon.icon"
            icon_src.mkdir()
            resources_dir = root / "Resources"
            resources_dir.mkdir()

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 2, stdout="", stderr="failed")

            code = build_app.compile_app_icon_with_actool(
                icon_src,
                resources_dir,
                runner=fake_runner,
            )
            self.assertEqual(code, 2)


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
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=Path(tmp), runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertFalse(called)
            self.assertIn("Info.plist not found", err.getvalue())

    def test_missing_license_fails_before_running_swift(self) -> None:
        called = False

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            nonlocal called
            called = True
            return subprocess.CompletedProcess(cmd, 0)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root, include_license=False)
            err = io.StringIO()
            with redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertFalse(called)
            self.assertIn("LICENSE not found", err.getvalue())

    def test_missing_icon_bundle_fails_before_running_swift(self) -> None:
        called = False

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            nonlocal called
            called = True
            return subprocess.CompletedProcess(cmd, 0)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root, include_icon_bundle=False)
            err = io.StringIO()
            with redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertFalse(called)
            self.assertIn("Icon Composer bundle not found", err.getvalue())

    def test_missing_icns_fails_before_running_swift(self) -> None:
        called = False

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            nonlocal called
            called = True
            return subprocess.CompletedProcess(cmd, 0)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root, include_icns=False)
            err = io.StringIO()
            with redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertFalse(called)
            self.assertIn("Compatibility icon not found", err.getvalue())

    def test_missing_lproj_or_info_plist_strings_fails_before_running_swift(self) -> None:
        cases = (
            ("missing base en.lproj", False, True, "Base localization directory (en.lproj) not found"),
            ("missing InfoPlist.strings", True, False, "InfoPlist.strings not found"),
        )
        for label, include_lproj, include_strings, expected_msg in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                called = False

                def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                    nonlocal called
                    called = True
                    return subprocess.CompletedProcess(cmd, 0)

                root = Path(tmp)
                _populate_resources(
                    root,
                    include_lproj=include_lproj,
                    include_info_plist_strings=include_strings,
                )
                err = io.StringIO()
                with redirect_stderr(err):
                    code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)
                self.assertEqual(code, 1)
                self.assertFalse(called)
                self.assertIn(expected_msg, err.getvalue())

        self.assertEqual(build_app.discover_lproj_dirs(Path("/nonexistent/resources/dir")), [])

    def test_missing_localization_bundle_returns_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)
            bin_dir, _ = _create_fake_executable(root, "debug", include_localization_bundle=False)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertIn("Localization resource bundle not found", err.getvalue())

    def test_assembles_bundle_with_actool_and_runs_codesign_after_icons(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)
            bin_dir, _ = _create_fake_executable(root, "debug")

            # Create stale file to confirm clean reassembly
            stale = root / "build" / "Phaslit.app" / "Contents" / "stale.txt"
            stale.parent.mkdir(parents=True)
            stale.write_text("stale", encoding="utf-8")

            app_bundle = root / "build" / "Phaslit.app"
            resources_dir = app_bundle / "Contents" / "Resources"
            commands: list[list[str]] = []
            icons_present_before_sign = False

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                nonlocal icons_present_before_sign
                commands.append(cmd)
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="/usr/bin/actool\n", stderr="")
                if cmd[:2] == ["xcrun", "actool"]:
                    compile_dir = Path(cmd[cmd.index("--compile") + 1])
                    (compile_dir / "Assets.car").write_bytes(b"CAR_DATA")
                    # Simulate actool emitting a generic .icns that should be overwritten by compatibility .icns
                    (compile_dir / "AppIcon.icns").write_bytes(b"icnsGENERIC")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                if cmd[0] == "codesign" and "--force" in cmd:
                    icons_present_before_sign = (
                        (resources_dir / "Assets.car").is_file()
                        and (resources_dir / "AppIcon.icns").is_file()
                        and (resources_dir / "LICENSE").is_file()
                        and (
                            resources_dir / build_app.LOCALIZATION_BUNDLE_NAME / "en.lproj" / "Localizable.strings"
                        ).is_file()
                        and (resources_dir / "en.lproj" / "InfoPlist.strings").is_file()
                        and (resources_dir / "ja.lproj" / "InfoPlist.strings").is_file()
                        and (app_bundle / "Contents" / "Info.plist").is_file()
                    )
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertFalse(stale.exists())
            self.assertTrue(icons_present_before_sign)
            self.assertEqual((app_bundle / "Contents" / "Info.plist").read_text(encoding="utf-8"), "<plist/>")
            self.assertEqual((app_bundle / "Contents" / "PkgInfo").read_bytes(), b"APPL????")
            self.assertEqual((resources_dir / "LICENSE").read_text(encoding="utf-8"), "MIT License\n")
            self.assertEqual((resources_dir / "Assets.car").read_bytes(), b"CAR_DATA")
            self.assertEqual((resources_dir / "AppIcon.icns").read_bytes(), b"icnsCUSTOM_FALLBACK")
            self.assertTrue(
                (resources_dir / build_app.LOCALIZATION_BUNDLE_NAME / "ja.lproj" / "Localizable.strings").is_file()
            )
            self.assertTrue((resources_dir / "en.lproj" / "InfoPlist.strings").is_file())
            self.assertTrue((resources_dir / "ja.lproj" / "InfoPlist.strings").is_file())
            # Partial plist must stay outside the assembled bundle
            self.assertFalse((resources_dir / "assetcatalog_generated_info.plist").exists())

            bundled_exe = app_bundle / "Contents" / "MacOS" / "Phaslit"
            self.assertTrue(bundled_exe.is_file())
            self.assertTrue(os.access(bundled_exe, os.X_OK))

            self.assertEqual(len(commands), 6)
            self.assertEqual(
                commands[0],
                ["swift", "build", "--package-path", str(root), "-c", "debug", "--product", "PhaslitApp"],
            )
            self.assertEqual(
                commands[1],
                ["swift", "build", "--package-path", str(root), "-c", "debug", "--show-bin-path"],
            )
            self.assertEqual(commands[2], ["xcrun", "--find", "actool"])
            actool_cmd = commands[3]
            self.assertEqual(actool_cmd[:3], ["xcrun", "actool", str(root / "Resources" / "AppIcon.icon")])
            self.assertIn("--platform", actool_cmd)
            self.assertEqual(actool_cmd[actool_cmd.index("--platform") + 1], "macosx")
            self.assertEqual(actool_cmd[actool_cmd.index("--target-device") + 1], "mac")
            self.assertEqual(actool_cmd[actool_cmd.index("--minimum-deployment-target") + 1], "14.2")
            self.assertEqual(actool_cmd[actool_cmd.index("--app-icon") + 1], "AppIcon")
            self.assertEqual(commands[4], ["codesign", "--force", "--deep", "--sign", "-", str(app_bundle)])
            self.assertEqual(commands[5], ["codesign", "--verify", "--strict", "--verbose=2", str(app_bundle)])

    def test_assembles_bundle_with_icns_fallback_when_actool_unavailable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)
            bin_dir, _ = _create_fake_executable(root, "release")

            commands: list[list[str]] = []

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="unable to find utility actool")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "release"}, root_dir=root, runner=fake_runner)

            self.assertEqual(code, 0, msg=err.getvalue())
            app_bundle = root / "build" / "Phaslit.app"
            resources_dir = app_bundle / "Contents" / "Resources"
            self.assertFalse((resources_dir / "Assets.car").exists())
            self.assertEqual((resources_dir / "LICENSE").read_text(encoding="utf-8"), "MIT License\n")
            self.assertEqual((resources_dir / "AppIcon.icns").read_bytes(), b"icnsCUSTOM_FALLBACK")
            self.assertIn("fallback", out.getvalue())
            self.assertEqual(
                commands,
                [
                    ["swift", "build", "--package-path", str(root), "-c", "release", "--product", "PhaslitApp"],
                    ["swift", "build", "--package-path", str(root), "-c", "release", "--show-bin-path"],
                    ["xcrun", "--find", "actool"],
                    ["codesign", "--force", "--deep", "--sign", "-", str(app_bundle)],
                    ["codesign", "--verify", "--strict", "--verbose=2", str(app_bundle)],
                ],
            )

    def test_forwards_relative_and_absolute_scratch_path_to_swift_build(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)
            bin_dir, _ = _create_fake_executable(root, "release")
            abs_scratch = root / "custom-scratch"

            for raw_scratch, expected_scratch in (
                (".build/release", str(root / ".build" / "release")),
                (str(abs_scratch), str(abs_scratch)),
            ):
                commands: list[list[str]] = []

                def fake_runner(
                    cmd: list[str],
                    *,
                    _cmds: list[list[str]] = commands,
                    _bin_dir: Path = bin_dir,
                    **_kwargs: object,
                ) -> subprocess.CompletedProcess[str]:
                    _cmds.append(cmd)
                    if "--show-bin-path" in cmd:
                        return subprocess.CompletedProcess(cmd, 0, stdout=f"{_bin_dir}\n", stderr="")
                    if cmd[:2] == ["xcrun", "--find"]:
                        return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="not found")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    code = build_app.main(
                        environ={"usage_configuration": "release", "usage_scratch_path": raw_scratch},
                        root_dir=root,
                        runner=fake_runner,
                    )

                self.assertEqual(code, 0)
                self.assertEqual(
                    commands[0],
                    [
                        "swift",
                        "build",
                        "--package-path",
                        str(root),
                        "--scratch-path",
                        expected_scratch,
                        "-c",
                        "release",
                        "--product",
                        "PhaslitApp",
                    ],
                )
                self.assertEqual(
                    commands[1],
                    [
                        "swift",
                        "build",
                        "--package-path",
                        str(root),
                        "--scratch-path",
                        expected_scratch,
                        "-c",
                        "release",
                        "--show-bin-path",
                    ],
                )

    def test_propagates_actool_failure_before_codesign(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)
            bin_dir, _ = _create_fake_executable(root, "debug")

            commands: list[list[str]] = []

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="/usr/bin/actool\n", stderr="")
                if cmd[:2] == ["xcrun", "actool"]:
                    return subprocess.CompletedProcess(cmd, 42, stdout="", stderr="actool error")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                code = build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fake_runner)

            self.assertEqual(code, 42)
            self.assertFalse(any(cmd[0] == "codesign" for cmd in commands))

    def test_missing_built_executable_returns_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{root / 'missing'}\n", stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = build_app.main(environ={"usage_configuration": "release"}, root_dir=root, runner=fake_runner)
            self.assertEqual(code, 1)
            self.assertIn("Built executable not found", err.getvalue())

    def test_propagates_swift_build_bin_path_and_codesign_failures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _populate_resources(root)
            bin_dir, _ = _create_fake_executable(root, "debug")

            # 1. swift build failure
            with redirect_stdout(io.StringIO()):
                self.assertEqual(
                    build_app.main(
                        environ={"usage_configuration": "debug"},
                        root_dir=root,
                        runner=lambda cmd, **_kw: subprocess.CompletedProcess(cmd, 7),
                    ),
                    7,
                )

            # 2. --show-bin-path failure
            def fail_bin_path(cmd: list[str], **_kw: object) -> subprocess.CompletedProcess[str]:
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 8, stdout="", stderr="bin path error\n")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                self.assertEqual(
                    build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fail_bin_path), 8
                )
            self.assertIn("bin path error", err.getvalue())

            # 3. codesign sign failure
            def fail_sign(cmd: list[str], **_kw: object) -> subprocess.CompletedProcess[str]:
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                if cmd[0] == "codesign" and "--force" in cmd:
                    return subprocess.CompletedProcess(cmd, 9, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with redirect_stdout(io.StringIO()):
                self.assertEqual(
                    build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fail_sign), 9
                )

            # 4. codesign verify failure
            def fail_verify(cmd: list[str], **_kw: object) -> subprocess.CompletedProcess[str]:
                if "--show-bin-path" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=f"{bin_dir}\n", stderr="")
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                if cmd[0] == "codesign" and "--verify" in cmd:
                    return subprocess.CompletedProcess(cmd, 10, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with redirect_stdout(io.StringIO()):
                self.assertEqual(
                    build_app.main(environ={"usage_configuration": "debug"}, root_dir=root, runner=fail_verify), 10
                )


class RepositoryIconAssetsTests(unittest.TestCase):
    def test_info_plist_defines_icon_keys(self) -> None:
        plist_path = REPO_ROOT / "Resources" / "Info.plist"
        with plist_path.open("rb") as fh:
            info = plistlib.load(fh)
        self.assertEqual(info.get("CFBundleIconName"), "AppIcon")
        self.assertEqual(info.get("CFBundleIconFile"), "AppIcon")

    def test_icon_composer_bundle_and_svgs_satisfy_constraints(self) -> None:
        icon_bundle = REPO_ROOT / "Resources" / "AppIcon.icon"
        manifest = json.loads((icon_bundle / "icon.json").read_text(encoding="utf-8"))

        # Default sRGB omits color-space-for-untagged-svg-colors;
        # actool/ictool only accepts "display-p3" when specified.
        self.assertIn(manifest.get("color-space-for-untagged-svg-colors"), (None, "display-p3"))
        # Omit Xcode 27+ feature gates (e.g. "specular-location") so Xcode 26 actool can also compile the bundle.
        self.assertNotIn("features", manifest)
        self.assertEqual(manifest.get("supported-platforms"), {"squares": ["macOS"]})

        groups = manifest.get("groups", [])
        self.assertGreaterEqual(len(groups), 1)
        self.assertLessEqual(len(groups), 4)

        seen_appearances: set[str] = set()
        referenced_assets: set[str] = set()
        for group in groups:
            if "specular" in group:
                self.assertIsInstance(group["specular"], bool)
            for spec_key in ("shadow-specializations", "translucency-specializations"):
                for entry in group.get(spec_key, []):
                    seen_appearances.add(entry.get("appearance", "default"))
            for layer in group.get("layers", []):
                image_names: list[str] = []
                if "image-name" in layer:
                    image_names.append(layer["image-name"])
                for entry in layer.get("image-name-specializations", []):
                    seen_appearances.add(entry.get("appearance", "default"))
                    image_names.append(entry["value"])
                self.assertGreaterEqual(len(image_names), 1)
                for image_name in image_names:
                    referenced_assets.add(image_name)
                    svg_path = icon_bundle / "Assets" / image_name
                    self.assertTrue(svg_path.is_file(), f"Missing asset {svg_path}")
                    root = ET.fromstring(svg_path.read_text(encoding="utf-8"))  # noqa: S314  # validates in-repo SVG assets
                    self.assertEqual(root.attrib.get("viewBox"), "0 0 1024 1024")
                    self.assertEqual(root.attrib.get("width"), "1024")
                    self.assertEqual(root.attrib.get("height"), "1024")
                    forbidden = {"filter", "text", "foreignObject", "image", "style", "script"}
                    for elem in root.iter():
                        tag = elem.tag.split("}")[-1]
                        self.assertNotIn(tag, forbidden)

        self.assertTrue({"default", "dark", "tinted"}.issubset(seen_appearances))
        actual_assets = {p.name for p in (icon_bundle / "Assets").iterdir() if not p.name.startswith(".")}
        self.assertEqual(referenced_assets, actual_assets)

    def test_compatibility_icns_exists_with_valid_header(self) -> None:
        icns_path = REPO_ROOT / "Resources" / "AppIcon.icns"
        self.assertTrue(icns_path.is_file())
        self.assertEqual(icns_path.read_bytes()[:4], b"icns")

    def test_repository_license_exists_for_bundling(self) -> None:
        license_path = REPO_ROOT / "LICENSE"
        self.assertTrue(license_path.is_file())
        self.assertIn("MIT License", license_path.read_text(encoding="utf-8"))

    def test_repository_info_plist_strings_exist_for_bundling(self) -> None:
        for lang_code in ("en", "ja"):
            with self.subTest(lang=lang_code):
                strings_path = REPO_ROOT / "Resources" / f"{lang_code}.lproj" / "InfoPlist.strings"
                self.assertTrue(strings_path.is_file())
                content = strings_path.read_text(encoding="utf-8")
                self.assertIn("NSAudioCaptureUsageDescription", content)
                self.assertIn("NSMicrophoneUsageDescription", content)


if __name__ == "__main__":
    unittest.main()
