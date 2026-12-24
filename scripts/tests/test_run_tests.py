from __future__ import annotations

import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

from _loader import load_script_module

run_tests = load_script_module("run_tests", "run-tests.py")


class FindSwiftcTests(unittest.TestCase):
    def test_prefers_xcrun_when_available(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            self.assertEqual(cmd, ["xcrun", "--find", "swiftc"])
            return subprocess.CompletedProcess(cmd, 0, stdout="/usr/bin/swiftc\n", stderr="")

        result = run_tests.find_swiftc(
            which=lambda name: "/usr/bin/xcrun" if name == "xcrun" else "/alt/swiftc",
            runner=fake_runner,
        )
        self.assertEqual(result, Path("/usr/bin/swiftc"))

    def test_falls_back_to_which_swiftc_when_xcrun_fails(self) -> None:
        def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="not found")

        result = run_tests.find_swiftc(
            which=lambda name: "/usr/bin/xcrun" if name == "xcrun" else "/opt/swift/bin/swiftc",
            runner=fake_runner,
        )
        self.assertEqual(result, Path("/opt/swift/bin/swiftc"))

    def test_returns_none_when_neither_exists(self) -> None:
        result = run_tests.find_swiftc(which=lambda _name: None)
        self.assertIsNone(result)


class BuildSwiftTestCommandTests(unittest.TestCase):
    def test_external_plugin_path_when_plugin_server_is_executable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            toolchain_usr = (Path(tmp) / "toolchain" / "usr").resolve()
            swiftc = toolchain_usr / "bin" / "swiftc"
            plugin_dir = toolchain_usr / "lib" / "swift" / "host" / "plugins" / "testing"
            plugin_server = toolchain_usr / "bin" / "swift-plugin-server"
            swiftc.parent.mkdir(parents=True)
            plugin_dir.mkdir(parents=True)
            swiftc.write_text("", encoding="utf-8")
            plugin_server.write_text("", encoding="utf-8")
            plugin_server.chmod(plugin_server.stat().st_mode | stat.S_IXUSR)

            cmd = run_tests.build_swift_test_command(
                root,
                ["--filter", "PhaslitDSPTests"],
                swiftc_path=swiftc,
            )

        self.assertEqual(
            cmd,
            [
                "swift",
                "test",
                "--package-path",
                str(root),
                "-Xswiftc",
                "-external-plugin-path",
                "-Xswiftc",
                f"{plugin_dir}#{plugin_server}",
                "--filter",
                "PhaslitDSPTests",
            ],
        )

    def test_plugin_path_when_plugin_server_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            toolchain_usr = (Path(tmp) / "toolchain" / "usr").resolve()
            swiftc = toolchain_usr / "bin" / "swiftc"
            plugin_dir = toolchain_usr / "lib" / "swift" / "host" / "plugins" / "testing"
            swiftc.parent.mkdir(parents=True)
            plugin_dir.mkdir(parents=True)
            swiftc.write_text("", encoding="utf-8")

            cmd = run_tests.build_swift_test_command(root, swiftc_path=swiftc)

        self.assertEqual(
            cmd,
            [
                "swift",
                "test",
                "--package-path",
                str(root),
                "-Xswiftc",
                "-plugin-path",
                "-Xswiftc",
                str(plugin_dir),
            ],
        )

    def test_omits_plugin_flags_when_plugin_dir_absent_or_no_swiftc(self) -> None:
        root = Path("/work/repo")
        self.assertEqual(
            run_tests.build_swift_test_command(root, ["--parallel"], swiftc_path=None),
            ["swift", "test", "--package-path", str(root), "--parallel"],
        )

    def test_sanitizer_asan_adds_scratch_path_and_asan_ubsan_flags(self) -> None:
        root = Path("/work/repo")
        cmd = run_tests.build_swift_test_command(
            root,
            ["--filter", "PhaslitDSPTests"],
            swiftc_path=None,
            sanitizer="asan",
        )
        self.assertEqual(
            cmd,
            [
                "swift",
                "test",
                "--package-path",
                str(root),
                "--scratch-path",
                str(root / ".build" / "sanitizers" / "asan"),
                "--sanitize=address",
                "-Xcc",
                "-fsanitize=undefined",
                "-Xcc",
                "-fno-sanitize-recover=undefined",
                "--filter",
                "PhaslitDSPTests",
            ],
        )

    def test_sanitizer_tsan_respects_explicit_scratch_path(self) -> None:
        root = Path("/work/repo")
        cmd = run_tests.build_swift_test_command(
            root,
            ["--scratch-path", "/custom/tsan"],
            swiftc_path=None,
            sanitizer="tsan",
        )
        self.assertEqual(
            cmd,
            [
                "swift",
                "test",
                "--package-path",
                str(root),
                "--sanitize=thread",
                "--scratch-path",
                "/custom/tsan",
            ],
        )

    def test_sanitizer_tsan_respects_equals_scratch_path(self) -> None:
        root = Path("/work/repo")
        cmd = run_tests.build_swift_test_command(
            root,
            ["--scratch-path=/custom/tsan"],
            swiftc_path=None,
            sanitizer="tsan",
        )
        self.assertEqual(
            cmd,
            [
                "swift",
                "test",
                "--package-path",
                str(root),
                "--sanitize=thread",
                "--scratch-path=/custom/tsan",
            ],
        )


