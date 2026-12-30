from __future__ import annotations

import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_task_module

crs = load_task_module("check_realtime_safety", "check/realtime.py")


def _completed(
    args: list[str],
    *,
    returncode: int = 0,
    stdout: str = "",
    stderr: str = "",
) -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(args=args, returncode=returncode, stdout=stdout, stderr=stderr)


def _make_clean_disasm_and_demangle() -> tuple[str, dict[str, str]]:
    """Build a minimal valid ARM64 disassembly covering every required root spec."""
    demangle_map: dict[str, str] = {}
    lines: list[str] = [
        "/build/PhaslitApp:",
        "(__TEXT,__text) section",
    ]
    addr = 0x100001000

    # Pair each required root spec with a unique raw Mach-O symbol name.
    root_entries: list[tuple[str, str, list[str]]] = [
        (
            "_rt_passthrough",
            "closure #1 in PhaslitLiveCapture.passthroughIOProc",
            [
                "bl\t0x100090000 ; symbol stub for: _AudioUnitRender",
                "bl\t0x100090004 ; symbol stub for: _vDSP_fft_zript",
                "bl\t0x100090008 ; symbol stub for: _memcpy",
                "bl\t0x10009000c ; symbol stub for: _swift_getObjectType",
                "bl\t_coreaudio_ablist_init",
                "blr\tx8",
            ],
        ),
        (
            "_rt_pitch_cb",
            "closure #1 in PhaslitLiveCapture.pitchShiftRenderInputCallback",
            ["b.ne\t0x100001000"],
        ),
        (
            "_rt_au_render_closure",
            (
                "partial apply forwarder for closure #1 in "
                "PhaslitFilePlayback.SpatialIsolationAudioUnit.internalRenderBlock.getter"
            ),
            ["bl\t0x100090010 ; symbol stub for: _bzero"],
        ),
        (
            "_rt_input_monitor",
            "closure #1 in PhaslitInputMonitor.inputMonitorIOProc",
            ["cbz\tx0, 0x100001000"],
        ),
        (
            "_rt_router_pipeline",
            "static PhaslitLiveCapture.AudioBufferRouter.routeWithPipeline(input:)",
            ["tbz\tw8, #0x0, _rt_helper"],
        ),
        (
            "_rt_router_passthrough",
            "static PhaslitLiveCapture.AudioBufferRouter.routePassthrough(input:)",
            [],
        ),
        (
            "_rt_poll_swap",
            "static PhaslitLiveCapture.LivePipelineSwapBox.pollSwap(slot:)",
            [],
        ),
        (
            "_rt_declick_apply",
            "PhaslitLiveCapture.LivePipelineDeclickState.apply(left:)",
            ["bl\t0x100090014 ; symbol stub for: _cosf"],
        ),
        (
            "_rt_handoff_apply",
            "PhaslitLiveCapture.LiveHandoffMuteState.apply(left:)",
            ["bl\t0x100090014 ; symbol stub for: _cosf"],
        ),
        (
            "_rt_stft_process",
            "PhaslitDSP.StereoSTFTPipeline.process(inputLeft:)",
            [],
        ),
        (
            "_rt_stft_reset",
            "PhaslitDSP.StereoSTFTPipeline.reset()",
            [],
        ),
        (
            "_rt_pitch_process",
            "PhaslitLiveCapture.RealtimePitchShiftStage.process(inputLeft:)",
            ["bl\t0x100090018 ; symbol stub for: _AudioUnitSetParameter"],
        ),
        (
            "_rt_input_route",
            "static PhaslitInputMonitor.InputMonitorBufferRouter.route(input:)",
            [],
        ),
        (
            "_rt_iso_process",
            "PhaslitDSP.SpatialIsolationProcessor.processSpectrum(_:)",
            ["bl\t0x10009001c ; symbol stub for: _expf"],
        ),
        (
            "_rt_iso_reset",
            "PhaslitDSP.SpatialIsolationProcessor.reset()",
            [],
        ),
        (
            "_rt_passthrough_spec",
            "PhaslitDSP.PassthroughSpectralProcessor.processSpectrum(_:)",
            [],
        ),
        (
            "_rt_spec_analyze",
            "PhaslitDSP.SpatialSpectrumAnalyzer.analyze(_:)",
            [],
        ),
        (
            "_rt_spec_reset",
            "PhaslitDSP.SpatialSpectrumAnalyzer.reset()",
            [],
        ),
        (
            "_rt_spec_write",
            "PhaslitDSP.SpatialSpectrumBuffer.writeRealtime(_:)",
            [],
        ),
        (
            "_rt_clip_process",
            "PhaslitDSP.StereoClipProtector.process(left:)",
            [],
        ),
        (
            "_rt_helper",
            "PhaslitDSP.helperFunction()",
            [],
        ),
        (
            "_rt_au_getter",
            "PhaslitFilePlayback.SpatialIsolationAudioUnit.internalRenderBlock.getter",
            ["bl\t0x100090090 ; symbol stub for: _swift_allocObject"],
        ),
        (
            "_rt_stft_default_arg",
            "default argument 0 of PhaslitDSP.StereoSTFTPipeline.process(inputLeft:)",
            ["bl\t0x100090094 ; symbol stub for: _malloc"],
        ),
    ]

    for sym, dem, insts in root_entries:
        demangle_map[sym] = dem
        lines.append(f"{sym}:")
        for inst in insts:
            lines.append(f"{addr:016x}\t{inst}")
            addr += 4
        lines.append(f"{addr:016x}\tret")
        addr += 4

    demangle_map["_coreaudio_ablist_init"] = (
        "CoreAudio.UnsafeMutableAudioBufferListPointer.init(Swift.UnsafeMutablePointer<__C.AudioBufferList>)"
    )
    demangle_map["_AudioUnitRender"] = "AudioUnitRender"
    demangle_map["_AudioUnitSetParameter"] = "AudioUnitSetParameter"
    demangle_map["_vDSP_fft_zript"] = "vDSP_fft_zript"
    demangle_map["_memcpy"] = "memcpy"
    demangle_map["_bzero"] = "bzero"
    demangle_map["_cosf"] = "cosf"
    demangle_map["_expf"] = "expf"
    demangle_map["_swift_getObjectType"] = "swift_getObjectType"
    demangle_map["_swift_allocObject"] = "swift_allocObject"
    demangle_map["_malloc"] = "malloc"

    return "\n".join(lines) + "\n", demangle_map


