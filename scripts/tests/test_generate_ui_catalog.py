from __future__ import annotations

import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_script_module

ui_catalog = load_script_module("generate_ui_catalog", "generate-ui-catalog.py")


class ParseArgsTests(unittest.TestCase):
    def test_defaults_to_build_ui_catalog(self) -> None:
        default = Path("/repo/build/ui-catalog")
        self.assertEqual(ui_catalog.parse_args([], default), default)

    def test_custom_output_dir(self) -> None:
        self.assertEqual(
            ui_catalog.parse_args(["--output-dir", "/work/catalog"], Path("/repo/build/ui-catalog")),
            Path("/work/catalog"),
        )

    def test_help_flag_exits_zero(self) -> None:
        out = io.StringIO()
        with redirect_stdout(out), self.assertRaises(SystemExit) as ctx:
            ui_catalog.parse_args(["--help"], Path("/repo/build/ui-catalog"))
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("generate-ui-catalog.py", out.getvalue())

    def test_missing_output_dir_value_exits_two(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
            ui_catalog.parse_args(["--output-dir"], Path("/repo/build/ui-catalog"))
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("requires a directory path", err.getvalue())

    def test_unknown_arg_exits_two(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
            ui_catalog.parse_args(["--bogus"], Path("/repo/build/ui-catalog"))
        self.assertEqual(ctx.exception.code, 2)


class HtmlIndexTests(unittest.TestCase):
    def test_renders_all_14_scenes_with_light_and_dark_images(self) -> None:
        self.assertEqual(len(ui_catalog.CATALOG_SCENES), 14)
        self.assertEqual(len(ui_catalog.expected_png_filenames()), 28)

        rendered = ui_catalog.render_html_index(ui_catalog.CATALOG_SCENES)
        self.assertIn("Phaslit UI Visual Catalog (14 scenes", rendered)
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
                captured["cmd"] = cmd
                captured["env"] = kwargs.get("env")
                for filename in ui_catalog.expected_png_filenames():
                    (out_dir / filename).write_bytes(b"PNGDATA")
                return subprocess.CompletedProcess(cmd, 0)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = ui_catalog.main(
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
                    "UICatalogGeneratorTests",
                ],
            )
            env = captured["env"]
            self.assertIsInstance(env, dict)
            assert isinstance(env, dict)
            self.assertEqual(env["PHASLIT_UI_CATALOG_OUTPUT_DIR"], str(out_dir))
            self.assertEqual(env["EXISTING"], "1")
            index_path = out_dir / "index.html"
            self.assertTrue(index_path.is_file())
            self.assertIn("Generated 28 PNG files and HTML index:", out.getvalue())

    def test_fails_when_expected_catalog_image_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                (out_dir / ui_catalog.expected_png_filenames()[0]).write_bytes(b"PNG")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = ui_catalog.main(
                    ["--output-dir", str(out_dir)],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Expected UI catalog image was not created", err.getvalue())

    def test_fails_when_generated_image_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out_dir = root / "out"

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                for filename in ui_catalog.expected_png_filenames():
                    (out_dir / filename).write_bytes(b"")
                return subprocess.CompletedProcess(cmd, 0)

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = ui_catalog.main(
                    ["--output-dir", str(out_dir)],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )

            self.assertEqual(code, 1)
            self.assertIn("Generated UI catalog image is empty", err.getvalue())

    def test_propagates_test_runner_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 4)

            with redirect_stdout(io.StringIO()):
                code = ui_catalog.main(
                    ["--output-dir", str(root / "out")],
                    root_dir=root,
                    environ={},
                    runner=fake_runner,
                )
            self.assertEqual(code, 4)


if __name__ == "__main__":
    unittest.main()
