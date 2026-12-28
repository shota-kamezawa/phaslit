from __future__ import annotations

import io
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

verify_traces = load_task_module("verify_formal_traces", "test/formal-traces.py")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent


def _make_fake_target(
    name: str = "Demo",
    spec_rel_path: str = "specs/quint/Demo.qnt",
    invariants: tuple[str, ...] = ("InvA",),
) -> tuple[object, ...]:
    return (
        verify_traces.TraceSpecTarget(
            name=name,
            spec_rel_path=spec_rel_path,
            main_module=name,
            invariants=invariants,
            swift_test_filter="DemoITFReplayTests",
        ),
    )


def _create_spec_file(root: Path, rel_path: str = "specs/quint/Demo.qnt") -> Path:
    path = root / rel_path
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("module Demo {}\n", encoding="utf-8")
    return path


def _write_fake_trace_from_cmd(cmd: list[str], count: int) -> None:
    out_itf = next(arg.split("=", 1)[1] for arg in cmd if arg.startswith("--out-itf="))
    target_dir = Path(out_itf).parent
    target_dir.mkdir(parents=True, exist_ok=True)
    prefix = "test" if cmd[1] == "test" else "run"
    for idx in range(count):
        (target_dir / f"{prefix}_{idx}.itf.json").write_text("{}", encoding="utf-8")


class OptionsFromEnvTests(unittest.TestCase):
    def test_defaults(self) -> None:
        opts = verify_traces.options_from_env({})
        self.assertIsNone(opts.quint_path)
        self.assertEqual(opts.seed, verify_traces.DEFAULT_SEED)
        self.assertEqual(opts.n_traces, verify_traces.DEFAULT_N_TRACES)
        self.assertEqual(opts.resolved_max_samples, verify_traces.MIN_DEFAULT_MAX_SAMPLES)
        self.assertEqual(opts.max_steps, verify_traces.DEFAULT_MAX_STEPS)
        self.assertIsNone(opts.traces_dir)
        self.assertFalse(opts.generate_only)
        self.assertFalse(opts.replay_only)
        self.assertEqual(opts.replay_iterations, verify_traces.DEFAULT_REPLAY_ITERATIONS)
        self.assertFalse(opts.skip_build)

    def test_reads_all_options(self) -> None:
        opts1 = verify_traces.options_from_env(
            {
                "usage_quint": "/bin/quint",
                "usage_seed": "0x42",
                "usage_n_traces": "5",
                "usage_max_samples": "20",
                "usage_max_steps": "12",
                "usage_traces_dir": "/path/to/itf",
                "usage_generate_only": "true",
            }
        )
        self.assertEqual(opts1.quint_path, "/bin/quint")
        self.assertEqual(opts1.seed, "0x42")
        self.assertEqual(opts1.n_traces, 5)
        self.assertEqual(opts1.resolved_max_samples, 20)
        self.assertEqual(opts1.max_steps, 12)
        self.assertEqual(opts1.traces_dir, Path("/path/to/itf"))
        self.assertTrue(opts1.generate_only)
        self.assertFalse(opts1.replay_only)

        opts2 = verify_traces.options_from_env(
            {
                "usage_quint": "/opt/quint",
                "usage_seed": "0x7",
                "usage_n_traces": "120",
                "usage_max_steps": "30",
                "usage_traces_dir": "/path/to/out",
                "usage_replay_only": "true",
                "usage_replay_iterations": "4",
                "usage_skip_build": "true",
            }
        )
        self.assertEqual(opts2.quint_path, "/opt/quint")
        self.assertEqual(opts2.seed, "0x7")
        self.assertEqual(opts2.n_traces, 120)
        self.assertEqual(opts2.resolved_max_samples, 120)
        self.assertEqual(opts2.max_steps, 30)
        self.assertEqual(opts2.traces_dir, Path("/path/to/out"))
        self.assertFalse(opts2.generate_only)
        self.assertTrue(opts2.replay_only)
        self.assertEqual(opts2.replay_iterations, 4)
        self.assertTrue(opts2.skip_build)

        opts3 = verify_traces.options_from_env({"usage_skip_build": "true", "usage_replay_iterations": "3"})
        self.assertFalse(opts3.generate_only)
        self.assertFalse(opts3.replay_only)
        self.assertEqual(opts3.replay_iterations, 3)
        self.assertTrue(opts3.skip_build)

    def test_invalid_arguments_exit_two(self) -> None:
        invalid_envs: list[dict[str, str]] = [
            {"usage_n_traces": "0"},
            {"usage_n_traces": "abc"},
            {"usage_max_samples": "-1"},
            {"usage_max_steps": "0"},
            {"usage_traces_dir": "   "},
            {"usage_generate_only": "true"},
            {"usage_replay_only": "true"},
            {"usage_generate_only": "true", "usage_replay_only": "true", "usage_traces_dir": "/path/to/itf"},
            {"usage_traces_dir": "/path/to/itf", "usage_generate_only": "true", "usage_skip_build": "true"},
            {"usage_traces_dir": "/path/to/itf", "usage_generate_only": "true", "usage_replay_iterations": "2"},
            {"usage_replay_iterations": "0"},
            {"usage_replay_iterations": "abc"},
            {"usage_n_traces": "10", "usage_max_samples": "5"},
        ]
        for env in invalid_envs:
            with self.subTest(env=env):
                err = io.StringIO()
                with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
                    verify_traces.options_from_env(env)
                self.assertEqual(ctx.exception.code, 2)


