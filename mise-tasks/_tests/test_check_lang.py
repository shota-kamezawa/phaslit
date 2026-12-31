from __future__ import annotations

import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

lang = load_task_module("check_language_policy", "check/lang.py")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


class BacktickAndDetectorTests(unittest.TestCase):
    def test_ignores_arrows_and_symbols_while_detecting_japanese_chars(self) -> None:
        self.assertIsNone(lang.JAPANESE_CHAR_PATTERN.search("A -> B, L → R, x ↔ y, wait — done… 2×3 ±1"))
        for sample in ("あ", "ア", "漢字", "、", "（"):
            with self.subTest(sample=sample):
                self.assertIsNotNone(lang.JAPANESE_CHAR_PATTERN.search(sample))

    def test_strip_backtick_spans_exempts_quoted_ui_labels_only(self) -> None:
        # Given
        strip_cases = (
            ("single backtick span", "Uses `システムデフォルト` mode", "Uses  mode"),
            ("double backtick span", "Uses ``a `日本語` b`` label", "Uses  label"),
            ("unclosed backtick preserved", "Unclosed `日本語 text", "Unclosed `日本語 text"),
        )
        excerpt_cases = (
            ("japanese outside backticks detected", "Uses `システムデフォルト` と説明", True, True),
            ("japanese inside backticks exempted when allowed", "Uses `システムデフォルト` label", True, False),
            ("japanese inside backticks detected when disallowed", "Uses `システムデフォルト` label", False, True),
        )

        for label, sample, expected in strip_cases:
            with self.subTest(kind="strip", case=label):
                # When
                actual = lang.strip_backtick_spans(sample)

                # Then
                self.assertEqual(actual, expected)

        for label, sample, allow_backtick_quotes, expect_match in excerpt_cases:
            with self.subTest(kind="excerpt", case=label):
                # When
                actual = lang._find_japanese_excerpt(sample, allow_backtick_quotes=allow_backtick_quotes) is not None

                # Then
                self.assertEqual(actual, expect_match)

    def test_long_excerpt_is_truncated(self) -> None:
        text = "あ" * 100
        excerpt = lang._find_japanese_excerpt(text, allow_backtick_quotes=False)
        self.assertIsNotNone(excerpt)
        assert excerpt is not None
        self.assertEqual(len(excerpt), 80)
        self.assertTrue(excerpt.endswith("..."))


