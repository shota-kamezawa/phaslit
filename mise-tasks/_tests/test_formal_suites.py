from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from _loader import load_lib_module

formal_suites = load_lib_module("formal_suites")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _write_config(root: Path, content: str) -> Path:
    cfg = root / formal_suites.SUITES_CONFIG_REL_PATH
    cfg.parent.mkdir(parents=True, exist_ok=True)
    cfg.write_text(content, encoding="utf-8")
    return cfg


def _valid_suite_toml(extra_trace: str = "", extra_case: str = "") -> str:
    return (
        """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["Sources/Demo.swift"]
"""
        + extra_trace
        + """
[[suites.cases]]
name = "safety"
main_module = "Demo"
invariants = ["InvA"]
max_samples = 100
max_steps = 20

[[suites.cases]]
name = "buggy"
main_module = "DemoBuggy"
invariants = ["InvA"]
max_samples = 50
max_steps = 10
expect_violation = "InvA"
"""
        + extra_case
    )


class RepositorySuitesConfigTests(unittest.TestCase):
    def test_loads_real_repository_suites_toml(self) -> None:
        bundle = formal_suites.load_formal_suites(REPO_ROOT)
        self.assertEqual(len(bundle.spec_suites), 3)
        self.assertEqual(len(bundle.verify_suites), 3)
        self.assertEqual(
            [suite.rel_path for suite in bundle.spec_suites],
            [
                "specs/quint/LivePipelineSwapBox.qnt",
                "specs/quint/AudioInputCoordinator.qnt",
                "specs/quint/LiveHandoffMute.qnt",
            ],
        )
        self.assertEqual([len(suite.simulations) for suite in bundle.spec_suites], [3, 4, 7])
        self.assertEqual([len(suite.cases) for suite in bundle.verify_suites], [3, 4, 7])

        handoff_verify = bundle.verify_suites[2]
        self.assertEqual(handoff_verify.cases[0].name, "safety-bounded")
        self.assertEqual(handoff_verify.cases[0].main_module, "LiveHandoffMuteBounded")

        self.assertEqual(
            [target.name for target in bundle.trace_targets],
            ["LivePipelineSwapBox", "AudioInputCoordinator", "LiveHandoffMute"],
        )
        self.assertEqual(bundle.trace_targets[0].swift_test_filter, "LivePipelineSwapITFReplayTests")
        self.assertEqual(bundle.trace_targets[1].swift_test_filter, "AudioInputCoordinatorITFReplayTests")
        self.assertEqual(bundle.trace_targets[2].swift_test_filter, "LiveHandoffMuteITFReplayTests")

        self.assertEqual(formal_suites.load_spec_suites(REPO_ROOT), bundle.spec_suites)
        self.assertEqual(formal_suites.load_verify_suites(REPO_ROOT), bundle.verify_suites)
        self.assertEqual(formal_suites.load_trace_targets(REPO_ROOT), bundle.trace_targets)

        self.assertEqual(formal_suites.validate_spec_suites(REPO_ROOT, bundle.spec_suites), [])
        self.assertEqual(formal_suites.validate_verify_suites(REPO_ROOT, bundle.verify_suites), [])
        self.assertEqual(formal_suites.validate_trace_targets(REPO_ROOT, bundle.trace_targets), [])