class ValidationTests(unittest.TestCase):
    def test_missing_or_empty_quint_binary_fails(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            code = verify_traces.main(environ={}, which=lambda _name: None)
        self.assertEqual(code, 1)
        self.assertIn("not found in PATH", err.getvalue())

        err2 = io.StringIO()
        with redirect_stderr(err2):
            code2 = verify_traces.main(environ={"usage_quint": "   "})
        self.assertEqual(code2, 1)
        self.assertIn("must not be empty", err2.getvalue())

    def test_validate_targets_catches_empty_missing_and_no_invariants(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertIn("No trace verification targets", verify_traces.validate_targets(root, ())[0])
            errors = verify_traces.validate_targets(root, _make_fake_target(invariants=()))
            self.assertTrue(any("not found" in msg for msg in errors))
            self.assertTrue(any("no invariants" in msg for msg in errors))

            err = io.StringIO()
            with redirect_stderr(err):
                code = verify_traces.main(
                    environ={"usage_quint": "/fake/quint"},
                    root_dir=root,
                    targets=_make_fake_target(invariants=()),
                )
            self.assertEqual(code, 1)
            self.assertIn("not found", err.getvalue())


class RunnerFlowTests(unittest.TestCase):
    def test_generate_and_replay_success_uses_temp_dir_and_passes_env(self) -> None:
        recorded: list[tuple[list[str], dict[str, str] | None]] = []

        def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            if cmd[:2] == ["xcrun", "--find"]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
            env = kwargs.get("env")
            recorded.append((cmd, env if isinstance(env, dict) else None))
            if cmd[0] == "/usr/bin/quint":
                if cmd[1] == "test":
                    _write_fake_trace_from_cmd(cmd, 1)
                    return subprocess.CompletedProcess(cmd, 0, stdout="  2 passing (5ms)\n", stderr="")
                _write_fake_trace_from_cmd(cmd, 3)
                return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found (10ms).\n", stderr="")
            return subprocess.CompletedProcess(cmd, 0, stdout="ok", stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root)
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={
                        "PATH": "/usr/bin",
                        "usage_n_traces": "3",
                        "usage_max_samples": "10",
                        "usage_max_steps": "8",
                        "usage_seed": "0x123",
                    },
                    runner=fake_runner,
                    which=lambda _name: "/usr/bin/quint",
                )

        self.assertEqual(code, 0, msg=err.getvalue())
        self.assertIn("mode: generate+replay, targets: 1, traces: 4, iterations: 1, seed: 0x123", out.getvalue())
        self.assertEqual(len(recorded), 3)
        self.assertIn("--backend=typescript", recorded[0][0])
        self.assertIn("--mbt", recorded[1][0])
        self.assertIn("--n-traces=3", recorded[1][0])
        replay_cmd, replay_env = recorded[2]
        self.assertIn("DemoITFReplayTests", replay_cmd)
        assert replay_env is not None
        self.assertNotIn("--skip-build", replay_cmd)
        self.assertNotIn("LLVM_PROFILE_FILE", replay_env)
        self.assertEqual(replay_env[verify_traces.EXPECT_FULL_COVERAGE_ENV], "1")
        self.assertTrue(replay_env[verify_traces.EXTERNAL_DIR_ENV].endswith("/Demo"))
        self.assertFalse(Path(replay_env[verify_traces.EXTERNAL_DIR_ENV]).exists())

    def test_skip_build_forwards_flag_and_sets_default_llvm_profile_file(self) -> None:
        recorded: list[tuple[list[str], dict[str, str]]] = []

        def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            if cmd[:2] == ["xcrun", "--find"]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
            if cmd[0] == "/usr/bin/quint":
                if cmd[1] == "test":
                    _write_fake_trace_from_cmd(cmd, 1)
                    return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing (5ms)\n", stderr="")
                _write_fake_trace_from_cmd(cmd, 1)
                return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found (10ms).\n", stderr="")
            env = kwargs["env"]
            assert isinstance(env, dict)
            recorded.append((cmd, env))
            return subprocess.CompletedProcess(cmd, 0, stdout="ok", stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root)
            out = io.StringIO()
            with redirect_stdout(out):
                code = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={"PATH": "/usr/bin", "usage_n_traces": "1", "usage_skip_build": "true"},
                    runner=fake_runner,
                    which=lambda _name: "/usr/bin/quint",
                )
            self.assertEqual(code, 0)
            replay_cmd, replay_env = recorded[-1]
            self.assertEqual(replay_cmd[-3:], ["--skip-build", "--filter", "DemoITFReplayTests"])
            self.assertEqual(replay_env["LLVM_PROFILE_FILE"], os.devnull)

            # Existing LLVM_PROFILE_FILE should be preserved when reusing built binaries.
            traces_dir = root / "traces"
            traces_dir.mkdir()
            (traces_dir / "single.itf.json").write_text("{}", encoding="utf-8")
            with redirect_stdout(io.StringIO()):
                replay_code = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={
                        "PATH": "/usr/bin",
                        "LLVM_PROFILE_FILE": "/custom/profile.profraw",
                        "usage_traces_dir": str(traces_dir),
                        "usage_replay_only": "true",
                        "usage_skip_build": "true",
                    },
                    runner=fake_runner,
                )
            self.assertEqual(replay_code, 0)
            custom_cmd, custom_env = recorded[-1]
            self.assertEqual(custom_cmd[-3:], ["--skip-build", "--filter", "DemoITFReplayTests"])
            self.assertEqual(custom_env["LLVM_PROFILE_FILE"], "/custom/profile.profraw")

    def test_generate_only_clears_stale_traces_and_replay_only_supports_nested_and_flat_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            traces_dir = root / "traces"
            nested_dir = traces_dir / "Demo"
            nested_dir.mkdir(parents=True)
            stale = nested_dir / "stale.itf.json"
            stale.write_text("{}", encoding="utf-8")
            _create_spec_file(root)

            def fake_gen_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[1] == "test":
                    _write_fake_trace_from_cmd(cmd, 1)
                    return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing (3ms)\n", stderr="")
                _write_fake_trace_from_cmd(cmd, 2)
                return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found\n", stderr="")

            out = io.StringIO()
            with redirect_stdout(out):
                gen_code = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={
                        "usage_quint": "/fake/quint",
                        "usage_n_traces": "2",
                        "usage_traces_dir": str(traces_dir),
                        "usage_generate_only": "true",
                    },
                    runner=fake_gen_runner,
                )
            self.assertEqual(gen_code, 0)
            self.assertFalse(stale.exists())
            self.assertIn("mode: generate-only, targets: 1, traces: 3", out.getvalue())

            seen_dirs: list[str] = []
            seen_cov_flags: list[str | None] = []

            def fake_replay_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["xcrun", "--find"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                env = kwargs["env"]
                assert isinstance(env, dict)
                seen_dirs.append(env[verify_traces.EXTERNAL_DIR_ENV])
                seen_cov_flags.append(env.get(verify_traces.EXPECT_FULL_COVERAGE_ENV))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            out_nested = io.StringIO()
            with redirect_stdout(out_nested):
                replay_nested = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={
                        verify_traces.EXPECT_FULL_COVERAGE_ENV: "1",
                        "usage_traces_dir": str(traces_dir),
                        "usage_replay_only": "true",
                    },
                    runner=fake_replay_runner,
                )
            self.assertEqual(replay_nested, 0)
            self.assertEqual(seen_dirs[-1], str(nested_dir))
            self.assertIsNone(seen_cov_flags[-1])

            flat_dir = root / "flat"
            flat_dir.mkdir()
            (flat_dir / "single.itf.json").write_text("{}", encoding="utf-8")
            out_flat = io.StringIO()
            with redirect_stdout(out_flat):
                replay_flat = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={"usage_traces_dir": str(flat_dir), "usage_replay_only": "true"},
                    runner=fake_replay_runner,
                )
            self.assertEqual(replay_flat, 0)
            self.assertEqual(seen_dirs[-1], str(flat_dir))

    def test_failure_paths_report_clear_errors(self) -> None:
        scenarios: list[tuple[str, str]] = [
            ("test_nonzero", "quint test failed"),
            ("test_zero_passing", "zero passing tests"),
            ("run_nonzero", "quint run failed"),
            ("too_few_traces", "Expected at least 3 ITF traces"),
            ("replay_nonzero", "Swift ITF replay failed"),
        ]
        for label, expected_msg in scenarios:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _create_spec_file(root)

                def fake_runner(
                    cmd: list[str],
                    _label: str = label,
                    **_kwargs: object,
                ) -> subprocess.CompletedProcess[str]:
                    if cmd[:2] == ["xcrun", "--find"]:
                        return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
                    if cmd[0] == "/fake/quint":
                        if cmd[1] == "test":
                            if _label == "test_nonzero":
                                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="boom")
                            if _label == "test_zero_passing":
                                return subprocess.CompletedProcess(cmd, 0, stdout="  0 passing\n", stderr="")
                            _write_fake_trace_from_cmd(cmd, 1)
                            return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing\n", stderr="")
                        if _label == "run_nonzero":
                            return subprocess.CompletedProcess(cmd, 1, stdout="[violation]", stderr="err")
                        _write_fake_trace_from_cmd(cmd, 1 if _label == "too_few_traces" else 2)
                        return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found\n", stderr="")
                    return subprocess.CompletedProcess(
                        cmd, 1 if _label == "replay_nonzero" else 0, stdout="", stderr=""
                    )

                err = io.StringIO()
                with redirect_stderr(err):
                    code = verify_traces.main(
                        root_dir=root,
                        targets=_make_fake_target(),
                        environ={"usage_quint": "/fake/quint", "usage_n_traces": "2"},
                        runner=fake_runner,
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())

    def test_replay_iterations_generates_once_and_batches_in_single_swift_test_call(self) -> None:
        quint_calls: list[list[str]] = []
        replay_calls: list[tuple[list[str], dict[str, str]]] = []

        def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            if cmd[:2] == ["xcrun", "--find"]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
            if cmd[0] == "/usr/bin/quint":
                quint_calls.append(cmd)
                if cmd[1] == "test":
                    _write_fake_trace_from_cmd(cmd, 1)
                    return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing (5ms)\n", stderr="")
                _write_fake_trace_from_cmd(cmd, 2)
                return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found (10ms).\n", stderr="")
            env = kwargs["env"]
            assert isinstance(env, dict)
            replay_calls.append((cmd, env))
            return subprocess.CompletedProcess(cmd, 0, stdout="ok", stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root)
            out = io.StringIO()
            with redirect_stdout(out):
                code = verify_traces.main(
                    root_dir=root,
                    targets=_make_fake_target(),
                    environ={"PATH": "/usr/bin", "usage_n_traces": "2", "usage_replay_iterations": "3"},
                    runner=fake_runner,
                    which=lambda _name: "/usr/bin/quint",
                )

        self.assertEqual(code, 0)
        self.assertEqual(len(quint_calls), 2)
        self.assertEqual(len(replay_calls), 1)
        replay_cmd, replay_env = replay_calls[0]
        self.assertNotIn("--skip-build", replay_cmd)
        self.assertEqual(replay_env[verify_traces.REPLAY_ITERATIONS_ENV], "3")
        self.assertIn("mode: generate+replay, targets: 1, traces: 3, iterations: 3", out.getvalue())

    def test_multi_target_parallel_generation_combined_replay_and_flat_fallback(self) -> None:
        targets = (
            verify_traces.TraceSpecTarget(
                name="Alpha",
                spec_rel_path="specs/quint/Alpha.qnt",
                main_module="Alpha",
                invariants=("InvA",),
                swift_test_filter="AlphaITFReplayTests",
            ),
            verify_traces.TraceSpecTarget(
                name="Beta",
                spec_rel_path="specs/quint/Beta.qnt",
                main_module="Beta",
                invariants=("InvB",),
                swift_test_filter="BetaITFReplayTests",
            ),
        )
        replay_calls: list[tuple[list[str], dict[str, str]]] = []

        def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            if cmd[:2] == ["xcrun", "--find"]:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
            if cmd[0] == "/usr/bin/quint":
                if cmd[1] == "test":
                    _write_fake_trace_from_cmd(cmd, 1)
                    return subprocess.CompletedProcess(cmd, 0, stdout="  1 passing (5ms)\n", stderr="")
                _write_fake_trace_from_cmd(cmd, 2)
                return subprocess.CompletedProcess(cmd, 0, stdout="[ok] No violation found (10ms).\n", stderr="")
            env = kwargs["env"]
            assert isinstance(env, dict)
            replay_calls.append((cmd, env))
            return subprocess.CompletedProcess(cmd, 0, stdout="ok", stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _create_spec_file(root, "specs/quint/Alpha.qnt")
            _create_spec_file(root, "specs/quint/Beta.qnt")
            traces_dir = root / "traces"

            out = io.StringIO()
            with redirect_stdout(out):
                code = verify_traces.main(
                    root_dir=root,
                    targets=targets,
                    environ={
                        "PATH": "/usr/bin",
                        "usage_n_traces": "2",
                        "usage_traces_dir": str(traces_dir),
                        "usage_replay_iterations": "5",
                        "usage_skip_build": "true",
                    },
                    runner=fake_runner,
                    which=lambda _name: "/usr/bin/quint",
                )
            self.assertEqual(code, 0)
            self.assertEqual(len(replay_calls), 1)
            batch_cmd, batch_env = replay_calls[0]
            self.assertEqual(batch_cmd[-3:], ["--skip-build", "--filter", "AlphaITFReplayTests|BetaITFReplayTests"])
            self.assertEqual(batch_env[verify_traces.EXTERNAL_DIR_ENV], str(traces_dir))
            self.assertEqual(batch_env[verify_traces.REPLAY_ITERATIONS_ENV], "5")
            self.assertEqual(batch_env[verify_traces.EXPECT_FULL_COVERAGE_ENV], "1")
            self.assertIn("targets: 2, traces: 6, iterations: 5", out.getvalue())

            # Multi-target replay_only with flat directory falls back to per-target calls.
            flat_dir = root / "flat_multi"
            flat_dir.mkdir()
            (flat_dir / "trace_0.itf.json").write_text("{}", encoding="utf-8")
            replay_calls.clear()
            with redirect_stdout(io.StringIO()):
                flat_code = verify_traces.main(
                    root_dir=root,
                    targets=targets,
                    environ={
                        "PATH": "/usr/bin",
                        "usage_traces_dir": str(flat_dir),
                        "usage_replay_only": "true",
                        "usage_replay_iterations": "2",
                    },
                    runner=fake_runner,
                )
            self.assertEqual(flat_code, 0)
            self.assertEqual(len(replay_calls), 2)
            self.assertNotIn("--skip-build", replay_calls[0][0])
            self.assertIn("--skip-build", replay_calls[1][0])
            self.assertEqual(replay_calls[0][1][verify_traces.REPLAY_ITERATIONS_ENV], "2")
            self.assertEqual(replay_calls[1][1][verify_traces.REPLAY_ITERATIONS_ENV], "2")

    def test_replay_only_empty_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            empty_dir = Path(tmp) / "empty"
            empty_dir.mkdir()
            err = io.StringIO()
            with redirect_stderr(err):
                code = verify_traces.main(
                    environ={"usage_traces_dir": str(empty_dir), "usage_replay_only": "true"},
                    targets=_make_fake_target(),
                )
            self.assertEqual(code, 1)
            self.assertIn("No *.itf.json trace files found", err.getvalue())

    def test_missing_suites_config_fails_when_targets_not_provided(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = verify_traces.main(environ={"usage_quint": "/fake/quint"}, root_dir=Path(tmp))
        self.assertEqual(code, 1)
        self.assertIn("Formal suites config not found", err.getvalue())

    def test_real_repository_generate_only_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            traces_dir = Path(tmp)
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = verify_traces.main(
                    environ={
                        "usage_n_traces": "5",
                        "usage_max_samples": "25",
                        "usage_max_steps": "15",
                        "usage_traces_dir": str(traces_dir),
                        "usage_generate_only": "true",
                    },
                    root_dir=REPO_ROOT,
                )
            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertIn("mode: generate-only", out.getvalue())
            self.assertIn("targets: 3", out.getvalue())
            for target_name in ("LivePipelineSwapBox", "AudioInputCoordinator", "LiveHandoffMute"):
                generated = list((traces_dir / target_name).glob("*.itf.json"))
                self.assertGreaterEqual(len(generated), 6, msg=f"Missing generated traces for {target_name}")


if __name__ == "__main__":
    unittest.main()
