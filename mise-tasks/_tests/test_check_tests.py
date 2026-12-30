from __future__ import annotations

import io
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

ctq = load_task_module("check_test_quality", "check/tests.py")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


class MaskSwiftNonCodeTests(unittest.TestCase):
    def test_masks_comments_and_strings_while_preserving_newlines(self) -> None:
        source = "\n".join(
            [
                "// #expect(true)",
                "/* outer /* nested @Test func x() { } */ still comment",
                'end */ let a = "#expect(false)"',
                'let b = "escaped \\" quote { }"',
                'let c = #"#expect(true) \\" raw"#',
                'let d = """',
                "@Test func fake() {}",
                '"""',
                "#expect(value == 1)",
            ]
        )
        masked = ctq.mask_swift_non_code(source)
        self.assertEqual(masked.count("\n"), source.count("\n"))
        self.assertNotIn("#expect(true)", masked)
        self.assertNotIn("#expect(false)", masked)
        self.assertNotIn("@Test", masked)
        self.assertNotIn("{", masked)
        self.assertNotIn("}", masked)
        self.assertIn("#expect(value == 1)", masked)

    def test_masks_string_interpolation_with_nested_quotes_and_comments(self) -> None:
        source = "\n".join(
            [
                'let msg = "prefix \\(dict["key"] ?? ")") suffix"',
                'let raw = #"raw \\#(dict["a"] ?? "") /* comment */ end"#',
                'let nested = "outer \\(fn(/* ) */ "inner \\(1 + 2)")) tail"',
                "#expect(true)",
            ]
        )
        masked = ctq.mask_swift_non_code(source)
        self.assertEqual(masked.count("\n"), source.count("\n"))
        self.assertNotIn("prefix", masked)
        self.assertNotIn("suffix", masked)
        self.assertNotIn("end", masked)
        self.assertNotIn("tail", masked)
        self.assertIn("#expect(true)", masked)

        violations, _ = ctq.check_swift_source(
            "Tests/PhaslitDSPTests/InterpTests.swift",
            f"import PhaslitDSP\nimport Testing\nstruct S {{\n@Test func f() {{\n{source}\n}}\n}}\n",
        )
        self.assertEqual([v.rule for v in violations], ["tautological-expect"])
        self.assertEqual(violations[0].line, 8)


