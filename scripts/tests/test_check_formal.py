from __future__ import annotations

import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_script_module

check_formal = load_script_module("check_formal", "check-formal.py")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _make_fake_suite(
    rel_path: str = "specs/quint/Demo.qnt",
    source_files: tuple[str, ...] = ("Sources/Demo.swift",),
    simulations: tuple[object, ...] | None = None,
) -> tuple[object, ...]:
    default_sims = (
        check_formal.SimulationCase(
            name="safety",
            main_module="Demo",
            invariants=("InvA", "InvB"),
            max_samples=50,
            max_steps=10,
            expect_violation=None,
        ),
        check_formal.SimulationCase(
            name="buggy",
            main_module="DemoBuggy",
            invariants=("InvA",),
            max_samples=20,
            max_steps=10,
            expect_violation="InvA",
        ),
    )
    return (
        check_formal.FormalSpecSuite(
            rel_path=rel_path,
            test_module="Demo",
            source_files=source_files,
            simulations=default_sims if simulations is None else simulations,
        ),
    )


def _create_spec_file(
    root: Path,
    rel_path: str = "specs/quint/Demo.qnt",
    source_files: tuple[str, ...] = ("Sources/Demo.swift",),
) -> Path:
    path = root / rel_path
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("module Demo {}\n", encoding="utf-8")
    for src in source_files:
        src_path = root / src
        src_path.parent.mkdir(parents=True, exist_ok=True)
        src_path.write_text("// stub\n", encoding="utf-8")
    return path


class ParseArgsTests(unittest.TestCase):
    def test_defaults(self) -> None:
        opts = check_formal.parse_args([])
        self.assertIsNone(opts.quint_path)
        self.assertEqual(opts.seed, check_formal.DEFAULT_SEED)
        self.assertIsNone(opts.max_samples)

    def test_parses_all_options_in_both_forms(self) -> None:
        opts1 = check_formal.parse_args(["--quint", "/bin/quint", "--seed", "0x42", "--max-samples", "25"])
        self.assertEqual(opts1.quint_path, "/bin/quint")
        self.assertEqual(opts1.seed, "0x42")
        self.assertEqual(opts1.max_samples, 25)

        opts2 = check_formal.parse_args(["--quint=/opt/quint", "--seed=0x7", "--max-samples=100"])
        self.assertEqual(opts2.quint_path, "/opt/quint")
        self.assertEqual(opts2.seed, "0x7")
        self.assertEqual(opts2.max_samples, 100)

    def test_help_exits_zero(self) -> None:
        out = io.StringIO()
        with redirect_stdout(out), self.assertRaises(SystemExit) as ctx:
            check_formal.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("Usage:", out.getvalue())

    def test_invalid_arguments_exit_two(self) -> None:
        invalid_argvs = [
            ["--unknown"],
            ["--quint"],
            ["--seed"],
            ["--max-samples"],
            ["--max-samples", "0"],
            ["--max-samples", "-5"],
            ["--max-samples", "abc"],
        ]
        for argv in invalid_argvs:
            with self.subTest(argv=argv):
                err = io.StringIO()
                with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
                    check_formal.parse_args(argv)
                self.assertEqual(ctx.exception.code, 2)