class SwiftLanguagePolicyTests(unittest.TestCase):
    def test_detects_japanese_in_swift_comments_and_nested_blocks(self) -> None:
        source = "\n".join(
            [
                "// English comment",
                "// 日本語コメント",
                "/// Doc with `Ch 1 (Mono → 両耳)` quoted UI label",
                "/* outer /* nested 日本語 */ tail */",
                'let ui = "システム設定を開けませんでした // 日本語 in string"',
                'let interp = "prefix \\(/* 補間内コメント */ 1) suffix"',
                'let raw = #"raw // not a comment 日本語"#',
                'let escaped = "line \\" 日本語"',
                'let multi = """',
                "日本語 UI label",
                '"""',
                "#if os(macOS)",
                "#endif",
            ]
        )
        test_violations = lang.check_swift_source("Tests/PhaslitAppTests/SampleViewTests.swift", source)
        self.assertEqual(
            [(v.rule, v.line) for v in test_violations],
            [("swift-comment", 2), ("swift-comment", 4), ("swift-comment", 6)],
        )

        source_violations = lang.check_swift_source("Sources/Presentation/PhaslitApp/SampleView.swift", source)
        self.assertEqual(
            [(v.rule, v.line) for v in source_violations],
            [
                ("swift-comment", 2),
                ("swift-comment", 4),
                ("swift-comment", 6),
                ("swift-string", 5),
                ("swift-string", 7),
                ("swift-string", 8),
                ("swift-string", 10),
            ],
        )

    def test_checks_test_and_suite_display_names_only_for_positional_string(self) -> None:
        source = """\
import PhaslitDSP
import Testing

@Suite("日本語スイート名")
struct SampleTests {
    // @Test("commented out")
    @Test("English name with `システムデフォルト` quote")
    func quotedUI() {
        let ignored = "@Test(\"日本語\")"
        #expect(!ignored.isEmpty)
    }

    @Test(/* comment */ "日本語テスト名")
    func badName() {
        #expect(1 == 1)
    }

    @Test(arguments: ["日本語入力値"])
    func parameterized(value: String) {
        #expect(!value.isEmpty)
    }

    @Test(
        "nested \\(1 + 2)"
    )
    func nestedParens() {
        #expect(1 == 1)
    }
}
"""
        violations = lang.check_swift_source("Tests/PhaslitDSPTests/SampleTests.swift", source)
        self.assertEqual([(v.rule, v.line) for v in violations], [("swift-test-name", 4), ("swift-test-name", 13)])

    def test_checks_sources_strings_strictly_without_backtick_exemption(self) -> None:
        source = "\n".join(
            [
                'let a = "English message"',
                'let b = "エラーが発生しました"',
                'let c = "`システムデフォルト`"',
                'let d = #"raw 日本語"#',
                'let e = """',
                "multiline 日本語",
                '"""',
                'let f = "prefix \\(1) 日本語"',
            ]
        )
        for rel_path in (
            "Sources/Presentation/PhaslitBenchmark/Sample.swift",
            "Sources/Presentation/PhaslitApp/Sample.swift",
            "Sources/Application/PhaslitApplication/Sample.swift",
        ):
            with self.subTest(rel_path=rel_path):
                violations = lang.check_swift_source(rel_path, source)
                self.assertEqual(
                    [(v.rule, v.line) for v in violations],
                    [
                        ("swift-string", 2),
                        ("swift-string", 3),
                        ("swift-string", 4),
                        ("swift-string", 6),
                        ("swift-string", 8),
                    ],
                )

    def test_handles_unclosed_swift_string_and_comment_gracefully(self) -> None:
        self.assertEqual(
            [
                v.rule
                for v in lang.check_swift_source(
                    "Sources/Presentation/PhaslitBenchmark/Unclosed.swift", 'let x = "日本語'
                )
            ],
            ["swift-string"],
        )
        self.assertEqual(
            [v.rule for v in lang.check_swift_source("Sources/Core/PhaslitDSP/Unclosed.swift", "/* 日本語")],
            ["swift-comment"],
        )


class CLanguagePolicyTests(unittest.TestCase):
    def test_detects_japanese_in_c_comments_and_ignores_strings(self) -> None:
        source = "\n".join(
            [
                "// English comment",
                "// 日本語コメント",
                "/* line 3",
                "   ブロック内日本語 */",
                'const char *s = "// 日本語 in string \\"still\\"";',
                "const char q = '/';",
                "/* allowed `システムデフォルト` quote */",
            ]
        )
        violations = lang.check_c_source("Sources/Core/CPhaslitAtomics/sample.c", source)
        self.assertEqual([(v.rule, v.line) for v in violations], [("c-comment", 2), ("c-comment", 4)])

    def test_handles_multiline_string_escape_and_unclosed_block_comment(self) -> None:
        source = 'const char *s = "a\\\nb";\n/* 日本語'
        violations = lang.check_c_source("Sources/Core/CPhaslitAtomics/unclosed.c", source)
        self.assertEqual([(v.rule, v.line) for v in violations], [("c-comment", 3)])