class OptionsFromEnvTests(unittest.TestCase):
    def test_defaults_and_flags(self) -> None:
        # Given
        cases = (
            (
                "empty env uses release defaults",
                {},
                crs.CheckOptions(binary=None, configuration="release", no_build=False, verbose=False),
            ),
            (
                "explicit debug/no_build/scratch_path/verbose flags",
                {
                    "usage_binary": "/build/App",
                    "usage_configuration": "debug",
                    "usage_no_build": "true",
                    "usage_scratch_path": ".build/release",
                    "usage_verbose": "true",
                },
                crs.CheckOptions(
                    binary=Path("/build/App"),
                    configuration="debug",
                    no_build=True,
                    scratch_path=".build/release",
                    verbose=True,
                ),
            ),
            (
                "numeric verbose=1 with release binary",
                {
                    "usage_binary": "/build/App2",
                    "usage_configuration": "release",
                    "usage_verbose": "1",
                },
                crs.CheckOptions(binary=Path("/build/App2"), configuration="release", no_build=False, verbose=True),
            ),
        )

        for label, environ, expected in cases:
            with self.subTest(case=label):
                # When
                actual = crs.options_from_env(environ)

                # Then
                self.assertEqual(actual, expected)

    def test_invalid_configuration_exits_two(self) -> None:
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
            crs.options_from_env({"usage_configuration": "profile"})
        self.assertEqual(ctx.exception.code, 2)


