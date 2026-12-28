from __future__ import annotations

import io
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
        self.assertEqual(lang.strip_backtick_spans("Uses `システムデフォルト` mode"), "Uses  mode")
        self.assertEqual(lang.strip_backtick_spans("Uses ``a `日本語` b`` label"), "Uses  label")
        self.assertEqual(lang.strip_backtick_spans("Unclosed `日本語 text"), "Unclosed `日本語 text")
        self.assertIsNotNone(
            lang._find_japanese_excerpt("Uses `システムデフォルト` と説明", allow_backtick_quotes=True)
        )
        self.assertIsNone(lang._find_japanese_excerpt("Uses `システムデフォルト` label", allow_backtick_quotes=True))
        self.assertIsNotNone(
            lang._find_japanese_excerpt("Uses `システムデフォルト` label", allow_backtick_quotes=False)
        )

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
        violations = lang.check_swift_source("Sources/Presentation/PhaslitApp/SampleView.swift", source)
        self.assertEqual(
            [(v.rule, v.line) for v in violations], [("swift-comment", 2), ("swift-comment", 4), ("swift-comment", 6)]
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

    def test_checks_benchmark_strings_strictly_without_backtick_exemption(self) -> None:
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
        violations = lang.check_swift_source("Sources/Presentation/PhaslitBenchmark/Sample.swift", source)
        self.assertEqual(
            [(v.rule, v.line) for v in violations],
            [
                ("benchmark-string", 2),
                ("benchmark-string", 3),
                ("benchmark-string", 4),
                ("benchmark-string", 6),
                ("benchmark-string", 8),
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
            ["benchmark-string"],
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


if __name__ == "__main__":
    unittest.main()
