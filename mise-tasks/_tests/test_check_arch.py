from __future__ import annotations

import io
import json
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from _loader import load_task_module

arch = load_task_module("check_architecture", "check/arch.py")


class TokenizeSwiftTests(unittest.TestCase):
    def test_skips_comments_and_parses_string_variants(self) -> None:
        source = (
            "// line comment\n"
            "/* outer /* nested */ still comment */\n"
            'let a = "hello\\nworld"\n'
            'let b = #"raw "quote" text"#\n'
            'let c = """\nmulti\nline\n"""\n'
        )
        tokens = arch.tokenize_swift(source)
        strings = [tok.value for tok in tokens if tok.kind == "STRING"]
        self.assertEqual(strings, ["hellonworld", 'raw "quote" text', "\nmulti\nline\n"])

    def test_unclosed_block_comment_raises(self) -> None:
        with self.assertRaises(arch.PackageParseError):
            arch.tokenize_swift("/* unclosed /* nested */")

    def test_unclosed_string_literal_raises(self) -> None:
        with self.assertRaises(arch.PackageParseError):
            arch.tokenize_swift('let x = "unclosed')


class ParseTargetsStaticTests(unittest.TestCase):
    def test_parses_targets_and_dependency_forms(self) -> None:
        manifest = """\
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sample",
    targets: [
        .target(
            name: "CPhaslitAtomics",
            path: "Sources/Core/CPhaslitAtomics"
        ),
        .target(
            name: "PhaslitDSP",
            dependencies: [
                "CPhaslitAtomics",
                .target(name: "ExtraTarget"),
                .byName(name: "ByNameTarget"),
                .product(name: "Prod", package: "Pkg"),
            ],
            path: "Sources/Core/PhaslitDSP"
        ),
        .executableTarget(
            name: "PhaslitBenchmark",
            dependencies: ["PhaslitDSP"]
        ),
        .testTarget(
            name: "PhaslitDSPTests",
            dependencies: ["PhaslitDSP"]
        ),
    ]
)
"""
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "Package.swift").write_text(manifest, encoding="utf-8")
            targets = arch.parse_targets_static(tmp)

        self.assertEqual(
            [t.name for t in targets],
            [
                "CPhaslitAtomics",
                "PhaslitDSP",
                "PhaslitBenchmark",
                "PhaslitDSPTests",
            ],
        )
        self.assertEqual(
            targets[1].dependencies,
            ("CPhaslitAtomics", "ExtraTarget", "ByNameTarget", "product:Pkg/Prod"),
        )
        self.assertEqual(targets[2].path, "Sources/PhaslitBenchmark")
        self.assertEqual(targets[3].path, "Tests/PhaslitDSPTests")

    def test_missing_manifest_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, self.assertRaises(arch.PackageParseError):
            arch.parse_targets_static(tmp)