class DisassemblyParserTests(unittest.TestCase):
    def test_parses_arm64_and_x86_64_branches_stubs_quotes_and_hex_targets(self) -> None:
        disasm = """\
/build/PhaslitApp:
(__TEXT,__text) section
_caller:
0000000100001000\tsub\tsp, sp, #0x20
0000000100001004\tbl\t0x100050000 ; symbol stub for: _malloc
0000000100001008\tbl\t"_objc_msgSend$setAlignment:"
000000010000100c\tb.ne\t0x100001014
0000000100001010\tcbz\tx0, 0x100002000
0000000100001014\tcallq\t_x86_helper
0000000100001018\tjmp\t*%rax
000000010000101c\tblr\tx8
0000000100001020\tbr\tx9
0000000100001024\tret
_callee:
0000000100002000\tret
-[Foo bar]:
0000000100003000\tcall\t0x100050010 ; symbol stub for: "_objc_msgSend$lock"
0000000100003004\tret
"""
        graph = crs.parse_otool_disassembly(disasm)
        self.assertIn("_caller", graph.call_graph)
        self.assertIn("_callee", graph.call_graph)
        self.assertIn("-[Foo bar]", graph.call_graph)
        self.assertEqual(graph.addr_to_symbol[0x100002000], "_callee")
        self.assertEqual(
            graph.call_graph["_caller"],
            {"_malloc", "_objc_msgSend$setAlignment:", "_callee", "_x86_helper"},
        )
        self.assertEqual(graph.call_graph["-[Foo bar]"], {"_objc_msgSend$lock"})

    def test_ignores_section_headers_and_empty_stubs_or_comments(self) -> None:
        disasm = """\
(__TEXT,__text) section
_func:
0000000100001000\tbl\t ; inline comment only
0000000100001004\tret
"""
        graph = crs.parse_otool_disassembly(disasm)
        self.assertEqual(graph.call_graph, {"_func": set()})

    def test_strips_only_one_leading_underscore(self) -> None:
        # Given
        cases = (
            ("single underscore", "_malloc", "malloc"),
            ("double underscore", "__Block_copy", "_Block_copy"),
            ("triple underscore", "___stack_chk_fail", "__stack_chk_fail"),
            ("no leading underscore", "malloc", "malloc"),
        )

        for label, raw, expected in cases:
            with self.subTest(case=label):
                # When
                actual = crs.strip_one_leading_underscore(raw)

                # Then
                self.assertEqual(actual, expected)


class ClassificationTests(unittest.TestCase):
    def test_forbidden_categories(self) -> None:
        cases = [
            ("_malloc", "allocation"),
            ("_swift_allocObject", "allocation"),
            ("_swift_slowAlloc", "allocation"),
            ("__Block_copy", "allocation"),
            ("_CFAllocatorCreate", "allocation"),
            ("_swift_retain", "arc"),
            ("_swift_release", "arc"),
            ("_swift_bridgeObjectRelease", "arc"),
            ("_objc_retainAutoreleasedReturnValue", "arc"),
            ("_CFRetain", "arc"),
            ("_objc_msgSend", "objc"),
            ("_objc_msgSend$lock", "objc"),
            ("_objc_sync_enter", "objc"),
            ("_os_unfair_lock_lock", "lock"),
            ("_pthread_mutex_lock", "lock"),
            ("_dispatch_async", "lock"),
            ("_swift_once", "lock"),
            ("_swift_task_alloc", "lock"),
            ("_printf", "io"),
            ("_NSLog", "io"),
            ("__os_log_impl", "io"),
            ("_vDSP_fft_zript", None),
            ("_AudioUnitRender", None),
            ("_swift_getObjectType", None),
        ]
        for sym, expected in cases:
            with self.subTest(symbol=sym):
                self.assertEqual(crs.classify_forbidden_symbol(sym), expected)

    def test_allowed_external_boundaries(self) -> None:
        # Given
        cases = (
            ("AudioUnitRender allowed", "_AudioUnitRender", "AudioUnitRender", True),
            ("vDSP_vmul allowed", "_vDSP_vmul", "vDSP_vmul", True),
            ("memcpy allowed", "_memcpy", "memcpy", True),
            ("__exp10f allowed", "___exp10f", "__exp10f", True),
            ("__stack_chk_fail allowed", "___stack_chk_fail", "__stack_chk_fail", True),
            ("swift_getObjectType allowed", "_swift_getObjectType", "swift_getObjectType", True),
            (
                "CoreAudio buffer pointer getter allowed",
                "_$s9CoreAudio...",
                "CoreAudio.UnsafeMutableAudioBufferListPointer.count.getter : Swift.Int",
                True,
            ),
            ("unknown C function rejected", "_some_unknown_c_fn", "some_unknown_c_fn", False),
        )

        for label, raw, demangled, expected in cases:
            with self.subTest(case=label):
                # When
                actual = crs.is_allowed_external_symbol(raw, demangled)

                # Then
                self.assertEqual(actual, expected)