class LoadFormalSuitesValidationTests(unittest.TestCase):
    def test_missing_file_and_invalid_toml_raise(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaisesRegex(formal_suites.FormalSuitesConfigError, "not found"):
                formal_suites.load_formal_suites(root)

            _write_config(root, "[[suites]\nbroken = ")
            with self.assertRaisesRegex(formal_suites.FormalSuitesConfigError, "Invalid TOML"):
                formal_suites.load_formal_suites(root)

    def test_trace_inherits_safety_defaults_and_supports_explicit_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_config(
                root,
                _valid_suite_toml(
                    extra_trace="""
[suites.trace]
swift_test_filter = "DemoITFTests"
main_module = "DemoCustom"
invariants = ["InvCustom"]
"""
                ),
            )
            targets = formal_suites.load_trace_targets(root)
            self.assertEqual(len(targets), 1)
            self.assertEqual(targets[0].main_module, "DemoCustom")
            self.assertEqual(targets[0].invariants, ("InvCustom",))
            self.assertEqual(targets[0].swift_test_filter, "DemoITFTests")

            _write_config(
                root,
                _valid_suite_toml(
                    extra_trace="""
[suites.trace]
swift_test_filter = "DemoITFTests"
"""
                ),
            )
            inherited = formal_suites.load_trace_targets(root)[0]
            self.assertEqual(inherited.main_module, "Demo")
            self.assertEqual(inherited.invariants, ("InvA",))

    def test_rejects_schema_errors(self) -> None:
        cases: list[tuple[str, str, str]] = [
            ("unknown_top_level", "extra = 1\n" + _valid_suite_toml(), "Unknown key"),
            ("empty_suites", "suites = []\n", "must be a non-empty array"),
            ("suite_not_table", 'suites = ["bad"]\n', "must be a table"),
            (
                "missing_name",
                """\
[[suites]]
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["Sources/Demo.swift"]
[[suites.cases]]
name = "safety"
main_module = "Demo"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
""",
                "Missing required key 'name'",
            ),
            (
                "empty_source_files",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = []
[[suites.cases]]
name = "safety"
main_module = "Demo"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
""",
                "must be a non-empty list of strings",
            ),
            (
                "blank_source_file",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["   "]
[[suites.cases]]
name = "safety"
main_module = "Demo"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
""",
                "source_files[0]",
            ),
            (
                "missing_source_files",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
[[suites.cases]]
name = "safety"
main_module = "Demo"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
""",
                "Missing required key 'source_files'",
            ),
            (
                "duplicate_suite_name",
                _valid_suite_toml() + "\n" + _valid_suite_toml().replace("Demo.qnt", "Other.qnt"),
                "Duplicate suite name",
            ),
            (
                "duplicate_suite_spec",
                _valid_suite_toml() + "\n" + _valid_suite_toml().replace('name = "Demo"', 'name = "Other"'),
                "Duplicate suite spec",
            ),
            (
                "empty_cases",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["Sources/Demo.swift"]
cases = []
""",
                "Key 'cases' in suites[0] must be a non-empty array",
            ),
            (
                "case_not_table",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["Sources/Demo.swift"]
cases = ["bad"]
""",
                "suites[0].cases[0] must be a table",
            ),
            (
                "duplicate_case_name",
                _valid_suite_toml(
                    extra_case="""
[[suites.cases]]
name = "buggy"
main_module = "DemoBuggy2"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
expect_violation = "InvA"
"""
                ),
                "Duplicate case name",
            ),
            (
                "duplicate_verify_name",
                _valid_suite_toml(
                    extra_case="""
[[suites.cases]]
name = "buggy2"
verify_name = "safety"
main_module = "DemoBuggy2"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
expect_violation = "InvA"
"""
                ),
                "Duplicate verify_name",
            ),
            (
                "bool_max_samples",
                _valid_suite_toml().replace("max_samples = 100", "max_samples = true"),
                "must be a positive integer",
            ),
            (
                "missing_max_steps",
                _valid_suite_toml().replace("max_steps = 20\n", ""),
                "Missing required key 'max_steps'",
            ),
            (
                "blank_expect_violation",
                _valid_suite_toml().replace('expect_violation = "InvA"', 'expect_violation = "  "'),
                "must be a non-empty string",
            ),
            (
                "blank_name",
                _valid_suite_toml().replace('name = "Demo"', 'name = ""'),
                "must be a non-empty string",
            ),
            (
                "trace_not_table",
                _valid_suite_toml(extra_trace='trace = "bad"\n'),
                "suites[0].trace must be a table",
            ),
            (
                "trace_missing_main_no_safety",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["Sources/Demo.swift"]
[suites.trace]
swift_test_filter = "DemoITFTests"
[[suites.cases]]
name = "buggy"
main_module = "DemoBuggy"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
expect_violation = "InvA"
""",
                "omits 'main_module'",
            ),
            (
                "trace_missing_invariants_no_safety",
                """\
[[suites]]
name = "Demo"
spec = "specs/quint/Demo.qnt"
test_module = "Demo"
source_files = ["Sources/Demo.swift"]
[suites.trace]
swift_test_filter = "DemoITFTests"
main_module = "Demo"
[[suites.cases]]
name = "buggy"
main_module = "DemoBuggy"
invariants = ["InvA"]
max_samples = 10
max_steps = 5
expect_violation = "InvA"
""",
                "omits 'invariants'",
            ),
        ]

        for label, content, expected_msg in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_config(root, content)
                with self.assertRaises(formal_suites.FormalSuitesConfigError) as ctx:
                    formal_suites.load_formal_suites(root)
                self.assertIn(expected_msg, str(ctx.exception))


class SuiteValidatorsTests(unittest.TestCase):
    def test_validate_functions_report_missing_and_unregistered_specs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            extra = root / "specs/quint/Extra.qnt"
            extra.parent.mkdir(parents=True, exist_ok=True)
            extra.write_text("module Extra {}\n", encoding="utf-8")

            spec_errors = formal_suites.validate_spec_suites(
                root,
                (
                    formal_suites.FormalSpecSuite(
                        rel_path="specs/quint/Missing.qnt",
                        test_module="Missing",
                        source_files=(),
                        simulations=(),
                    ),
                ),
            )
            spec_msg = "\n".join(spec_errors)
            self.assertIn("not found: specs/quint/Missing.qnt", spec_msg)
            self.assertIn("no source_files", spec_msg)
            self.assertIn("no safety simulation", spec_msg)
            self.assertIn("no bug-injection/refutation simulation", spec_msg)
            self.assertIn("add it to specs/quint/suites.toml", spec_msg)

            verify_errors = formal_suites.validate_verify_suites(
                root,
                (formal_suites.FormalVerifySuite(rel_path="specs/quint/Missing.qnt", cases=()),),
            )
            verify_msg = "\n".join(verify_errors)
            self.assertIn("no safety case", verify_msg)
            self.assertIn("no bug-injection/refutation case", verify_msg)
            self.assertIn("add it to specs/quint/suites.toml", verify_msg)

            self.assertEqual(
                formal_suites.validate_trace_targets(root, ()),
                ["No trace verification targets are registered."],
            )
            trace_errors = formal_suites.validate_trace_targets(
                root,
                (
                    formal_suites.TraceSpecTarget(
                        name="Missing",
                        spec_rel_path="specs/quint/Missing.qnt",
                        main_module="Missing",
                        invariants=(),
                        swift_test_filter="MissingTests",
                    ),
                ),
            )
            trace_msg = "\n".join(trace_errors)
            self.assertIn("not found: specs/quint/Missing.qnt", trace_msg)
            self.assertIn("no invariants configured", trace_msg)


if __name__ == "__main__":
    unittest.main()
