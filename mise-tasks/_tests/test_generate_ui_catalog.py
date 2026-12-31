from __future__ import annotations

import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

ui_catalog = load_task_module("generate_ui_catalog", "generate/ui-catalog.py")


class OutputDirFromEnvTests(unittest.TestCase):
    def test_defaults_to_build_ui_catalog(self) -> None:
        default = Path("/repo/build/ui-catalog")
        self.assertEqual(ui_catalog.output_dir_from_env(default, {}), default)

    def test_custom_output_dir(self) -> None:
        self.assertEqual(
            ui_catalog.output_dir_from_env(Path("/repo/build/ui-catalog"), {"usage_output_dir": "/work/catalog"}),
            Path("/work/catalog"),
        )


class LocaleFromEnvTests(unittest.TestCase):
    def test_defaults_to_en_and_normalizes_supported_locales(self) -> None:
        self.assertEqual(ui_catalog.locale_from_env({}), "en")
        self.assertEqual(ui_catalog.locale_from_env({"usage_locale": "en"}), "en")
        self.assertEqual(ui_catalog.locale_from_env({"usage_locale": " JA "}), "ja")

    def test_rejects_unsupported_locale(self) -> None:
        with self.assertRaises(ValueError):
            ui_catalog.locale_from_env({"usage_locale": "fr"})


class HtmlIndexTests(unittest.TestCase):
    def test_renders_all_15_scenes_with_light_and_dark_images(self) -> None:
        self.assertEqual(len(ui_catalog.CATALOG_SCENES), 15)
        self.assertEqual(len(ui_catalog.expected_png_filenames()), 30)

        rendered = ui_catalog.render_html_index(ui_catalog.CATALOG_SCENES, locale="ja")
        self.assertIn('<html lang="ja">', rendered)
        self.assertIn("Phaslit UI Visual Catalog (15 scenes &times; Light / Dark, locale: ja)", rendered)
        for scene in ui_catalog.CATALOG_SCENES:
            self.assertIn(f'id="{scene.scene_id}"', rendered)
            self.assertIn(f'src="{scene.scene_id}-light.png"', rendered)
            self.assertIn(f'src="{scene.scene_id}-dark.png"', rendered)

    def test_escapes_html_special_characters(self) -> None:
        custom = (
            ui_catalog.CatalogSceneSpec(
                scene_id="scene-1",
                title="A < B & C",
                description='Check "quotes"',
            ),
        )
        rendered = ui_catalog.render_html_index(custom)
        self.assertIn("A &lt; B &amp; C", rendered)
        self.assertIn("Check &quot;quotes&quot;", rendered)

    def test_applies_sticky_header_scroll_offset_for_anchor_navigation(self) -> None:
        rendered = ui_catalog.render_html_index(ui_catalog.CATALOG_SCENES)
        self.assertIn("--sticky-header-offset:", rendered)
        self.assertNotIn("scroll-padding-top:", rendered)
        self.assertIn("scroll-margin-top: var(--sticky-header-offset);", rendered)
        self.assertIn("ResizeObserver", rendered)


class MainTests(unittest.TestCase):
    def test_runs_catalog_test_verifies_pngs_and_writes_index(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "custom-catalog"
            captured: dict[str, object] = {}

            def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                captured["cmd"] = cmd
                captured["env"] = kwargs.get("env")
                for filename in ui_catalog.expected_png_filenames():
                    (out_dir / filename).write_bytes(b"PNGDATA")
                return subprocess.CompletedProcess(cmd, 0)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = ui_catalog.main(
                    root_dir=root,
                    environ={"EXISTING": "1", "usage_output_dir": str(out_dir), "usage_locale": "ja"},
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            cmd = captured["cmd"]
            self.assertIsInstance(cmd, list)
            assert isinstance(cmd, list)
            self.assertEqual(cmd[:4], ["swift", "test", "--package-path", str(root)])
            self.assertEqual(cmd[-2:], ["--filter", "UICatalogGeneratorTests"])
            env = captured["env"]
            self.assertIsInstance(env, dict)
            assert isinstance(env, dict)
            self.assertEqual(env["PHASLIT_UI_CATALOG_OUTPUT_DIR"], str(out_dir))
            self.assertEqual(env["PHASLIT_UI_CATALOG_LOCALE"], "ja")
            self.assertEqual(env["EXISTING"], "1")
            index_path = out_dir / "index.html"
            self.assertTrue(index_path.is_file())
            self.assertIn('<html lang="ja">', index_path.read_text(encoding="utf-8"))
            self.assertIn("Generated 30 PNG files (locale=ja) and HTML index:", out.getvalue())

    def test_fails_on_invalid_locale_before_running_tests(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            called = False

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                nonlocal called
                called = True
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = ui_catalog.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(root / "out"), "usage_locale": "de"},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertFalse(called)
            self.assertIn("Invalid --locale 'de'", err.getvalue())

    def test_fails_when_expected_catalog_image_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                (out_dir / ui_catalog.expected_png_filenames()[0]).write_bytes(b"PNG")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = ui_catalog.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(out_dir)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Expected UI catalog image was not created", err.getvalue())

    def test_fails_when_generated_image_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                for filename in ui_catalog.expected_png_filenames():
                    (out_dir / filename).write_bytes(b"")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = ui_catalog.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(out_dir)},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Generated UI catalog image is empty", err.getvalue())

    def test_propagates_test_runner_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                return subprocess.CompletedProcess(cmd, 4)

            with redirect_stdout(io.StringIO()):
                code = ui_catalog.main(
                    root_dir=root,
                    environ={"usage_output_dir": str(root / "out")},
                    runner=fake_runner,
                )
            self.assertEqual(code, 4)


if __name__ == "__main__":
    unittest.main()