class CallGraphAnalysisTests(unittest.TestCase):
    def test_clean_graph_passes_and_excludes_getter_and_default_arg(self) -> None:
        disasm, dem_map = _make_clean_disasm_and_demangle()
        graph = crs.parse_otool_disassembly(disasm)
        result = crs.analyze_call_graph(graph, dem_map)

        self.assertEqual(result.missing_roots, ())
        self.assertEqual(result.violations, ())
        self.assertEqual(len(result.resolved_roots), len(crs.REQUIRED_ROOT_SPECS))

        resolved_syms = {r.symbol for r in result.resolved_roots}
        self.assertIn("_rt_au_render_closure", resolved_syms)
        self.assertNotIn("_rt_au_getter", resolved_syms)
        self.assertNotIn("_rt_stft_default_arg", resolved_syms)

        out_lines, err_lines = crs.format_report(result, verbose=True)
        self.assertEqual(err_lines, [])
        joined_out = "\n".join(out_lines)
        self.assertIn("OK: real-time safety checks passed", joined_out)
        self.assertIn("allowed external: AudioUnitRender", joined_out)

    def test_detects_transitive_forbidden_symbols_and_reports_shortest_path(self) -> None:
        disasm = """\
_root:
0000000100001000\tbl\t_mid
0000000100001004\tret
_mid:
0000000100001100\tbl\t_leaf_lock
0000000100001104\tbl\t_leaf_arc
0000000100001108\tbl\t_leaf_alloc
000000010000110c\tbl\t_leaf_objc
0000000100001110\tbl\t_leaf_io
0000000100001114\tbl\t_unknown_ext
0000000100001118\tret
_leaf_lock:
0000000100001200\tbl\t0x100050000 ; symbol stub for: _swift_once
_leaf_arc:
0000000100001210\tbl\t0x100050004 ; symbol stub for: _swift_retain
_leaf_alloc:
0000000100001220\tbl\t0x100050008 ; symbol stub for: _malloc
_leaf_objc:
0000000100001230\tbl\t0x10005000c ; symbol stub for: "_objc_msgSend$lock"
_leaf_io:
0000000100001240\tbl\t0x100050010 ; symbol stub for: _printf
"""
        graph = crs.parse_otool_disassembly(disasm)
        dem_map = {
            "_root": "Phaslit.root()",
            "_mid": "Phaslit.mid()",
            "_leaf_lock": "Phaslit.leafLock()",
            "_leaf_arc": "Phaslit.leafArc()",
            "_leaf_alloc": "Phaslit.leafAlloc()",
            "_leaf_objc": "Phaslit.leafObjc()",
            "_leaf_io": "Phaslit.leafIo()",
            "_swift_once": "swift_once",
            "_swift_retain": "swift_retain",
            "_malloc": "malloc",
            "_objc_msgSend$lock": "objc_msgSend$lock",
            "_printf": "printf",
            "_unknown_ext": "mysteryExternal()",
        }
        specs = (crs.RootSpec(name="testRoot", required_substrings=("Phaslit.root()",)),)
        result = crs.analyze_call_graph(graph, dem_map, specs)
        categories = {v.category for v in result.violations}
        self.assertEqual(categories, {"lock", "arc", "allocation", "objc", "io", "unallowed_external"})

        _, err_lines = crs.format_report(result, verbose=False)
        err_text = "\n".join(err_lines)
        self.assertIn("Phaslit.root() -> Phaslit.mid() -> Phaslit.leafLock() -> swift_once", err_text)
        self.assertIn("[unallowed_external] root=testRoot symbol=_unknown_ext", err_text)

    def test_detects_missing_roots_and_forbidden_root_itself(self) -> None:
        graph = crs.parse_otool_disassembly("_malloc:\n0000000100001000\tret\n")
        dem_map = {"_malloc": "malloc"}
        specs = (
            crs.RootSpec(name="missingRoot", required_substrings=("Phaslit.Missing",)),
            crs.RootSpec(name="badRoot", required_substrings=("malloc",)),
        )
        result = crs.analyze_call_graph(graph, dem_map, specs)
        self.assertEqual(result.missing_roots, ("missingRoot",))
        self.assertEqual(len(result.violations), 1)
        self.assertEqual(result.violations[0].category, "allocation")

        _, err_lines = crs.format_report(result, verbose=False)
        err_text = "\n".join(err_lines)
        self.assertIn("Missing required real-time audio entrypoint symbols", err_text)
        self.assertIn("- missingRoot", err_text)


