from __future__ import annotations

import io
import subprocess
import tempfile
import tomllib
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_script_module

check_formal = load_script_module("check_formal", "check-formal.py")
check_formal_verify = load_script_module("check_formal_verify", "check-formal-verify.py")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _make_fake_suite(
    rel_path: str = "specs/quint/Demo.qnt",
    cases: tuple[object, ...] | None = None,
) -> tuple[object, ...]:
    default_cases = (
        check_formal_verify.VerificationCase(
            name="safety",
            main_module="Demo",
            invariants=("InvA", "InvB"),
            expect_violation=None,
        ),
        check_formal_verify.VerificationCase(
            name="buggy",
            main_module="DemoBuggy",
            invariants=("InvA",),
            expect_violation="InvA",
        ),
    )
    return (
        check_formal_verify.FormalVerifySuite(
            rel_path=rel_path,
            cases=default_cases if cases is None else cases,
        ),
    )


def _create_fake_layout(root: Path, rel_path: str = "specs/quint/Demo.qnt") -> tuple[Path, Path]:
    spec_path = root / rel_path
    spec_path.parent.mkdir(parents=True, exist_ok=True)
    spec_path.write_text("module Demo {}\n", encoding="utf-8")

    apalache_dir = root / "apalache"
    bin_dir = apalache_dir / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    mc = bin_dir / "apalache-mc"
    mc.write_text("#!/bin/sh\n", encoding="utf-8")
    return spec_path, apalache_dir


def _fake_which(mapping: dict[str, str | None]):
    return lambda name: mapping.get(name)