class BinaryAndRegistryTests(unittest.TestCase):
    def test_missing_quint_binary_fails(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            code = check_formal.main([], which=lambda _name: None)
        self.assertEqual(code, 1)
        self.assertIn("not found in PATH", err.getvalue())

    def test_empty_quint_override_fails(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            code = check_formal.main(["--quint", "   "])
        self.assertEqual(code, 1)
        self.assertIn("must not be empty", err.getvalue())

    def test_missing_registered_spec_and_unregistered_spec_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root, "specs/quint/Extra.qnt")
            err = io.StringIO()
            with redirect_stderr(err):
                code = check_formal.main(
                    ["--quint", "/fake/quint"],
                    root_dir=root,
                    suites=_make_fake_suite(),
                )
            self.assertEqual(code, 1)
            msg = err.getvalue()
            self.assertIn("Registered Quint specification not found: specs/quint/Demo.qnt", msg)
            self.assertIn("Unregistered Quint specification found: specs/quint/Extra.qnt", msg)

    def test_empty_and_missing_source_files_fail(self) -> None:
        scenarios = [
            ("empty", (), (), "has no source_files: specs/quint/Demo.qnt"),
            (
                "missing",
                ("Sources/Missing.swift",),
                (),
                "Registered implementation file not found for specs/quint/Demo.qnt: Sources/Missing.swift",
            ),
        ]
        for label, suite_sources, disk_sources, expected_msg in scenarios:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _create_spec_file(root, source_files=disk_sources)
                err = io.StringIO()
                with redirect_stderr(err):
                    code = check_formal.main(
                        ["--quint", "/fake/quint"],
                        root_dir=root,
                        suites=_make_fake_suite(source_files=suite_sources),
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())

    def test_missing_safety_or_violation_simulation_fails(self) -> None:
        safety_case = check_formal.SimulationCase(
            name="safety",
            main_module="Demo",
            invariants=("InvA",),
            max_samples=10,
            max_steps=5,
            expect_violation=None,
        )
        buggy_case = check_formal.SimulationCase(
            name="buggy",
            main_module="DemoBuggy",
            invariants=("InvA",),
            max_samples=10,
            max_steps=5,
            expect_violation="InvA",
        )
        scenarios = [
            ("no_safety", (buggy_case,), "has no safety simulation: specs/quint/Demo.qnt"),
            ("no_violation", (safety_case,), "has no bug-injection/refutation simulation: specs/quint/Demo.qnt"),
        ]
        for label, sims, expected_msg in scenarios:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _create_spec_file(root)
                err = io.StringIO()
                with redirect_stderr(err):
                    code = check_formal.main(
                        ["--quint", "/fake/quint"],
                        root_dir=root,
                        suites=_make_fake_suite(simulations=sims),
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())


class RunnerExecutionTests(unittest.TestCase):
    def test_success_forces_typescript_backend_and_passes_options(self) -> None:
        recorded: list[list[str]] = []

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append(cmd)
            sub = cmd[1]
            if sub == "typecheck":
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
            if sub == "test":
                return subprocess.CompletedProcess(cmd, 0, stdout="  2 passing (10ms)\n", stderr="")
            if "--main=Demo" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found (12ms).\n", stderr="")
            return subprocess.CompletedProcess(
                cmd,
                1,
                stdout="[violation] Found an issue (4ms).\n  ❌ InvA\n",
                stderr="error: Invariant violated\n",
            )

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root)
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = check_formal.main(
                    ["--seed", "0x99", "--max-samples", "15"],
                    root_dir=root,
                    suites=_make_fake_suite(),
                    runner=fake_runner,
                    which=lambda _name: "/usr/local/bin/quint",
                )

        self.assertEqual(code, 0, msg=err.getvalue())
        self.assertIn(
            "OK: formal checks passed (specs: 1, simulations: 2, backend: typescript, seed: 0x99)", out.getvalue()
        )
        self.assertEqual(len(recorded), 4)
        self.assertEqual(recorded[0][1], "typecheck")
        self.assertIn("--backend=typescript", recorded[1])
        self.assertIn("--seed=0x99", recorded[1])
        self.assertIn("--backend=typescript", recorded[2])
        self.assertIn("--max-samples=15", recorded[2])
        self.assertIn("--backend=typescript", recorded[3])
        self.assertIn("--max-samples=15", recorded[3])

    def test_typecheck_failure_stops_early(self) -> None:
        calls = 0

        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            nonlocal calls
            calls += 1
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="error: typechecking failed\n")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root)
            err = io.StringIO()
            with redirect_stderr(err):
                code = check_formal.main(
                    ["--quint", "/fake/quint"],
                    root_dir=root,
                    suites=_make_fake_suite(),
                    runner=fake_runner,
                )
        self.assertEqual(code, 1)
        self.assertEqual(calls, 1)
        self.assertIn("quint typecheck failed", err.getvalue())

    def test_test_failure_and_zero_passing_tests_fail(self) -> None:
        scenarios = [
            ("nonzero_exit", subprocess.CompletedProcess(["q"], 1, stdout="failed", stderr="err"), "quint test failed"),
            (
                "zero_passing",
                subprocess.CompletedProcess(["q"], 0, stdout="  0 passing (1ms)\n", stderr=""),
                "zero passing tests",
            ),
        ]
        for label, test_proc, expected_msg in scenarios:
            with self.subTest(case=label):

                def fake_runner(
                    cmd: list[str],
                    _test_proc: subprocess.CompletedProcess[str] = test_proc,
                    **_kwargs: object,
                ) -> subprocess.CompletedProcess[str]:
                    if cmd[1] == "typecheck":
                        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                    return _test_proc

                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _create_spec_file(root)
                    err = io.StringIO()
                    with redirect_stderr(err):
                        code = check_formal.main(
                            ["--quint", "/fake/quint"],
                            root_dir=root,
                            suites=_make_fake_suite(),
                            runner=fake_runner,
                        )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())

    def test_safety_simulation_violation_fails(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if cmd[1] == "typecheck":
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
            if cmd[1] == "test":
                return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing (1ms)\n", stderr="")
            return subprocess.CompletedProcess(
                cmd,
                1,
                stdout="[violation] Found an issue\n  ❌ InvA\n",
                stderr="error: Invariant violated\n",
            )

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root)
            err = io.StringIO()
            with redirect_stderr(err):
                code = check_formal.main(
                    ["--quint", "/fake/quint"],
                    root_dir=root,
                    suites=_make_fake_suite(),
                    runner=fake_runner,
                )
        self.assertEqual(code, 1)
        self.assertIn("quint run failed for specs/quint/Demo.qnt [safety]", err.getvalue())

    def test_expected_violation_rejects_pass_and_unrelated_errors(self) -> None:
        scenarios = [
            (
                "unexpected_pass",
                subprocess.CompletedProcess(["q"], 0, stdout="[ok] No violation found\n", stderr=""),
                "unexpectedly passed",
            ),
            (
                "runtime_crash",
                subprocess.CompletedProcess(["q"], 1, stdout="", stderr="error: Runtime error\n"),
                "without expected InvA invariant violation",
            ),
            (
                "wrong_invariant",
                subprocess.CompletedProcess(
                    ["q"],
                    1,
                    stdout="[violation] Found an issue\n  ❌ OtherInv\n",
                    stderr="error: Invariant violated\n",
                ),
                "without expected InvA invariant violation",
            ),
        ]
        for label, buggy_proc, expected_msg in scenarios:
            with self.subTest(case=label):

                def fake_runner(
                    cmd: list[str],
                    _buggy_proc: subprocess.CompletedProcess[str] = buggy_proc,
                    **_kwargs: object,
                ) -> subprocess.CompletedProcess[str]:
                    if cmd[1] == "typecheck":
                        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                    if cmd[1] == "test":
                        return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing (1ms)\n", stderr="")
                    if "--main=Demo" in cmd:
                        return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found\n", stderr="")
                    return _buggy_proc

                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _create_spec_file(root)
                    err = io.StringIO()
                    with redirect_stderr(err):
                        code = check_formal.main(
                            ["--quint", "/fake/quint"],
                            root_dir=root,
                            suites=_make_fake_suite(),
                            runner=fake_runner,
                        )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())

    def test_missing_suites_config_fails_when_suites_not_provided(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = check_formal.main(["--quint", "/fake/quint"], root_dir=Path(tmp))
        self.assertEqual(code, 1)
        self.assertIn("Formal suites config not found", err.getvalue())

    def test_real_repository_passes(self) -> None:
        out = io.StringIO()
        err = io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = check_formal.main([], root_dir=REPO_ROOT)
        self.assertEqual(code, 0, msg=err.getvalue())
        self.assertIn("OK: formal checks passed", out.getvalue())


if __name__ == "__main__":
    unittest.main()