class CheckTargetDependenciesTests(unittest.TestCase):
    def _create_target_dirs(self, root: Path, targets: list[arch.ParsedTarget]) -> None:
        for target in targets:
            if target.kind != "testTarget":
                (root / target.path).mkdir(parents=True, exist_ok=True)

    def test_valid_subset_passes(self) -> None:
        targets = [
            arch.ParsedTarget("CPhaslitAtomics", "target", "Sources/Core/CPhaslitAtomics", ()),
            arch.ParsedTarget(
                "PhaslitDSP",
                "target",
                "Sources/Core/PhaslitDSP",
                ("CPhaslitAtomics",),
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            self._create_target_dirs(Path(tmp), targets)
            violations, count = arch.check_target_dependencies(tmp, targets)
        self.assertEqual(violations, [])
        self.assertEqual(count, 2)

    def test_detects_dependency_and_layout_violations(self) -> None:
        targets = [
            arch.ParsedTarget("CPhaslitAtomics", "target", "Sources/Core/CPhaslitAtomics", ()),
            arch.ParsedTarget(
                "PhaslitDSP",
                "target",
                "Sources/Core/PhaslitDSP",
                ("PhaslitApp",),  # reverse layer dependency
            ),
            arch.ParsedTarget(
                "PhaslitLiveCapture",
                "target",
                "Sources/Audio/PhaslitLiveCapture",
                ("PhaslitFilePlayback",),  # cross audio slice dependency
            ),
            arch.ParsedTarget(
                "PhaslitCoreAudioHAL",
                "target",
                "Sources/Audio/PhaslitCoreAudioHAL",
                ("PhaslitLiveCapture",),  # HAL -> slice reverse dependency
            ),
            arch.ParsedTarget(
                "PhaslitApplication",
                "target",
                "Sources/Application/PhaslitApplication",
                ("CPhaslitAtomics",),  # Application -> Atomics direct dependency
            ),
            arch.ParsedTarget(
                "PhaslitApp",
                "executableTarget",
                "Sources/Presentation/PhaslitApp",
                ("PhaslitLiveCapture",),  # Presentation -> Audio direct dependency
            ),
            arch.ParsedTarget(
                "UnknownTarget",
                "target",
                "Sources/Core/UnknownTarget",
                (),
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._create_target_dirs(root, targets)
            (root / "Sources" / "InvalidLayer").mkdir(parents=True)
            (root / "Sources" / "Core" / "UnregisteredDir").mkdir(parents=True)
            violations, _ = arch.check_target_dependencies(tmp, targets)

        joined = "\n".join(violations)
        self.assertIn("Reverse dependency from lower layer to higher layer", joined)
        self.assertIn("Cross-dependency between Audio feature slices is forbidden", joined)
        self.assertIn("Reverse dependency from Audio shared HAL to an Audio feature slice is forbidden", joined)
        self.assertIn("Direct dependency from Application layer to CPhaslitAtomics is forbidden", joined)
        self.assertIn("Direct dependency from Presentation layer to Audio layer / CPhaslitAtomics is forbidden", joined)
        self.assertIn("Unregistered production target `UnknownTarget`", joined)
        self.assertIn("mise-tasks/check/arch.py", joined)
        self.assertIn("Undefined layer directory", joined)
        self.assertIn("not registered in Package.swift", joined)

    def test_valid_test_support_targets_pass(self) -> None:
        targets = [
            arch.ParsedTarget("CPhaslitAtomics", "target", "Sources/Core/CPhaslitAtomics", ()),
            arch.ParsedTarget(
                "CPhaslitAllocationTracker",
                "target",
                "Tests/CPhaslitAllocationTracker",
                (),
            ),
            arch.ParsedTarget(
                "PhaslitAllocationTracker",
                "target",
                "Tests/PhaslitAllocationTracker",
                ("CPhaslitAllocationTracker",),
            ),
            arch.ParsedTarget(
                "PhaslitITFTestSupport",
                "target",
                "Tests/PhaslitITFTestSupport",
                (),
            ),
            arch.ParsedTarget(
                "PhaslitConcurrencyTestSupport",
                "target",
                "Tests/PhaslitConcurrencyTestSupport",
                (),
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for target in targets:
                (root / target.path).mkdir(parents=True, exist_ok=True)
            violations, count = arch.check_target_dependencies(tmp, targets)
        self.assertEqual(violations, [])
        self.assertEqual(count, 1)

    def test_detects_test_support_target_violations(self) -> None:
        targets = [
            arch.ParsedTarget(
                "CPhaslitAtomics",
                "target",
                "Sources/Core/CPhaslitAtomics",
                ("PhaslitAllocationTracker",),  # production -> test-only
            ),
            arch.ParsedTarget(
                "CPhaslitAllocationTracker",
                "executableTarget",  # wrong kind
                "Sources/Core/CPhaslitAllocationTracker",  # wrong path
                ("CPhaslitAtomics",),  # disallowed dependency
            ),
            arch.ParsedTarget(
                "PhaslitAllocationTracker",
                "target",
                "Tests/PhaslitAllocationTracker",  # missing directory
                (),
            ),
            arch.ParsedTarget(
                "PhaslitDSP",
                "target",
                "Sources/Core/PhaslitDSP",
                ("PhaslitITFTestSupport", "PhaslitConcurrencyTestSupport"),  # production -> test-only
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sources/Core/CPhaslitAtomics").mkdir(parents=True, exist_ok=True)
            (root / "Sources/Core/PhaslitDSP").mkdir(parents=True, exist_ok=True)
            violations, count = arch.check_target_dependencies(tmp, targets)
        joined = "\n".join(violations)
        self.assertEqual(count, 2)
        self.assertIn("Production target must not depend on test-only target", joined)
        self.assertIn(
            "`PhaslitDSP` -> `PhaslitITFTestSupport`: Production target must not depend on test-only target", joined
        )
        self.assertIn(
            "`PhaslitDSP` -> `PhaslitConcurrencyTestSupport`: Production target must not depend on test-only target",
            joined,
        )
        self.assertIn("must have kind `.target`", joined)
        self.assertIn("Test-only target `CPhaslitAllocationTracker` path does not match convention", joined)
        self.assertIn("Directory for test-only target `CPhaslitAllocationTracker` does not exist", joined)
        self.assertIn("Test-only target `CPhaslitAllocationTracker` -> `CPhaslitAtomics`", joined)
        self.assertIn("Directory for test-only target `PhaslitAllocationTracker` does not exist", joined)

    def test_detects_localization_dependency_violations(self) -> None:
        targets = [
            arch.ParsedTarget("CPhaslitAtomics", "target", "Sources/Core/CPhaslitAtomics", ()),
            arch.ParsedTarget(
                "PhaslitLocalization",
                "target",
                "Sources/Core/PhaslitLocalization",
                ("CPhaslitAtomics",),  # localization must remain dependency-free
            ),
            arch.ParsedTarget(
                "PhaslitDSP",
                "target",
                "Sources/Core/PhaslitDSP",
                ("PhaslitLocalization",),  # DSP must remain resource-free
            ),
            arch.ParsedTarget(
                "PhaslitBenchmark",
                "executableTarget",
                "Sources/Presentation/PhaslitBenchmark",
                ("PhaslitLocalization",),  # CLI benchmark must remain localization-free
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            self._create_target_dirs(Path(tmp), targets)
            violations, _ = arch.check_target_dependencies(tmp, targets)

        joined = "\n".join(violations)
        self.assertIn("`PhaslitLocalization` -> `CPhaslitAtomics`", joined)
        self.assertIn("`PhaslitDSP` -> `PhaslitLocalization`", joined)
        self.assertIn("`PhaslitBenchmark` -> `PhaslitLocalization`", joined)


class CheckForbiddenImportsTests(unittest.TestCase):
    def test_ignores_comments_and_strings_and_detects_real_imports(self) -> None:
        swift_code = """\
// import SwiftUI
/* import AppKit /* nested import AVFoundation */ */
let fake = "import CoreAudio"
let raw = #"import AVFAudio"#
@preconcurrency private import SwiftUI; import struct Foundation.URL
import AudioToolbox
"""
        c_code = """\
// #include <SwiftUI/SwiftUI.h>
/* @import AppKit; */
#include <CoreAudio/CoreAudio.h>
@import AVFoundation;
"""
        with tempfile.TemporaryDirectory() as tmp:
            dsp_dir = Path(tmp, "Sources/Core/PhaslitDSP")
            dsp_dir.mkdir(parents=True)
            (dsp_dir / "Sample.swift").write_text(swift_code, encoding="utf-8")
            (dsp_dir / "Bridge.m").write_text(c_code, encoding="utf-8")

            violations = arch.check_forbidden_imports(tmp)

        joined = "\n".join(violations)
        self.assertIn("Sample.swift:5: Forbidden framework import `SwiftUI`", joined)
        self.assertIn("Sample.swift:6: Forbidden framework import `AudioToolbox`", joined)
        self.assertIn("Bridge.m:3: Forbidden framework import `CoreAudio`", joined)
        self.assertIn("Bridge.m:4: Forbidden framework import `AVFoundation`", joined)
        self.assertNotIn("AppKit", joined)
        self.assertNotIn("AVFAudio", joined)

    def test_detects_forbidden_imports_in_localization_target(self) -> None:
        swift_code = "import SwiftUI\nimport AppKit\nimport CoreAudio\nimport Foundation\n"
        with tempfile.TemporaryDirectory() as tmp:
            l10n_dir = Path(tmp, "Sources/Core/PhaslitLocalization")
            l10n_dir.mkdir(parents=True)
            (l10n_dir / "Sample.swift").write_text(swift_code, encoding="utf-8")

            violations = arch.check_forbidden_imports(tmp)

        joined = "\n".join(violations)
        self.assertIn("Sample.swift:1: Forbidden framework import `SwiftUI`", joined)
        self.assertIn("Sample.swift:2: Forbidden framework import `AppKit`", joined)
        self.assertIn("Sample.swift:3: Forbidden framework import `CoreAudio`", joined)
        self.assertNotIn("Foundation", joined)


class CheckDocBudgetsTests(unittest.TestCase):
    def test_passes_within_budget_and_skips_optional_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "AGENTS.md").write_text("# Agents\nOK\n", encoding="utf-8")
            violations, summaries = arch.check_doc_budgets(tmp)

        self.assertEqual(violations, [])
        self.assertTrue(any("AGENTS.md: 2/100 lines" in s for s in summaries))
        self.assertTrue(any("docs/architecture.md: skipped" in s for s in summaries))

    def test_detects_missing_required_and_exceeded_budgets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            violations, _ = arch.check_doc_budgets(tmp)
        self.assertEqual(len(violations), 1)
        self.assertIn("Required document not found", violations[0])

        with tempfile.TemporaryDirectory() as tmp:
            too_long = "\n".join(["a" * 50] * 105)
            Path(tmp, "AGENTS.md").write_text(too_long, encoding="utf-8")
            violations, _ = arch.check_doc_budgets(tmp)
        self.assertEqual(len(violations), 1)
        self.assertIn("lines 105 > max 100", violations[0])
        self.assertIn("chars 5354 > max 4500", violations[0])

    def test_strip_non_prose_excludes_html_comments_and_mermaid_blocks(self) -> None:
        sample = (
            "<!--\nmulti-line\nmeta comment\n-->\n"
            "Intro <!-- one --> and <!-- two --> end.\n"
            "```mermaid\n"
            "flowchart TB\n"
            "    A --> B\n"
            "```\n"
            "~~~MERMAID title\n"
            "graph LR\n"
            "    X --> Y\n"
            "~~~\n"
            "```bash\n"
            "echo '<!-- keep me -->'\n"
            "```\n"
            "Tail\n"
        )
        stripped = arch.strip_non_prose_for_char_budget(sample)
        self.assertNotIn("multi-line", stripped)
        self.assertNotIn("one", stripped)
        self.assertNotIn("two", stripped)
        self.assertNotIn("flowchart", stripped)
        self.assertNotIn("graph LR", stripped)
        self.assertIn("Intro  and  end.\n", stripped)
        self.assertIn("```bash\necho '<!-- keep me -->'\n```\n", stripped)
        self.assertTrue(stripped.endswith("Tail\n"))

    def test_strip_non_prose_handles_unclosed_comment_and_mermaid_fence(self) -> None:
        self.assertEqual(arch.strip_non_prose_for_char_budget("Keep <!-- unclosed\nignored\n"), "Keep ")
        self.assertEqual(
            arch.strip_non_prose_for_char_budget("Keep\n```mermaid\n    ```\nA --> B\n"),
            "Keep\n",
        )

    def test_architecture_doc_counts_prose_only_for_char_budget(self) -> None:
        large_mermaid = "```mermaid\n" + ("A --> B\n" * 100) + "```\n"
        large_comment = "<!-- " + ("c" * 5000) + " -->\n"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "AGENTS.md").write_text("# Agents\n", encoding="utf-8")
            (root / "docs").mkdir()
            (root / "docs" / "architecture.md").write_text(
                large_comment + "# Architecture\nShort prose.\n" + large_mermaid,
                encoding="utf-8",
            )
            violations, summaries = arch.check_doc_budgets(tmp)
        self.assertEqual(violations, [])
        self.assertTrue(any("docs/architecture.md: 105/200 lines, 29/8000 chars" in s for s in summaries))

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "AGENTS.md").write_text("# Agents\n", encoding="utf-8")
            (root / "docs").mkdir()
            (root / "docs" / "architecture.md").write_text(
                large_comment + "a" * 8001 + "\n",
                encoding="utf-8",
            )
            violations, _ = arch.check_doc_budgets(tmp)
        self.assertEqual(len(violations), 1)
        self.assertIn("chars 8003 > max 8000", violations[0])


class MainEntrypointTests(unittest.TestCase):
    def test_real_repository_passes(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        stdout_buf = io.StringIO()
        stderr_buf = io.StringIO()
        with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
            code = arch.main(environ={"usage_root": str(repo_root)})
        self.assertEqual(code, 0, msg=stderr_buf.getvalue())
        self.assertIn("OK: architecture checks passed", stdout_buf.getvalue())

    def test_nonexistent_root_returns_error(self) -> None:
        stderr_buf = io.StringIO()
        with redirect_stderr(stderr_buf):
            code = arch.main(environ={"usage_root": str(Path(tempfile.gettempdir()) / "phaslit-does-not-exist-xyz")})
        self.assertEqual(code, 1)
        self.assertIn("does not exist", stderr_buf.getvalue())


class ParseTargetsDumpPackageTests(unittest.TestCase):
    def test_parses_targets_paths_and_dependency_variants(self) -> None:
        manifest = {
            "targets": [
                {
                    "name": "PhaslitDSP",
                    "type": "regular",
                    "path": "Sources/Core/PhaslitDSP",
                    "dependencies": [
                        {"byName": ["CPhaslitAtomics", None]},
                    ],
                },
                {
                    "name": "PhaslitApp",
                    "type": "executable",
                    "dependencies": [
                        {"target": ["PhaslitApplication", None]},
                        {"product": ["SomeProduct", "SomePkg", None, None]},
                    ],
                },
                {
                    "name": "PhaslitDSPTests",
                    "type": "test",
                    "dependencies": [
                        {"byName": ["PhaslitDSP", None]},
                    ],
                },
            ]
        }
        completed = subprocess.CompletedProcess(
            args=["swift", "package", "dump-package"],
            returncode=0,
            stdout=json.dumps(manifest),
            stderr="",
        )
        with mock.patch.object(arch.subprocess, "run", return_value=completed):
            targets = arch.parse_targets_dump_package("/work/repo")

        by_name = {t.name: t for t in targets}
        self.assertEqual(by_name["PhaslitDSP"].kind, "target")
        self.assertEqual(by_name["PhaslitDSP"].path, "Sources/Core/PhaslitDSP")
        self.assertEqual(by_name["PhaslitDSP"].dependencies, ("CPhaslitAtomics",))

        self.assertEqual(by_name["PhaslitApp"].kind, "executableTarget")
        self.assertEqual(by_name["PhaslitApp"].path, "Sources/PhaslitApp")
        self.assertEqual(
            by_name["PhaslitApp"].dependencies,
            ("PhaslitApplication", "product:SomePkg/SomeProduct"),
        )

        self.assertEqual(by_name["PhaslitDSPTests"].kind, "testTarget")
        self.assertEqual(by_name["PhaslitDSPTests"].path, "Tests/PhaslitDSPTests")

    def test_error_paths_raise_package_parse_error(self) -> None:
        with (
            mock.patch.object(arch.subprocess, "run", side_effect=OSError("missing swift")),
            self.assertRaises(arch.PackageParseError),
        ):
            arch.parse_targets_dump_package("/work/repo")

        called_err = subprocess.CalledProcessError(
            returncode=1,
            cmd=["swift", "package", "dump-package"],
            stderr="invalid manifest",
        )
        with (
            mock.patch.object(arch.subprocess, "run", side_effect=called_err),
            self.assertRaises(arch.PackageParseError),
        ):
            arch.parse_targets_dump_package("/work/repo")

        bad_payload_cases = (
            ("invalid JSON", "{not-json"),
            ("missing target name", json.dumps({"targets": [{"type": "regular"}]})),
            ("non-dict dependency", json.dumps({"targets": [{"name": "A", "dependencies": ["bad"]}]})),
            ("unknown dependency kind", json.dumps({"targets": [{"name": "A", "dependencies": [{"unknown": []}]}]})),
        )
        for label, bad_stdout in bad_payload_cases:
            completed = subprocess.CompletedProcess(
                args=["swift", "package", "dump-package"],
                returncode=0,
                stdout=bad_stdout,
                stderr="",
            )
            with (
                self.subTest(case=label),
                mock.patch.object(arch.subprocess, "run", return_value=completed),
                self.assertRaises(arch.PackageParseError),
            ):
                arch.parse_targets_dump_package("/work/repo")


if __name__ == "__main__":
    unittest.main()