class PythonLanguagePolicyTests(unittest.TestCase):
    def test_checks_comments_docstrings_and_production_strings(self) -> None:
        source = '''\
"""モジュール docstring 日本語"""
# English comment
# noqa: S603  # 日本語の理由
def helper() -> str:
    """Docstring quoting `システムデフォルト` is fine."""
    return "診断エラー"
'''
        violations = lang.check_python_source("mise-tasks/sample.py", source)
        self.assertEqual(
            [(v.rule, v.line) for v in violations],
            [
                ("python-comment", 3),
                ("python-docstring", 1),
                ("python-string", 6),
            ],
        )

    def test_allowlisted_renderer_allows_strings_but_checks_comments_and_docstrings(self) -> None:
        source = '''\
def render_release_notes() -> str:
    """レンダラー docstring 日本語"""
    # レンダラー内コメント
    return "ビルド番号: `12`"

def other() -> str:
    return "禁止された文字列"
'''
        violations = lang.check_python_source("mise-tasks/_lib/release_ops.py", source)
        self.assertEqual(
            [(v.rule, v.line) for v in violations],
            [
                ("python-comment", 3),
                ("python-docstring", 2),
                ("python-string", 7),
            ],
        )

    def test_test_scripts_allow_japanese_strings_but_check_comments_and_docstrings(self) -> None:
        source = '''\
def test_renderer() -> None:
    """テスト docstring 日本語"""
    # テストコメント
    assert "ビルド番号" in "ビルド番号: `12`"
'''
        violations = lang.check_python_source("mise-tasks/_tests/test_sample.py", source)
        self.assertEqual(
            [(v.rule, v.line) for v in violations],
            [
                ("python-comment", 3),
                ("python-docstring", 2),
            ],
        )

    def test_reports_tokenize_and_syntax_errors(self) -> None:
        tok_violations = lang.check_python_source("mise-tasks/broken.py", 'x = "unclosed\n')
        self.assertEqual([v.rule for v in tok_violations], ["python-parse-error"])

        syn_violations = lang.check_python_source("mise-tasks/bad_syntax.py", "def f(\n")
        self.assertEqual([v.rule for v in syn_violations], ["python-parse-error"])


class ShellLanguagePolicyTests(unittest.TestCase):
    def test_detects_japanese_in_shell_comments_including_mise_and_usage_directives(self) -> None:
        source = "\n".join(
            [
                "#!/usr/bin/env bash",
                '# MISE description="日本語の説明"',
                '# USAGE flag "--foo" help="日本語ヘルプ"',
                'echo "not a # 日本語 comment" # インラインコメント',
                "echo 'single # 日本語' \\# escaped",
                "# English comment with `システムデフォルト` UI quote",
            ]
        )
        violations = lang.check_file("mise-tasks/check/sample.sh", source)
        self.assertEqual(
            [(v.rule, v.line) for v in violations],
            [("shell-comment", 2), ("shell-comment", 3), ("shell-comment", 4)],
        )