class CheckSwiftSourceRulesTests(unittest.TestCase):
    def test_passes_valid_test_file_and_ignores_commented_patterns(self) -> None:
        source = """\
import Testing
@testable import PhaslitDSP

struct SampleTests {
    // @Test func commentedOut() {}
    // #expect(true)
    @Test("valid test")
    func validTest() {
        #expect(1 + 1 == 2)
    }
}
"""
        violations, test_count = ctq.check_swift_source("Tests/PhaslitDSPTests/SampleTests.swift", source)
        self.assertEqual(violations, [])
        self.assertEqual(test_count, 1)

    def test_detects_assertion_free_test(self) -> None:
        source = """\
import PhaslitDSP
import Testing

struct SampleTests {
    @Test("does nothing")
    func emptyCheck() {
        let value = 42
        _ = value
    }
}
"""
        violations, test_count = ctq.check_swift_source("Tests/PhaslitDSPTests/SampleTests.swift", source)
        self.assertEqual(test_count, 1)
        self.assertEqual([v.rule for v in violations], ["assertion-free-test"])
        self.assertEqual(violations[0].line, 5)

    def test_detects_tautological_expect_true_and_false(self) -> None:
        source = """\
import PhaslitDSP
import Testing

struct SampleTests {
    @Test("tautology")
    func tautology() {
        #expect(true)
        #expect(false, "use Issue.record")
    }
}
"""
        violations, _ = ctq.check_swift_source("Tests/PhaslitDSPTests/SampleTests.swift", source)
        self.assertEqual([v.rule for v in violations], ["tautological-expect", "tautological-expect"])
        self.assertEqual([v.line for v in violations], [7, 8])

    def test_detects_missing_target_import_only_when_file_has_tests(self) -> None:
        test_source = """\
import Foundation
import Testing

struct OrphanTests {
    @Test("no prod import")
    func orphan() {
        #expect(1 == 1)
    }
}
"""
        violations, _ = ctq.check_swift_source("Tests/PhaslitLiveCaptureTests/OrphanTests.swift", test_source)
        self.assertEqual([v.rule for v in violations], ["missing-target-import"])
        self.assertIn("PhaslitLiveCapture", violations[0].message)

        helper_source = """\
import Foundation

final class TestSupportHelper {
    let value = 1
}
"""
        helper_violations, helper_count = ctq.check_swift_source(
            "Tests/PhaslitApplicationTests/TestSupportHelper.swift",
            helper_source,
        )
        self.assertEqual(helper_violations, [])
        self.assertEqual(helper_count, 0)

    def test_requires_condition_trait_for_env_driven_tests(self) -> None:
        # Given
        cases = (
            (
                "unconditioned test fails",
                """\
import Foundation
import PhaslitApp
import Testing

struct EnvTests {
    @Test("reads env unconditionally")
    func unconditioned() {
        let dir = ProcessInfo.processInfo.environment["PHASLIT_SCREENSHOT_OUTPUT_DIR"]
        #expect(dir == nil)
    }
}
""",
                ["unconditioned-env-test"],
            ),
            (
                "test with .enabled trait passes",
                """\
import Foundation
import PhaslitApp
import Testing

struct EnvTests {
    @Test("reads env conditionally", .enabled(if: false))
    func conditioned() throws {
        let dir = try #require(ProcessInfo.processInfo.environment["PHASLIT_SCREENSHOT_OUTPUT_DIR"])
        #expect(!dir.isEmpty)
    }
}
""",
                [],
            ),
            (
                "suite with .enabled trait passes",
                """\
import Foundation
import PhaslitApp
import Testing

@Suite("Env Suite", .enabled(if: false))
struct EnvSuiteTests {
    @Test("inherits suite condition")
    func inherited() throws {
        let dir = try #require(ProcessInfo.processInfo.environment["PHASLIT_SCREENSHOT_OUTPUT_DIR"])
        #expect(!dir.isEmpty)
    }
}
""",
                [],
            ),
            (
                "plain suite without condition trait fails",
                """\
import Foundation
import PhaslitApp
import Testing

@Suite("Plain Suite")
struct PlainSuiteTests {
    @Test("no condition")
    func plain() {
        let dir = ProcessInfo.processInfo.environment["PHASLIT_SCREENSHOT_OUTPUT_DIR"]
        #expect(dir == nil)
    }
}
""",
                ["unconditioned-env-test"],
            ),
        )

        for label, source, expected_rules in cases:
            with self.subTest(case=label):
                # When
                violations, _ = ctq.check_swift_source("Tests/PhaslitAppTests/EnvTests.swift", source)

                # Then
                self.assertEqual([v.rule for v in violations], expected_rules)

    def test_detects_weak_error_description_only_and_allows_substantive_checks(self) -> None:
        # Given
        cases = (
            (
                "direct isEmpty == false only",
                """\
import PhaslitDSP
import Testing

struct ErrorTests {
    @Test("weak check")
    func weakCheck() {
        let error = STFTPipelineError.invalidSampleRate(0)
        #expect(error.errorDescription?.isEmpty == false)
    }
}
""",
                [("weak-error-description-only", 8)],
            ),
            (
                "direct isEmpty + contains passes",
                """\
import PhaslitDSP
import Testing

struct ErrorTests {
    @Test("strong check")
    func strongCheck() {
        let error = STFTPipelineError.invalidSampleRate(0)
        #expect(error.errorDescription?.isEmpty == false)
        #expect(error.errorDescription?.contains("0.0") == true)
    }
}
""",
                [],
            ),
            (
                "nil-coalesced isEmpty only",
                """\
import PhaslitDSP
import Testing

struct ErrorTests {
    @Test("nil coalesced weak check")
    func nilCoalesced() {
        let error = STFTPipelineError.invalidSampleRate(0)
        #expect(!(error.errorDescription ?? "").isEmpty)
    }
}
""",
                [("weak-error-description-only", 8)],
            ),
            (
                "local var isEmpty only",
                """\
import PhaslitDSP
import Testing

struct ErrorTests {
    @Test("local var weak check")
    func localWeak() throws {
        let error = STFTPipelineError.invalidSampleRate(0)
        let desc = try #require(error.errorDescription)
        #expect(!desc.isEmpty)
    }
}
""",
                [("weak-error-description-only", 9)],
            ),
            (
                "local var isEmpty + contains passes",
                """\
import PhaslitDSP
import Testing

struct ErrorTests {
    @Test("local var strong check")
    func localStrong() throws {
        let error = STFTPipelineError.invalidSampleRate(0)
        let desc = try #require(error.errorDescription)
        #expect(!desc.isEmpty)
        #expect(desc.contains("0.0"))
    }
}
""",
                [],
            ),
            (
                "local var isEmpty + equality passes",
                """\
import PhaslitDSP
import Testing

struct ErrorTests {
    @Test("local var equality check")
    func localEq() throws {
        let error = STFTPipelineError.invalidSampleRate(0)
        let desc = try #require(error.errorDescription)
        #expect(!desc.isEmpty)
        #expect(desc == "expected")
    }
}
""",
                [],
            ),
        )

        for label, source, expected in cases:
            with self.subTest(case=label):
                # When
                violations, _ = ctq.check_swift_source("Tests/PhaslitDSPTests/ErrorTests.swift", source)

                # Then
                self.assertEqual([(v.rule, v.line) for v in violations], expected)

    def test_handles_multiline_attr_and_skips_unclosed_or_non_test_declarations(self) -> None:
        source = """\
import PhaslitDSP
import Testing

struct EdgeTests {
    @Test(
        "multiline",
        .serialized
    )
    @MainActor
    func multiAttr(callback: () -> Void = {}) {
        #expect(1 == 1)
    }

    @Test("unclosed paren"
    func ignored1() {}
}
"""
        violations, test_count = ctq.check_swift_source("Tests/PhaslitDSPTests/EdgeTests.swift", source)
        self.assertEqual(violations, [])
        self.assertEqual(test_count, 1)

    def test_expected_production_module_non_test_path_returns_none(self) -> None:
        # Given
        cases = (
            ("source file -> None", "Sources/Core/PhaslitDSP/File.swift", None),
            ("non-Tests suffix -> None", "Tests/Other/File.swift", None),
            ("test target -> production module", "Tests/PhaslitAppTests/A.swift", "PhaslitApp"),
        )

        for label, path, expected in cases:
            with self.subTest(case=label):
                # When
                actual = ctq.expected_production_module(path)

                # Then
                self.assertEqual(actual, expected)

    def test_detects_raw_test_thread_and_global_async_launches(self) -> None:
        source = """\
import Foundation
import PhaslitDSP
import Testing

struct ThreadTests {
    @Test("raw launches")
    func rawLaunches() {
        Thread.detachNewThread { }
        Thread { }.start()
        let t = Thread(block: {})
        t.start()
        DispatchQueue.global().async { }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now()) { }
        #expect(true == true)
    }
}
"""
        violations, _ = ctq.check_swift_source("Tests/PhaslitDSPTests/ThreadTests.swift", source)
        self.assertEqual(
            [v.rule for v in violations],
            [
                "raw-test-thread",
                "raw-test-thread",
                "raw-test-thread",
                "raw-test-thread",
                "raw-test-thread",
            ],
        )
        self.assertEqual([v.line for v in violations], [8, 9, 10, 12, 13])

    def test_ignores_safe_thread_references_comments_strings_and_support_target(self) -> None:
        source = """\
import Foundation
import PhaslitDSP
import Testing

struct SafeThreadTests {
    @Test("safe usages")
    func safeUsages() {
        // Thread.detachNewThread { }
        let msg = "DispatchQueue.global().async { }"
        _ = msg
        _ = Thread.current
        Thread.sleep(forTimeInterval: 0.001)
        let queue = DispatchQueue(label: "test.serial")
        queue.sync {}
        #expect(Thread.isMainThread == Thread.isMainThread)
    }
}
"""
        violations, _ = ctq.check_swift_source("Tests/PhaslitDSPTests/SafeThreadTests.swift", source)
        self.assertEqual(violations, [])

        support_source = """\
import Foundation
func spawn() {
    let t = Thread { }
    t.start()
}
"""
        support_violations, _ = ctq.check_swift_source(
            "Tests/PhaslitConcurrencyTestSupport/ManagedTestThreadGroup.swift",
            support_source,
        )
        self.assertEqual(support_violations, [])