class SubprocessAndMainTests(unittest.TestCase):
    def test_demangle_symbols_handles_empty_and_errors(self) -> None:
        self.assertEqual(crs.demangle_symbols([]), {})

        def failing_runner(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return _completed(args, returncode=1, stderr="boom")

        with self.assertRaisesRegex(crs.RealtimeSafetyError, "failed"):
            crs.demangle_symbols(["_foo"], runner=failing_runner)

        def mismatch_runner(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return _completed(args, returncode=0, stdout="only_one\n")

        with self.assertRaisesRegex(crs.RealtimeSafetyError, "returned 1 lines"):
            crs.demangle_symbols(["_foo", "_bar"], runner=mismatch_runner)

        def os_error_runner(_args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            raise OSError("missing swift")

        with self.assertRaisesRegex(crs.RealtimeSafetyError, "Failed to execute"):
            crs.demangle_symbols(["_foo"], runner=os_error_runner)

    def test_resolve_binary_path_and_disassemble_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            missing = root / "does-not-exist"
            with self.assertRaisesRegex(crs.RealtimeSafetyError, "Binary not found"):
                crs.resolve_binary_path(crs.CheckOptions(binary=missing), root_dir=root)

            def build_fail(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return _completed(args, returncode=2)

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "'swift build' failed"):
                crs.resolve_binary_path(crs.CheckOptions(), root_dir=root, runner=build_fail)

            def build_os_err(_args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                raise OSError("no swift")

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "Failed to execute 'swift build'"):
                crs.resolve_binary_path(crs.CheckOptions(), root_dir=root, runner=build_os_err)

            def show_bin_fail(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return _completed(args, returncode=3, stderr="bad path")

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "--show-bin-path"):
                crs.resolve_binary_path(crs.CheckOptions(no_build=True), root_dir=root, runner=show_bin_fail)

            def show_bin_os_err(_args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                raise OSError("no swift")

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "show-bin-path"):
                crs.resolve_binary_path(crs.CheckOptions(no_build=True), root_dir=root, runner=show_bin_os_err)

            def show_bin_missing_exe(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return _completed(args, returncode=0, stdout=str(root / "bin") + "\n")

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "Built executable not found"):
                crs.resolve_binary_path(crs.CheckOptions(no_build=True), root_dir=root, runner=show_bin_missing_exe)

            def otool_fail(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return _completed(args, returncode=1, stderr="otool error")

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "'otool -tV' failed"):
                crs.disassemble_binary(root / "App", runner=otool_fail)

            def otool_os_err(_args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                raise OSError("no otool")

            with self.assertRaisesRegex(crs.RealtimeSafetyError, "Failed to execute 'otool'"):
                crs.disassemble_binary(root / "App", runner=otool_os_err)

    def test_resolve_binary_path_forwards_scratch_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            exe = bin_dir / "PhaslitApp"
            exe.write_bytes(b"mach-o")
            abs_scratch = root / "abs-release"

            for raw_scratch, expected_scratch in (
                (".build/release", str(root / ".build" / "release")),
                (str(abs_scratch), str(abs_scratch)),
            ):
                for no_build in (False, True):
                    commands: list[list[str]] = []

                    def fake_runner(
                        args: list[str],
                        *,
                        _cmds: list[list[str]] = commands,
                        _bin_dir: Path = bin_dir,
                        **_kwargs: object,
                    ) -> subprocess.CompletedProcess[str]:
                        _cmds.append(args)
                        stdout = f"{_bin_dir}\n" if "--show-bin-path" in args else ""
                        return _completed(args, returncode=0, stdout=stdout)

                    with redirect_stdout(io.StringIO()):
                        resolved = crs.resolve_binary_path(
                            crs.CheckOptions(
                                configuration="release",
                                no_build=no_build,
                                scratch_path=raw_scratch,
                            ),
                            root_dir=root,
                            runner=fake_runner,
                        )

                    self.assertEqual(resolved, exe)
                    expected_show = [
                        "swift",
                        "build",
                        "--package-path",
                        str(root),
                        "--scratch-path",
                        expected_scratch,
                        "-c",
                        "release",
                        "--show-bin-path",
                    ]
                    if no_build:
                        self.assertEqual(commands, [expected_show])
                    else:
                        self.assertEqual(
                            commands,
                            [
                                [
                                    "swift",
                                    "build",
                                    "--package-path",
                                    str(root),
                                    "--scratch-path",
                                    expected_scratch,
                                    "-c",
                                    "release",
                                    "--product",
                                    "PhaslitApp",
                                ],
                                expected_show,
                            ],
                        )

    def test_main_end_to_end_success_and_failure(self) -> None:
        disasm, dem_map = _make_clean_disasm_and_demangle()

        def make_runner(disasm_text: str, bin_dir: Path):
            def runner(args: list[str], input: str = "", **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if args[:2] == ["swift", "build"] and "--show-bin-path" in args:
                    return _completed(args, returncode=0, stdout=str(bin_dir) + "\n")
                if args[:2] == ["swift", "build"]:
                    return _completed(args, returncode=0)
                if args[:2] == ["otool", "-tV"]:
                    return _completed(args, returncode=0, stdout=disasm_text)
                if args[:2] == ["swift", "demangle"]:
                    out = []
                    for stripped in input.splitlines():
                        raw = f"_{stripped}" if f"_{stripped}" in dem_map else stripped
                        out.append(dem_map.get(raw, stripped))
                    return _completed(args, returncode=0, stdout="\n".join(out) + "\n")
                raise AssertionError(f"Unexpected command: {args}")

            return runner

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (bin_dir / "PhaslitApp").write_bytes(b"mach-o")

            out_buf = io.StringIO()
            err_buf = io.StringIO()
            with redirect_stdout(out_buf), redirect_stderr(err_buf):
                code = crs.main(
                    environ={"usage_verbose": "true"},
                    root_dir=root,
                    runner=make_runner(disasm, bin_dir),
                )
            self.assertEqual(code, 0)
            self.assertIn("OK: real-time safety checks passed", out_buf.getvalue())
            self.assertEqual(err_buf.getvalue(), "")

            err_buf2 = io.StringIO()
            with redirect_stderr(err_buf2):
                bad_code = crs.main(environ={"usage_binary": str(root / "missing")}, root_dir=root)
            self.assertEqual(bad_code, 1)
            self.assertIn("Binary not found", err_buf2.getvalue())

            with redirect_stderr(io.StringIO()):
                arg_code = crs.main(environ={"usage_configuration": "profile"}, root_dir=root)
            self.assertEqual(arg_code, 2)

            bad_disasm = disasm.replace("ret", "bl\t0x100090094 ; symbol stub for: _malloc", 1)
            err_buf3 = io.StringIO()
            with redirect_stderr(err_buf3):
                fail_code = crs.main(
                    environ={"usage_binary": str(bin_dir / "PhaslitApp")},
                    root_dir=root,
                    runner=make_runner(bad_disasm, bin_dir),
                )
            self.assertEqual(fail_code, 1)
            self.assertIn("[allocation]", err_buf3.getvalue())


if __name__ == "__main__":
    unittest.main()