def _ok_result(cmd: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(
        cmd,
        0,
        stdout="Model checking completed. No error has been found.\n[ok] No violation found (100ms).\n",
        stderr="",
    )


def _violation_result(cmd: list[str], *, tlc_style: bool = True) -> subprocess.CompletedProcess[str]:
    marker = "Error: Invariant q_inv is violated." if tlc_style else "error: found a counterexample"
    return subprocess.CompletedProcess(
        cmd,
        1,
        stdout=f"{marker}\n[violation] Found an issue (50ms).\n",
        stderr="",
    )


class ParseArgsTests(unittest.TestCase):
    def test_defaults(self) -> None:
        opts = check_formal_verify.parse_args([])
        self.assertIsNone(opts.quint_path)
        self.assertIsNone(opts.apalache_dir)
        self.assertEqual(opts.apalache_version, check_formal_verify.DEFAULT_APALACHE_VERSION)
        self.assertIsNone(opts.spec_filter)

    def test_parses_all_options_in_both_forms(self) -> None:
        opts1 = check_formal_verify.parse_args(
            ["--quint", "/bin/quint", "--apalache-dir", "/opt/ap", "--apalache-version", "0.99.0", "--spec", "Swap"]
        )
        self.assertEqual(opts1.quint_path, "/bin/quint")
        self.assertEqual(opts1.apalache_dir, "/opt/ap")
        self.assertEqual(opts1.apalache_version, "0.99.0")
        self.assertEqual(opts1.spec_filter, "Swap")

        opts2 = check_formal_verify.parse_args(
            ["--quint=/bin/q", "--apalache-dir=/opt/a", "--apalache-version=1.0.0", "--spec=Mute"]
        )
        self.assertEqual(opts2.quint_path, "/bin/q")
        self.assertEqual(opts2.apalache_dir, "/opt/a")
        self.assertEqual(opts2.apalache_version, "1.0.0")
        self.assertEqual(opts2.spec_filter, "Mute")

    def test_help_exits_zero(self) -> None:
        out = io.StringIO()
        with redirect_stdout(out), self.assertRaises(SystemExit) as ctx:
            check_formal_verify.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("Usage:", out.getvalue())

    def test_invalid_arguments_exit_two(self) -> None:
        invalid_argvs = [
            ["--unknown"],
            ["--quint"],
            ["--apalache-dir"],
            ["--apalache-version"],
            ["--apalache-version", "   "],
            ["--spec"],
        ]
        for argv in invalid_argvs:
            with self.subTest(argv=argv):
                err = io.StringIO()
                with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
                    check_formal_verify.parse_args(argv)
                self.assertEqual(ctx.exception.code, 2)


class ToolResolutionTests(unittest.TestCase):
    def test_allocate_ephemeral_port_returns_valid_tcp_port(self) -> None:
        port = check_formal_verify.allocate_ephemeral_port()
        self.assertIsInstance(port, int)
        self.assertGreaterEqual(port, 1)
        self.assertLessEqual(port, 65535)

    def test_missing_or_empty_quint(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(check_formal_verify.main([], which=_fake_which({})), 1)
        self.assertIn("`quint`", err.getvalue())

        err2 = io.StringIO()
        with redirect_stderr(err2):
            self.assertEqual(check_formal_verify.main(["--quint", "  "], which=_fake_which({})), 1)
        self.assertIn("--quint must not be empty", err2.getvalue())

    def test_missing_java(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(check_formal_verify.main([], which=_fake_which({"quint": "/bin/quint"})), 1)
        self.assertIn("`java`", err.getvalue())

    def test_missing_or_invalid_apalache(self) -> None:
        which_no_ap = _fake_which({"quint": "/bin/quint", "java": "/bin/java"})
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(check_formal_verify.main([], which=which_no_ap), 1)
        self.assertIn("`apalache-mc`", err.getvalue())

        err_empty = io.StringIO()
        with redirect_stderr(err_empty):
            self.assertEqual(check_formal_verify.main(["--apalache-dir", "  "], which=which_no_ap), 1)
        self.assertIn("--apalache-dir must not be empty", err_empty.getvalue())

        with tempfile.TemporaryDirectory() as tmp:
            err_missing = io.StringIO()
            with redirect_stderr(err_missing):
                self.assertEqual(check_formal_verify.main(["--apalache-dir", tmp], which=which_no_ap), 1)
            self.assertIn("Apalache binary not found", err_missing.getvalue())

    def test_resolves_apalache_dir_from_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, apalache_dir = _create_fake_layout(root)
            resolved = check_formal_verify.resolve_apalache_dir(
                None,
                _fake_which({"apalache-mc": str(apalache_dir / "bin" / "apalache-mc")}),
            )
            self.assertEqual(resolved, apalache_dir.resolve())


class RegistryValidationTests(unittest.TestCase):
    def test_detects_missing_file_missing_cases_and_unregistered_spec(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            extra = root / "specs/quint/Extra.qnt"
            extra.parent.mkdir(parents=True, exist_ok=True)
            extra.write_text("module Extra {}\n", encoding="utf-8")

            suites = (
                check_formal_verify.FormalVerifySuite(
                    rel_path="specs/quint/Missing.qnt",
                    cases=(),
                ),
            )
            errors = check_formal_verify.validate_spec_registry(root, suites)
            joined = "\n".join(errors)
            self.assertIn("not found: specs/quint/Missing.qnt", joined)
            self.assertIn("no safety case", joined)
            self.assertIn("no bug-injection/refutation case", joined)
            self.assertIn("Unregistered Quint specification found: specs/quint/Extra.qnt", joined)


class ExecutionTests(unittest.TestCase):
    def test_runs_all_cases_with_isolated_quint_home_and_cwd(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            spec_path, apalache_dir = _create_fake_layout(root)
            recorded: list[dict[str, object]] = []

            def fake_runner(cmd: list[str], *, capture_output: bool, text: bool, cwd: str, env: dict[str, str]):
                self.assertTrue(capture_output)
                self.assertTrue(text)
                quint_home = Path(env["QUINT_HOME"])
                link = quint_home / "apalache-dist-0.62.4" / "apalache"
                self.assertTrue(link.is_symlink())
                self.assertEqual(link.resolve(), apalache_dir.resolve())
                self.assertNotEqual(Path(cwd).resolve(), root.resolve())
                recorded.append({"cmd": cmd, "cwd": cwd})
                if "--main=DemoBuggy" in cmd:
                    return _violation_result(cmd, tlc_style=False)
                return _ok_result(cmd)

            ports = iter((41234, 41235))
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = check_formal_verify.main(
                    ["--quint", "/bin/quint", "--apalache-dir", str(apalache_dir)],
                    root_dir=root,
                    suites=_make_fake_suite(),
                    runner=fake_runner,
                    which=_fake_which({"java": "/bin/java"}),
                    base_env={"PATH": "/usr/bin"},
                    port_allocator=lambda: next(ports),
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(recorded), 2)
            safety_cmd = recorded[0]["cmd"]
            buggy_cmd = recorded[1]["cmd"]
            assert isinstance(safety_cmd, list)
            assert isinstance(buggy_cmd, list)
            self.assertEqual(safety_cmd[0:3], ["/bin/quint", "verify", str(spec_path.resolve())])
            self.assertIn("--backend=tlc", safety_cmd)
            self.assertIn("--apalache-version=0.62.4", safety_cmd)
            self.assertIn("--server-endpoint=localhost:41234", safety_cmd)
            self.assertIn("--server-endpoint=localhost:41235", buggy_cmd)
            self.assertIn(
                "OK: TLC model checking passed (specs: 1, cases: 2, backend: tlc, apalache: 0.62.4)", out.getvalue()
            )

    def test_spec_filter_selects_matching_or_fails_if_none(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, apalache_dir = _create_fake_layout(root)
            calls: list[list[str]] = []

            def fake_runner(cmd: list[str], **_kwargs):
                calls.append(cmd)
                return _violation_result(cmd) if "--main=DemoBuggy" in cmd else _ok_result(cmd)

            err_none = io.StringIO()
            with redirect_stderr(err_none):
                code_none = check_formal_verify.main(
                    ["--spec", "NoMatch"],
                    root_dir=root,
                    suites=_make_fake_suite(),
                    runner=fake_runner,
                    which=_fake_which(
                        {
                            "quint": "/bin/quint",
                            "java": "/bin/java",
                            "apalache-mc": str(apalache_dir / "bin" / "apalache-mc"),
                        }
                    ),
                )
            self.assertEqual(code_none, 1)
            self.assertIn("No registered Quint specification matched", err_none.getvalue())

            out_ok = io.StringIO()
            with redirect_stdout(out_ok):
                code_ok = check_formal_verify.main(
                    ["--spec", "Demo"],
                    root_dir=root,
                    suites=_make_fake_suite(),
                    runner=fake_runner,
                    which=_fake_which(
                        {
                            "quint": "/bin/quint",
                            "java": "/bin/java",
                            "apalache-mc": str(apalache_dir / "bin" / "apalache-mc"),
                        }
                    ),
                )
            self.assertEqual(code_ok, 0)
            self.assertEqual(len(calls), 2)

    def test_failure_paths(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, apalache_dir = _create_fake_layout(root)
            which = _fake_which(
                {
                    "quint": "/bin/quint",
                    "java": "/bin/java",
                    "apalache-mc": str(apalache_dir / "bin" / "apalache-mc"),
                }
            )

            # 1. Registry error
            err_reg = io.StringIO()
            with redirect_stderr(err_reg):
                self.assertEqual(
                    check_formal_verify.main([], root_dir=root, suites=(), which=which),
                    1,
                )
            self.assertIn("Unregistered Quint specification", err_reg.getvalue())

            # 2. Safety failure
            err_safety = io.StringIO()
            with redirect_stderr(err_safety):
                self.assertEqual(
                    check_formal_verify.main(
                        [],
                        root_dir=root,
                        suites=_make_fake_suite(),
                        runner=lambda cmd, **_kw: subprocess.CompletedProcess(cmd, 1, stdout="boom", stderr="err"),
                        which=which,
                    ),
                    1,
                )
            self.assertIn("quint verify failed", err_safety.getvalue())

            # 3. Buggy case unexpectedly passes
            err_pass = io.StringIO()
            with redirect_stderr(err_pass):
                self.assertEqual(
                    check_formal_verify.main(
                        [],
                        root_dir=root,
                        suites=_make_fake_suite(),
                        runner=lambda cmd, **_kw: _ok_result(cmd),
                        which=which,
                    ),
                    1,
                )
            self.assertIn("unexpectedly passed", err_pass.getvalue())

            # 4. Buggy case crashes without violation marker
            err_crash = io.StringIO()
            with redirect_stderr(err_crash):
                self.assertEqual(
                    check_formal_verify.main(
                        [],
                        root_dir=root,
                        suites=_make_fake_suite(),
                        runner=lambda cmd, **_kw: (
                            subprocess.CompletedProcess(cmd, 1, stdout="crash", stderr="oops")
                            if "--main=DemoBuggy" in cmd
                            else _ok_result(cmd)
                        ),
                        which=which,
                    ),
                    1,
                )
            self.assertIn("without expected InvA TLC violation", err_crash.getvalue())


class RepositoryContractTests(unittest.TestCase):
    def test_missing_suites_config_fails_when_suites_not_provided(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, apalache_dir = _create_fake_layout(root)
            err = io.StringIO()
            with redirect_stderr(err):
                code = check_formal_verify.main(
                    ["--quint", "/bin/quint", "--apalache-dir", str(apalache_dir)],
                    root_dir=root,
                    which=_fake_which({"java": "/bin/java"}),
                )
        self.assertEqual(code, 1)
        self.assertIn("Formal suites config not found", err.getvalue())

    def test_verify_suites_cover_same_specs_as_check_formal(self) -> None:
        formal_specs = {suite.rel_path for suite in check_formal.load_spec_suites(REPO_ROOT)}
        verify_specs = {suite.rel_path for suite in check_formal_verify.load_verify_suites(REPO_ROOT)}
        self.assertEqual(verify_specs, formal_specs)

    def test_default_apalache_version_matches_mise_toml(self) -> None:
        with (REPO_ROOT / "mise.toml").open("rb") as fh:
            config = tomllib.load(fh)
        task = config["tasks"]["check:formal-verify"]
        apalache_spec = task["tools"]["github:apalache-mc/apalache"]
        self.assertEqual(check_formal_verify.DEFAULT_APALACHE_VERSION, apalache_spec["version"])

    def test_repo_registry_is_valid(self) -> None:
        verify_suites = check_formal_verify.load_verify_suites(REPO_ROOT)
        errors = check_formal_verify.validate_spec_registry(REPO_ROOT, verify_suites)
        self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