class MainAndArgsTests(unittest.TestCase):
    def test_missing_path_returns_two(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = ctq.main(environ={"usage_paths": "Tests/DoesNotExist.swift"}, root_dir=Path(tmp))
        self.assertEqual(code, 2)
        self.assertIn("Path not found", err.getvalue())

    def test_missing_tests_dir_passes_with_zero_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = io.StringIO()
            with redirect_stdout(out):
                code = ctq.main(environ={}, root_dir=Path(tmp))
        self.assertEqual(code, 0)
        self.assertIn("(0 files, 0 tests)", out.getvalue())

    def test_explicit_file_and_dir_filtering_and_violation_exit_one(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            test_file = root / "Tests/PhaslitDSPTests/BadTests.swift"
            src_file = root / "Sources/Core/PhaslitDSP/Prod.swift"
            test_file.parent.mkdir(parents=True)
            src_file.parent.mkdir(parents=True)
            test_file.write_text(
                "import PhaslitDSP\nimport Testing\nstruct B { @Test func x() { #expect(true) } }\n",
                encoding="utf-8",
            )
            src_file.write_text("let a = 1\n", encoding="utf-8")

            err = io.StringIO()
            with redirect_stderr(err):
                code = ctq.main(
                    environ={"usage_paths": "Tests/PhaslitDSPTests Sources/Core/PhaslitDSP/Prod.swift"},
                    root_dir=root,
                )
            self.assertEqual(code, 1)
            self.assertIn("tautological-expect", err.getvalue())

            err2 = io.StringIO()
            with redirect_stderr(err2):
                code2 = ctq.main(
                    environ={"usage_paths": "Tests/PhaslitDSPTests/BadTests.swift"},
                    root_dir=root,
                )
            self.assertEqual(code2, 1)

            out = io.StringIO()
            with redirect_stdout(out):
                code3 = ctq.main(
                    environ={"usage_paths": "Sources/Core/PhaslitDSP/Prod.swift"},
                    root_dir=root,
                )
            self.assertEqual(code3, 0)
            self.assertIn("(0 files, 0 tests)", out.getvalue())

    def test_real_repository_passes(self) -> None:
        out = io.StringIO()
        err = io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = ctq.main(environ={}, root_dir=REPO_ROOT)
        self.assertEqual(code, 0, msg=err.getvalue())
        self.assertIn("OK: test quality checks passed", out.getvalue())


if __name__ == "__main__":
    unittest.main()