class MainAndFileCollectionTests(unittest.TestCase):
    def test_missing_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = lang.main(environ={"usage_paths": "mise-tasks/missing.py"}, root_dir=Path(tmp))
        self.assertEqual(code, 2)
        self.assertIn("Path not found", err.getvalue())

    def test_filters_supported_files_and_skips_unrelated_and_pycache(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sources/Core/CPhaslitAtomics").mkdir(parents=True)
            (root / "mise-tasks/__pycache__").mkdir(parents=True)
            (root / "docs").mkdir(parents=True)
            good_c = root / "Sources/Core/CPhaslitAtomics/a.c"
            good_c.write_text("// ok\n", encoding="utf-8")
            bad_py = root / "mise-tasks/bad.py"
            bad_py.write_text("# 日本語\n", encoding="utf-8")
            cache_py = root / "mise-tasks/__pycache__/cached.py"
            cache_py.write_text("# 日本語\n", encoding="utf-8")
            doc_md = root / "docs/note.md"
            doc_md.write_text("日本語ドキュメント\n", encoding="utf-8")

            err = io.StringIO()
            with redirect_stderr(err):
                code = lang.main(environ={"usage_paths": "Sources mise-tasks docs/note.md"}, root_dir=root)
            self.assertEqual(code, 1)
            self.assertIn("mise-tasks/bad.py:1: [python-comment]", err.getvalue())
            self.assertNotIn("cached.py", err.getvalue())
            self.assertNotIn("note.md", err.getvalue())

            out = io.StringIO()
            with redirect_stdout(out):
                code_ok = lang.main(
                    environ={"usage_paths": "Sources/Core/CPhaslitAtomics/a.c docs/note.md"},
                    root_dir=root,
                )
            self.assertEqual(code_ok, 0)
            self.assertIn("(1 files)", out.getvalue())

    def test_self_and_real_repository_pass(self) -> None:
        out = io.StringIO()
        err = io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = lang.main(environ={}, root_dir=REPO_ROOT)
        self.assertEqual(code, 0, msg=err.getvalue())
        self.assertIn("OK: language policy checks passed", out.getvalue())
        self.assertIn("README pair verified", out.getvalue())
        self.assertIn("2 .strings bundle(s) verified", out.getvalue())


class ReadmeParityPolicyTests(unittest.TestCase):
    def test_matching_pair_passes(self) -> None:
        ja = "\n".join(
            [
                '<p align="center">',
                "  <picture>",
                '    <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon-dark.png">',
                '    <img alt="アプリアイコン" src="docs/images/icon-light.png" width="128" height="128">',
                "  </picture>",
                "</p>",
                "",
                '<p align="center">',
                '  日本語 | <a href="README.en.md">English</a>',
                "</p>",
                "",
                "# タイトル",
                "",
                "- 項目 1",
                "1. 手順 1",
                "",
                "---",
                "",
                "> [!NOTE]",
                "> 補足文",
                "",
                "| 列A | 列B |",
                "| - | - |",
                "| 値1 | 値2 |",
                "",
                "```bash",
                "echo hello",
                "",
                "echo world",
                "```",
                "",
                "[A](docs/a.md) と [B](docs/b.md)",
            ]
        )
        en = "\n".join(
            [
                '<p align="center">',
                "  <picture>",
                '    <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon-dark.png">',
                '    <img alt="App icon" src="docs/images/icon-light.png" width="128" height="128">',
                "  </picture>",
                "</p>",
                "",
                '<p align="center">',
                '  <a href="README.md">日本語</a> | English',
                "</p>",
                "",
                "# Title",
                "",
                "- Item 1",
                "1. Step 1",
                "",
                "---",
                "",
                "> [!NOTE]",
                "> Note text",
                "",
                "| Col A | Col B |",
                "| - | - |",
                "| Val 1 | Val 2 |",
                "",
                "```bash",
                "echo hello",
                "",
                "echo world",
                "```",
                "",
                "[B](docs/b.md) and [A](docs/a.md)",
            ]
        )
        self.assertEqual(lang.check_readme_pair(ja, en), [])

    def test_missing_readme_files_report_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            violations = lang.check_readme_pair_in_repo(root)
            self.assertEqual(
                [(v.rule, v.path) for v in violations],
                [
                    ("readme-missing", "README.md"),
                    ("readme-missing", "README.en.md"),
                ],
            )

            (root / "README.md").write_text("# Title\n", encoding="utf-8")
            violations = lang.check_readme_pair_in_repo(root)
            self.assertEqual([(v.rule, v.path) for v in violations], [("readme-missing", "README.en.md")])

    def test_line_count_mismatch_stops_after_first_diverging_line(self) -> None:
        ja = "\n".join(["# A", "", "Line 1", "Line 2", "Line 3"])
        en = "\n".join(["# A", "Line 1", "Line 2", "Line 3"])
        violations = lang.check_readme_pair(ja, en)
        self.assertEqual([(v.rule, v.line) for v in violations], [("readme-line-count", 5), ("readme-structure", 2)])

    def test_structural_mismatches_are_detected(self) -> None:
        cases = [
            ("heading_level", "# Title", "## Title"),
            ("list_marker", "- Item", "* Item"),
            ("ordered_number", "1. Item", "2. Item"),
            ("blank_line", "\n", "text\n"),
            ("alert_type", "> [!NOTE]", "> [!WARNING]"),
            ("blockquote_depth", "> quote", ">> quote"),
            ("code_fence_info", "```bash\nx\n```", "```sh\nx\n```"),
            ("html_attr", '<img alt="図" src="a.png" width="860">', '<img alt="Fig" src="a.png" width="800">'),
            ("html_srcset", '<source srcset="a.png">', '<source srcset="b.png">'),
            ("table_columns", "| a | b |", "| a | b | c |"),
            (
                "switcher_indent",
                '  日本語 | <a href="README.en.md">English</a>',
                '<a href="README.md">日本語</a> | English',
            ),
        ]
        for label, ja, en in cases:
            with self.subTest(case=label):
                violations = lang.check_readme_pair(ja, en)
                self.assertIn("readme-structure", [v.rule for v in violations], msg=str(violations))

    def test_link_target_mismatch_is_detected(self) -> None:
        ja = "See [doc](docs/architecture.md) and [dev](docs/development.md)"
        en = "See [doc](docs/architecture.md) and [dev](docs/design.md)"
        violations = lang.check_readme_pair(ja, en)
        self.assertEqual([(v.rule, v.line) for v in violations], [("readme-links", 1)])

    def test_localized_image_paths_require_matching_filenames_and_locale_dirs(self) -> None:
        # Matching ja/ <-> en/ screenshot pairs (HTML and Markdown) plus shared docs/images/ icons pass.
        ja_ok = "\n".join(
            [
                '<source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-app-icon-dark.png">',
                '<source media="(prefers-color-scheme: dark)" srcset="docs/images/ja/phaslit-main-dark.png">',
                '<img alt="メイン画面" src="docs/images/ja/phaslit-main-light.png" width="860">',
                "![ファイル再生](docs/images/ja/phaslit-file-playback-light.png)",
            ]
        )
        en_ok = "\n".join(
            [
                '<source media="(prefers-color-scheme: dark)" srcset="docs/images/phaslit-app-icon-dark.png">',
                '<source media="(prefers-color-scheme: dark)" srcset="docs/images/en/phaslit-main-dark.png">',
                '<img alt="Main window" src="docs/images/en/phaslit-main-light.png" width="860">',
                "![File playback](docs/images/en/phaslit-file-playback-light.png)",
            ]
        )
        self.assertEqual(lang.check_readme_pair(ja_ok, en_ok), [])

        mismatch_cases = [
            (
                "different_filename_html",
                '<img alt="画面" src="docs/images/ja/phaslit-main-light.png" width="860">',
                '<img alt="Main" src="docs/images/en/phaslit-file-playback-light.png" width="860">',
                "readme-structure",
            ),
            (
                "different_filename_md",
                "![画面](docs/images/ja/phaslit-main-light.png)",
                "![Main](docs/images/en/phaslit-file-playback-light.png)",
                "readme-links",
            ),
            (
                "swapped_locale_dirs",
                '<source srcset="docs/images/en/phaslit-main-dark.png">',
                '<source srcset="docs/images/ja/phaslit-main-dark.png">',
                "readme-structure",
            ),
            (
                "same_ja_dir_in_both",
                '<source srcset="docs/images/ja/phaslit-main-dark.png">',
                '<source srcset="docs/images/ja/phaslit-main-dark.png">',
                "readme-structure",
            ),
            (
                "same_en_dir_in_both",
                '<source srcset="docs/images/en/phaslit-main-dark.png">',
                '<source srcset="docs/images/en/phaslit-main-dark.png">',
                "readme-structure",
            ),
            (
                "missing_en_subdir",
                "![画面](docs/images/ja/phaslit-main-light.png)",
                "![Main](docs/images/phaslit-main-light.png)",
                "readme-links",
            ),
        ]
        for label, ja, en, expected_rule in mismatch_cases:
            with self.subTest(case=label):
                violations = lang.check_readme_pair(ja, en)
                self.assertIn(expected_rule, [v.rule for v in violations], msg=str(violations))

    def test_readme_pair_in_repo_verifies_localized_image_existence_and_dir_parity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ja_dir = root / "docs" / "images" / "ja"
            en_dir = root / "docs" / "images" / "en"
            ja_dir.mkdir(parents=True)
            en_dir.mkdir(parents=True)
            (ja_dir / "main.png").write_bytes(b"PNG")
            (en_dir / "main.png").write_bytes(b"PNG")
            (ja_dir / ".DS_Store").write_bytes(b"ignored")

            ja_readme = "\n".join(
                [
                    "![画面](docs/images/ja/main.png)",
                    "```md",
                    "![例](docs/images/ja/example.png)",
                    "```",
                ]
            )
            en_readme = "\n".join(
                [
                    "![Main](docs/images/en/main.png)",
                    "```md",
                    "![Example](docs/images/en/example.png)",
                    "```",
                ]
            )
            (root / "README.md").write_text(ja_readme, encoding="utf-8")
            (root / "README.en.md").write_text(en_readme, encoding="utf-8")
            self.assertEqual(lang.check_readme_pair_in_repo(root), [])

            # Missing referenced localized image in either README reports readme-missing-image.
            (ja_dir / "main.png").unlink()
            (en_dir / "main.png").unlink()
            missing_violations = lang.check_readme_pair_in_repo(root)
            self.assertEqual(
                [(v.path, v.line, v.rule) for v in missing_violations],
                [
                    ("README.md", 1, "readme-missing-image"),
                    ("README.en.md", 1, "readme-missing-image"),
                ],
            )

            # Extra unpaired files in ja/ or en/ report readme-image-pair.
            (ja_dir / "main.png").write_bytes(b"PNG")
            (en_dir / "main.png").write_bytes(b"PNG")
            (ja_dir / "only-ja.png").write_bytes(b"PNG")
            (en_dir / "only-en.png").write_bytes(b"PNG")
            pair_violations = lang.check_readme_pair_in_repo(root)
            self.assertEqual(
                [(v.path, v.rule) for v in pair_violations],
                [
                    ("docs/images/en/only-ja.png", "readme-image-pair"),
                    ("docs/images/ja/only-en.png", "readme-image-pair"),
                ],
            )

            # Missing en/ directory completely while ja/ exists reports readme-image-pair.
            for child in en_dir.iterdir():
                child.unlink()
            en_dir.rmdir()
            (ja_dir / "only-ja.png").unlink()
            missing_en_dir_violations = lang.check_readme_pair_in_repo(root)
            self.assertIn(
                ("docs/images/en/main.png", "readme-image-pair"),
                [(v.path, v.rule) for v in missing_en_dir_violations],
            )

    def test_residual_japanese_in_english_readme_is_detected(self) -> None:
        ja = "\n".join(
            [
                '日本語 | <a href="README.en.md">English</a>',
                "# 見出し",
                "説明",
            ]
        )
        en = "\n".join(
            [
                '<a href="README.md">日本語</a> | 英語',
                "# Heading",
                "Description with `日本語` in backticks",
            ]
        )
        violations = lang.check_readme_pair(ja, en)
        self.assertEqual(
            [(v.rule, v.line) for v in violations],
            [("readme-en-japanese", 1), ("readme-en-japanese", 3)],
        )

    def test_main_triggers_readme_check_for_readme_and_root_paths(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "README.md").write_text("# タイトル\n", encoding="utf-8")
            (root / "README.en.md").write_text("## Title\n", encoding="utf-8")

            for arg in ("README.md", "README.en.md", "."):
                with self.subTest(arg=arg):
                    err = io.StringIO()
                    with redirect_stderr(err):
                        code = lang.main(environ={"usage_paths": arg}, root_dir=root)
                    self.assertEqual(code, 1)
                    self.assertIn("[readme-structure]", err.getvalue())

            (root / "README.en.md").write_text("# Title\n", encoding="utf-8")
            out = io.StringIO()
            with redirect_stdout(out):
                code_ok = lang.main(environ={"usage_paths": "README.en.md"}, root_dir=root)
            self.assertEqual(code_ok, 0)
            self.assertIn("README pair verified", out.getvalue())

    def test_code_fence_line_count_mismatch_and_plain_html_fallback(self) -> None:
        ja = "```bash\necho a\n```\n"
        en = "```bash\necho a\n```\nextra\n"
        violations = lang.check_readme_pair(ja, en)
        self.assertEqual([(v.rule, v.line) for v in violations], [("readme-line-count", 4)])

        # Exercise unquoted HTML attribute parsing and non-tag angle-bracket text.
        self.assertEqual(
            lang._parse_html_attrs("width=100 title='x' src=\"a.png\""),
            [("width", "100"), ("title", "x"), ("src", "a.png")],
        )
        self.assertIsNone(lang._normalize_html_tag_line("<not closed"))
        self.assertIsNone(lang._normalize_html_tag_line("<>"))


class StringsPolicyTests(unittest.TestCase):
    @staticmethod
    def _ok_plutil(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
        return subprocess.CompletedProcess(cmd, 0, stdout="OK\n", stderr="")

    def test_parse_strings_file_handles_comments_escapes_and_unquoted_keys(self) -> None:
        source = (
            "// line comment\n"
            "/* block\n"
            "   comment */\n"
            '"quoted.key" = "Line 1\\n\\"Quoted\\" \\U0041 \\102";\n'
            'plain_key = "Value";\n'
        )
        entries = lang.parse_strings_file(source)
        self.assertEqual(
            entries,
            [
                (4, "quoted.key", 'Line 1\n"Quoted" A B'),
                (5, "plain_key", "Value"),
            ],
        )

    def test_parse_strings_file_rejects_malformed_inputs(self) -> None:
        cases = (
            ("missing equals", '"a" "b";'),
            ("missing value", '"a" ='),
            ("missing semicolon", '"a" = "b"'),
            ("unclosed string", '"a" = "unclosed'),
            ("unclosed block comment", "/* unclosed"),
            ("unterminated escape", '"a" = "\\'),
            ("unexpected char", '@ = "b";'),
        )
        for label, bad_source in cases:
            with self.subTest(case=label), self.assertRaises(ValueError):
                lang.parse_strings_file(bad_source)

    def test_extract_format_specifiers_normalizes_positional_and_escaped_percent(self) -> None:
        cases = (
            ("plain text", "No placeholders", {}),
            ("escaped percent ignored", "100%% ready", {}),
            (
                "sequential specifiers",
                "%@ (%d, %.1f, %u)",
                {1: frozenset({"@"}), 2: frozenset({"d"}), 3: frozenset({".1f"}), 4: frozenset({"u"})},
            ),
            ("reordered positional matches", "%2$d items in %1$@", {1: frozenset({"@"}), 2: frozenset({"d"})}),
            ("repeated positional", "%1$@ / %1$@", {1: frozenset({"@"})}),
        )
        for label, sample, expected in cases:
            with self.subTest(case=label):
                self.assertEqual(lang.extract_format_specifiers(sample), expected)

    def test_run_plutil_lint_handles_success_failure_and_oserror(self) -> None:
        dummy = Path("sample.strings")
        self.assertIsNone(lang.run_plutil_lint(dummy, runner=self._ok_plutil))

        def fail_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="syntax error on line 2\nmore detail")

        self.assertEqual(lang.run_plutil_lint(dummy, runner=fail_runner), "syntax error on line 2")

        def raise_not_found(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            raise FileNotFoundError("plutil")

        err_msg = lang.run_plutil_lint(dummy, runner=raise_not_found, platform="darwin")
        self.assertIsNotNone(err_msg)
        assert err_msg is not None
        self.assertIn("Failed to invoke plutil", err_msg)

        self.assertIsNone(lang.run_plutil_lint(dummy, runner=raise_not_found, platform="linux"))

        def raise_permission(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            raise PermissionError("denied")

        perm_err = lang.run_plutil_lint(dummy, runner=raise_permission, platform="linux")
        self.assertIsNotNone(perm_err)
        assert perm_err is not None
        self.assertIn("Failed to invoke plutil", perm_err)

    def test_check_strings_locale_parity_detects_mismatch_and_accepts_match(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # When base directories are absent, parity check is skipped
            self.assertEqual(lang.check_strings_locale_parity(root), [])

            for rel_dir, filename in lang.STRINGS_BUNDLE_SPECS:
                for locale in ("en", "ja"):
                    target = root / rel_dir / f"{locale}.lproj" / filename
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text('"ok" = "OK";\n', encoding="utf-8")
            self.assertEqual(lang.check_strings_locale_parity(root), [])

            # Add extra locale to InfoPlist.strings only and remove ja from InfoPlist.strings
            extra_fr = root / "Resources" / "fr.lproj" / "InfoPlist.strings"
            extra_fr.parent.mkdir(parents=True, exist_ok=True)
            extra_fr.write_text('"ok" = "OK";\n', encoding="utf-8")
            ja_info = root / "Resources" / "ja.lproj" / "InfoPlist.strings"
            ja_info.unlink()
            ja_info.parent.rmdir()

            violations = lang.check_strings_locale_parity(root)
            self.assertEqual([v.rule for v in violations], ["strings-locale-mismatch"])
            self.assertIn("missing ['ja']", violations[0].message)
            self.assertIn("extra ['fr']", violations[0].message)

    def test_check_strings_bundle_passes_valid_pair_including_reordered_positional(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for locale, content in (
                ("en", '"fmt" = "%1$@: %2$.1f dB (100%%)";\n"ok" = "OK";\n'),
                ("ja", '"fmt" = "%2$.1f dB (%1$@) 100%%";\n"ok" = "OK";\n'),
            ):
                path = root / "Res" / f"{locale}.lproj" / "Localizable.strings"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content, encoding="utf-8")
            violations = lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=self._ok_plutil)
        self.assertEqual(violations, [])

    def test_check_strings_bundle_detects_missing_base_and_missing_locale_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertEqual(
                [v.rule for v in lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=self._ok_plutil)],
                ["strings-missing-base"],
            )
            (root / "Res" / "ja.lproj").mkdir(parents=True)
            self.assertEqual(
                [v.rule for v in lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=self._ok_plutil)],
                ["strings-missing-base"],
            )
            en_file = root / "Res" / "en.lproj" / "Localizable.strings"
            en_file.parent.mkdir(parents=True)
            en_file.write_text('"ok" = "OK";\n', encoding="utf-8")
            self.assertEqual(
                [v.rule for v in lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=self._ok_plutil)],
                ["strings-missing-file"],
            )

    def test_check_strings_bundle_detects_syntax_duplicate_empty_key_and_format_violations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            en_file = root / "Res" / "en.lproj" / "Localizable.strings"
            ja_file = root / "Res" / "ja.lproj" / "Localizable.strings"
            en_file.parent.mkdir(parents=True)
            ja_file.parent.mkdir(parents=True)
            en_file.write_text(
                '"keep" = "%1$@ (%2$d)";\n"missing.in.ja" = "Missing";\n"empty.en" = "   ";\n',
                encoding="utf-8",
            )
            ja_file.write_text(
                '"keep" = "%1$@ (%2$@)";\n"keep" = "dup";\n"extra.in.ja" = "余剰";\n"empty.en" = "OK";\n',
                encoding="utf-8",
            )
            violations = lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=self._ok_plutil)
            rules = [v.rule for v in violations]
            self.assertIn("strings-empty-value", rules)
            self.assertIn("strings-duplicate-key", rules)
            self.assertIn("strings-missing-key", rules)
            self.assertIn("strings-extra-key", rules)
            self.assertIn("strings-format-specifier", rules)

            # Syntax error via plutil -lint
            def lint_fail(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if str(ja_file) in cmd:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="unexpected EOF")
                return subprocess.CompletedProcess(cmd, 0, stdout="OK", stderr="")

            lint_violations = lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=lint_fail)
            self.assertIn("strings-syntax", [v.rule for v in lint_violations])

            # Syntax error via parser fallback
            ja_file.write_text('"broken" = "no semicolon"\n', encoding="utf-8")
            parse_violations = lang.check_strings_bundle(root, "Res", "Localizable.strings", runner=self._ok_plutil)
            self.assertIn("strings-syntax", [v.rule for v in parse_violations])

    def test_main_checks_targeted_strings_file_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for locale, content in (
                ("en", '"NSAudioCaptureUsageDescription" = "Capture";\n'),
                ("ja", '"NSAudioCaptureUsageDescription" = "";\n'),
            ):
                path = root / "Resources" / f"{locale}.lproj" / "InfoPlist.strings"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content, encoding="utf-8")

            err = io.StringIO()
            with redirect_stderr(err):
                code = lang.main(
                    environ={"usage_paths": "Resources/ja.lproj/InfoPlist.strings"},
                    root_dir=root,
                    runner=self._ok_plutil,
                )
            self.assertEqual(code, 1)
            self.assertIn("[strings-empty-value]", err.getvalue())


if __name__ == "__main__":
    unittest.main()