class ParseArgsTests(unittest.TestCase):
    def test_parses_sanitizer_flag_and_preserves_extra_args(self) -> None:
        self.assertEqual(
            run_tests.parse_args(["--sanitizer", "asan", "--filter", "DSP"]),
            ("asan", ["--filter", "DSP"]),
        )
        self.assertEqual(
            run_tests.parse_args(["--filter", "HAL", "--sanitizer=tsan"]),
            ("tsan", ["--filter", "HAL"]),
        )

    def test_passes_everything_after_double_dash_verbatim(self) -> None:
        self.assertEqual(
            run_tests.parse_args(["--", "--sanitizer", "unknown"]),
            (None, ["--sanitizer", "unknown"]),
        )

    def test_rejects_missing_or_unsupported_sanitizer(self) -> None:
        with self.assertRaises(ValueError):
            run_tests.parse_args(["--sanitizer"])
        with self.assertRaises(ValueError):
            run_tests.parse_args(["--sanitizer", "msan"])
        with self.assertRaises(ValueError):
            run_tests.parse_args(["--sanitizer=unknown"])


class BuildSanitizerEnvTests(unittest.TestCase):
    def test_returns_none_without_sanitizer(self) -> None:
        self.assertIsNone(run_tests.build_sanitizer_env(None, base_env={"FOO": "1"}))

    def test_sets_default_halt_on_error_and_merges_existing_options(self) -> None:
        asan_env = run_tests.build_sanitizer_env("asan", base_env={"FOO": "bar"})
        self.assertEqual(asan_env, {"FOO": "bar", "ASAN_OPTIONS": "halt_on_error=1"})

        tsan_env = run_tests.build_sanitizer_env(
            "tsan",
            base_env={"TSAN_OPTIONS": "halt_on_error=0:second_deadlock_stack=1"},
        )
        self.assertEqual(
            tsan_env,
            {"TSAN_OPTIONS": "halt_on_error=1:halt_on_error=0:second_deadlock_stack=1"},
        )


class MainTests(unittest.TestCase):
    def test_main_executes_command_and_propagates_returncode(self) -> None:
        recorded: list[tuple[list[str], dict[str, object]]] = []

        def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append((cmd, kwargs))
            return subprocess.CompletedProcess(cmd, 42)

        code = run_tests.main(
            ["--verbose"],
            root_dir=Path("/work/project"),
            which=lambda _name: None,
            runner=fake_runner,
        )
        self.assertEqual(code, 42)
        self.assertEqual(
            recorded,
            [(["swift", "test", "--package-path", "/work/project", "--verbose"], {})],
        )

    def test_main_forwards_sanitizer_flags_and_env(self) -> None:
        recorded: list[tuple[list[str], dict[str, object]]] = []

        def fake_runner(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            recorded.append((cmd, kwargs))
            return subprocess.CompletedProcess(cmd, 0)

        code = run_tests.main(
            ["--sanitizer", "tsan", "--filter", "Swap"],
            root_dir=Path("/work/project"),
            environ={"PATH": "/usr/bin"},
            which=lambda _name: None,
            runner=fake_runner,
        )
        self.assertEqual(code, 0)
        self.assertEqual(
            recorded,
            [
                (
                    [
                        "swift",
                        "test",
                        "--package-path",
                        "/work/project",
                        "--scratch-path",
                        "/work/project/.build/sanitizers/tsan",
                        "--sanitize=thread",
                        "--filter",
                        "Swap",
                    ],
                    {"env": {"PATH": "/usr/bin", "TSAN_OPTIONS": "halt_on_error=1"}},
                )
            ],
        )

    def test_main_returns_2_for_invalid_sanitizer(self) -> None:
        def fail_runner(_cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            raise AssertionError("runner must not be called")

        code = run_tests.main(
            ["--sanitizer", "invalid"],
            root_dir=Path("/work/project"),
            which=lambda _name: None,
            runner=fail_runner,
        )
        self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main()
