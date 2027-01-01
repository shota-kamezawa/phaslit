from __future__ import annotations

import hashlib
import io
import json
import plistlib
import re
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from typing import TYPE_CHECKING
from unittest.mock import patch

from _loader import load_lib_module

if TYPE_CHECKING:
    from collections.abc import Sequence

release = load_lib_module("release_ops")

DEFAULT_TEST_REQUIRED_CHECKS: tuple[str, ...] = (
    "Lint & Security",
    "Build & Test",
    "Formal Verify",
    "GenMC Verify",
)


def _write_arbitre_config(
    root: Path,
    checks: Sequence[str] = DEFAULT_TEST_REQUIRED_CHECKS,
) -> Path:
    config_path = root / ".github" / "arbitre.yaml"
    config_path.parent.mkdir(parents=True, exist_ok=True)
    lines = ["required-checks:"]
    for name in checks:
        escaped = name.replace("\\", "\\\\").replace('"', '\\"')
        lines.extend([f'  - name: "{escaped}"', "    events:", "      - pull_request"])
    config_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return config_path


def _plist_xml(version: str, build: str) -> str:
    return plistlib.dumps(
        {
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
        }
    ).decode("utf-8")


def _write_plist(path: Path, version: str, build: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as fh:
        plistlib.dump(
            {
                "CFBundleShortVersionString": version,
                "CFBundleVersion": build,
            },
            fh,
        )


class VerifyVersionTests(unittest.TestCase):
    def test_verify_info_plist_version_succeeds_and_rejects_invalid_values(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            plist_path = Path(tmp) / "Info.plist"
            _write_plist(plist_path, "1.2.3", "15")
            verified = release.verify_info_plist_version(plist_path)
            self.assertEqual(verified.version, "1.2.3")
            self.assertEqual(verified.build_number, "15")
            self.assertEqual(verified.info_plist_path, plist_path)

            for bad_version in ("v1.2.3", "1.2", "1.2.3-beta"):
                with self.subTest(bad_version=bad_version):
                    _write_plist(plist_path, bad_version, "15")
                    with self.assertRaisesRegex(release.ReleaseError, "SemVer"):
                        release.verify_info_plist_version(plist_path)

            _write_plist(plist_path, "1.2.3", "0")
            with self.assertRaisesRegex(release.ReleaseError, "not a positive integer"):
                release.verify_info_plist_version(plist_path)

    def test_real_repository_info_plist_parses_cleanly(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        plist_path = repo_root / "Resources" / "Info.plist"
        version, build = release.read_info_plist_versions(plist_path)
        verified = release.verify_info_plist_version(plist_path)
        self.assertEqual(verified.version, version)
        self.assertEqual(verified.build_number, build)


class PreflightTests(unittest.TestCase):
    def test_blocks_non_main_when_not_dry_run(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "3")
            err = io.StringIO()
            with redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ={
                        "DRY_RUN": "false",
                        "TARGET_REF": "refs/heads/feature",
                    },
                )
            self.assertEqual(code, 1)
            self.assertIn("main branch", err.getvalue())

    def test_fails_when_info_plist_version_or_build_invalid_before_running_commands(self) -> None:
        for version, build, expected_msg in (
            ("v1.0.0", "3", "SemVer"),
            ("1.0.0", "0", "not a positive integer"),
        ):
            with self.subTest(version=version, build=build), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", version, build)
                commands: list[list[str]] = []

                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "false",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                        },
                        runner=_make_preflight_runner(recorded_commands=commands),
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())
                self.assertEqual(commands, [])

    def test_allows_non_main_when_dry_run_and_writes_outputs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
            _write_arbitre_config(root)
            gh_output = root / "github-output.txt"
            commands: list[list[str]] = []
            runner = _make_preflight_runner(recorded_commands=commands)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ={
                        "DRY_RUN": "true",
                        "TARGET_REF": "refs/heads/feature",
                        "TARGET_REPO": "shota-kamezawa/phaslit",
                        "GITHUB_OUTPUT": str(gh_output),
                    },
                    runner=runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(
                commands,
                [
                    ["gh", "release", "view", "v1.0.0", "--repo", "shota-kamezawa/phaslit"],
                    ["gh", "api", "repos/shota-kamezawa/phaslit/git/ref/tags/v1.0.0"],
                    ["gh", "api", "repos/shota-kamezawa/phaslit/releases/latest"],
                    [
                        "gh",
                        "api",
                        "-H",
                        "Accept: application/vnd.github.raw+json",
                        "repos/shota-kamezawa/phaslit/contents/Resources/Info.plist?ref=v0.9.0",
                    ],
                ],
            )
            self.assertIn("OK: remote GitHub Release and tag v1.0.0 do not exist", out.getvalue())
            self.assertIn("OK: CFBundleVersion 7 > 6 (latest release: v0.9.0)", out.getvalue())
            self.assertIn("SKIP: required CI checks skipped for dry_run=true (configured: 4)", out.getvalue())
            self.assertEqual(
                gh_output.read_text(encoding="utf-8"),
                "tag=v1.0.0\nbuild_number=7\n",
            )

    def test_allows_main_when_dry_run_and_skips_ci_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
            _write_arbitre_config(root)
            commands: list[list[str]] = []
            runner = _make_preflight_runner(recorded_commands=commands)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ={
                        "DRY_RUN": "true",
                        "TARGET_REF": "refs/heads/main",
                        "TARGET_REPO": "shota-kamezawa/phaslit",
                    },
                    runner=runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(commands), 4)
            self.assertEqual(commands[0][:3], ["gh", "release", "view"])
            self.assertIn("OK: remote GitHub Release and tag v1.0.0 do not exist", out.getvalue())
            self.assertIn("OK: CFBundleVersion 7 > 6 (latest release: v0.9.0)", out.getvalue())
            self.assertIn("SKIP: required CI checks skipped for dry_run=true (configured: 4)", out.getvalue())

    def test_dry_run_fails_when_target_repo_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
            _write_arbitre_config(root)
            gh_output = root / "github-output.txt"
            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ={
                        "DRY_RUN": "true",
                        "TARGET_REF": "refs/heads/feature",
                        "GITHUB_OUTPUT": str(gh_output),
                    },
                    runner=_make_preflight_runner(),
                )
            self.assertEqual(code, 1)
            self.assertIn("Required environment variable TARGET_REPO is not set.", err.getvalue())
            self.assertFalse(gh_output.exists())

    def test_dry_run_fails_when_arbitre_config_missing_or_invalid(self) -> None:
        for mode in ("missing", "invalid"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
                gh_output = root / "github-output.txt"
                if mode == "invalid":
                    config_path = root / ".github" / "arbitre.yaml"
                    config_path.parent.mkdir(parents=True, exist_ok=True)
                    config_path.write_text("profile: pedantic\n", encoding="utf-8")

                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "true",
                            "TARGET_REF": "refs/heads/feature",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                            "GITHUB_OUTPUT": str(gh_output),
                        },
                        runner=_make_preflight_runner(),
                    )

                self.assertEqual(code, 1)
                self.assertIn("arbitre.yaml", err.getvalue())
                self.assertFalse(gh_output.exists())

    def test_skips_build_number_monotonicity_check_when_no_previous_release(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "0.1.0", "1")
            _write_arbitre_config(root)
            gh_output = root / "github-output.txt"
            commands: list[list[str]] = []
            runner = _make_preflight_runner(
                latest_returncode=1,
                latest_stderr="gh: Not Found (HTTP 404)",
                recorded_commands=commands,
            )

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ={
                        "DRY_RUN": "true",
                        "TARGET_REF": "refs/heads/main",
                        "TARGET_REPO": "shota-kamezawa/phaslit",
                        "GITHUB_OUTPUT": str(gh_output),
                    },
                    runner=runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(commands), 3)
            self.assertIn(
                "SKIP: no previous GitHub Release found; skipping CFBundleVersion monotonicity check",
                out.getvalue(),
            )
            self.assertEqual(gh_output.read_text(encoding="utf-8"), "tag=v0.1.0\nbuild_number=1\n")

    def test_fails_when_build_number_is_not_greater_than_latest_release(self) -> None:
        for current_build in ("6", "5"):
            with self.subTest(current_build=current_build), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", current_build)
                _write_arbitre_config(root)
                gh_output = root / "github-output.txt"
                runner = _make_preflight_runner(
                    latest_stdout=json.dumps({"tag_name": "v0.9.0"}),
                    latest_plist_stdout=_plist_xml("0.9.0", "6"),
                )
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "false",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                            "TARGET_SHA": "a" * 40,
                            "GITHUB_OUTPUT": str(gh_output),
                        },
                        runner=runner,
                    )
                self.assertEqual(code, 1)
                self.assertIn(
                    f"Info.plist CFBundleVersion must be greater than latest release v0.9.0 "
                    f"(latest: 6, current: {current_build})",
                    err.getvalue(),
                )
                self.assertFalse(gh_output.exists())

    def test_fails_when_latest_release_lookup_or_payload_is_invalid(self) -> None:
        cases = (
            ("http_error", 1, "", "HTTP 500: Internal Server Error", "Failed to fetch latest GitHub Release"),
            ("bad_json", 0, "not-json", "", "Failed to parse latest GitHub Release JSON"),
            ("non_dict_json", 0, "[]", "", "Unexpected latest GitHub Release JSON root structure"),
            ("missing_tag_name", 0, "{}", "", "missing non-empty string 'tag_name'"),
            ("blank_tag_name", 0, json.dumps({"tag_name": "   "}), "", "missing non-empty string 'tag_name'"),
        )
        for label, rc, stdout, stderr, expected_msg in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
                _write_arbitre_config(root)
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "true",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                        },
                        runner=_make_preflight_runner(
                            latest_returncode=rc,
                            latest_stdout=stdout,
                            latest_stderr=stderr,
                        ),
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())

    def test_fails_when_latest_release_info_plist_lookup_or_content_is_invalid(self) -> None:
        cases = (
            ("http_error", 1, "", "HTTP 404: Not Found", "Failed to fetch Resources/Info.plist for latest release"),
            ("invalid_plist", 0, "not-a-plist", "", "Failed to read Info.plist"),
            ("invalid_build", 0, _plist_xml("0.9.0", "0"), "", "not a positive integer"),
        )
        for label, rc, stdout, stderr, expected_msg in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
                _write_arbitre_config(root)
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "true",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                        },
                        runner=_make_preflight_runner(
                            latest_plist_returncode=rc,
                            latest_plist_stdout=stdout,
                            latest_plist_stderr=stderr,
                        ),
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())

    def test_url_encodes_latest_release_tag_in_info_plist_request(self) -> None:
        for tag, expected_ref in (
            ("v0.9.0+1", "v0.9.0%2B1"),
            ("release/v0.9.0", "release%2Fv0.9.0"),
        ):
            with self.subTest(tag=tag), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
                _write_arbitre_config(root)
                commands: list[list[str]] = []
                runner = _make_preflight_runner(
                    latest_stdout=json.dumps({"tag_name": tag}),
                    recorded_commands=commands,
                )
                out = io.StringIO()
                err = io.StringIO()
                with redirect_stdout(out), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "true",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                        },
                        runner=runner,
                    )
                self.assertEqual(code, 0, msg=err.getvalue())
                self.assertIn(
                    f"repos/shota-kamezawa/phaslit/contents/Resources/Info.plist?ref={expected_ref}",
                    commands[3][-1],
                )

    def test_fails_when_remote_release_or_tag_already_exists(self) -> None:
        cases = (
            ("release", 0, "exists", "", "GitHub Release v1.0.0 already exists"),
            ("tag", 0, "{}", "", "Remote tag v1.0.0 already exists"),
        )
        for kind, rc, stdout, stderr, expected_msg in cases:
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
                _write_arbitre_config(root)
                gh_output = root / "github-output.txt"
                runner = (
                    _make_preflight_runner(release_returncode=rc, release_stdout=stdout, release_stderr=stderr)
                    if kind == "release"
                    else _make_preflight_runner(tag_returncode=rc, tag_stdout=stdout, tag_stderr=stderr)
                )
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "false",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                            "TARGET_SHA": "a" * 40,
                            "GITHUB_OUTPUT": str(gh_output),
                        },
                        runner=runner,
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())
                self.assertFalse(gh_output.exists())

    def test_fails_when_remote_release_or_tag_check_returns_unexpected_error(self) -> None:
        cases = (
            ("release", "Failed to check GitHub Release v1.0.0"),
            ("tag", "Failed to check remote tag v1.0.0"),
        )
        for kind, expected_msg in cases:
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
                _write_arbitre_config(root)
                runner = (
                    _make_preflight_runner(
                        release_returncode=1,
                        release_stderr="HTTP 403: Resource not accessible",
                    )
                    if kind == "release"
                    else _make_preflight_runner(
                        tag_returncode=1,
                        tag_stderr="HTTP 403: Resource not accessible",
                    )
                )
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ={
                            "DRY_RUN": "true",
                            "TARGET_REF": "refs/heads/main",
                            "TARGET_REPO": "shota-kamezawa/phaslit",
                        },
                        runner=runner,
                    )
                self.assertEqual(code, 1)
                self.assertIn(expected_msg, err.getvalue())
                self.assertIn("HTTP 403: Resource not accessible", err.getvalue())


def _check_run(run_id: int, name: str, status: str, conclusion: str | None) -> dict[str, object]:
    return {"id": run_id, "name": name, "status": status, "conclusion": conclusion}


def _make_preflight_runner(
    *,
    api_returncode: int = 0,
    api_stdout: str = "",
    api_stderr: str = "",
    release_returncode: int = 1,
    release_stdout: str = "",
    release_stderr: str = "release not found",
    tag_returncode: int = 1,
    tag_stdout: str = "",
    tag_stderr: str = "gh: Not Found (HTTP 404)",
    latest_returncode: int = 0,
    latest_stdout: str | None = None,
    latest_stderr: str = "",
    latest_plist_returncode: int = 0,
    latest_plist_stdout: str | None = None,
    latest_plist_stderr: str = "",
    recorded_commands: list[list[str]] | None = None,
):
    resolved_latest_stdout = json.dumps({"tag_name": "v0.9.0"}) if latest_stdout is None else latest_stdout
    resolved_plist_stdout = _plist_xml("0.9.0", "6") if latest_plist_stdout is None else latest_plist_stdout

    def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
        if recorded_commands is not None:
            recorded_commands.append(cmd)
        if cmd[:3] == ["gh", "release", "view"]:
            return subprocess.CompletedProcess(cmd, release_returncode, stdout=release_stdout, stderr=release_stderr)
        if cmd[:2] == ["gh", "api"] and "/git/ref/tags/" in cmd[-1]:
            return subprocess.CompletedProcess(cmd, tag_returncode, stdout=tag_stdout, stderr=tag_stderr)
        if cmd[:2] == ["gh", "api"] and cmd[-1].endswith("/releases/latest"):
            return subprocess.CompletedProcess(
                cmd,
                latest_returncode,
                stdout=resolved_latest_stdout,
                stderr=latest_stderr,
            )
        if cmd[:2] == ["gh", "api"] and "/contents/Resources/Info.plist?ref=" in cmd[-1]:
            return subprocess.CompletedProcess(
                cmd,
                latest_plist_returncode,
                stdout=resolved_plist_stdout,
                stderr=latest_plist_stderr,
            )
        if cmd[:2] == ["gh", "api"] and "/check-runs" in cmd[-1]:
            return subprocess.CompletedProcess(cmd, api_returncode, stdout=api_stdout, stderr=api_stderr)
        raise AssertionError(f"Unexpected command: {cmd}")

    return fake_runner


class LoadRequiredCIChecksTests(unittest.TestCase):
    def test_parses_supported_yaml_forms(self) -> None:
        content = """\
# top-level comment
profile: pedantic
required-checks: # section comment
  - name: Lint & Security # inline comment
    events:
      - pull_request
  - name: 'Build & ''Test''' # escaped single quote
    events:
      - pull_request
  - name: "Formal \\"Verify\\" #1 \\\\"
    events:
      - pull_request
  - events:
      - pull_request
    name: GenMC Verify
  -
    events:
      - pull_request
    name: Extra Check
rules:
  timeout-too-long:
    max: 30
"""
        parsed = release.parse_required_ci_checks(content, source=Path(".github/arbitre.yaml"))
        self.assertEqual(
            parsed,
            (
                "Lint & Security",
                "Build & 'Test'",
                'Formal "Verify" #1 \\',
                "GenMC Verify",
                "Extra Check",
            ),
        )

    def test_rejects_invalid_or_unsupported_yaml_structures(self) -> None:
        cases = [
            ("missing_section", "profile: pedantic\n"),
            (
                "duplicate_section",
                "required-checks:\n  - name: A\nrequired-checks:\n  - name: B\n",
            ),
            ("inline_empty_list", "required-checks: []\n"),
            ("empty_section", "required-checks:\nrules:\n  a: 1\n"),
            ("missing_name_key", "required-checks:\n  - events:\n      - pull_request\n"),
            (
                "duplicate_name_in_entry",
                "required-checks:\n  - name: A\n    name: B\n",
            ),
            (
                "duplicate_check_name",
                "required-checks:\n  - name: A\n  - name: A\n",
            ),
            ("empty_name_value", "required-checks:\n  - name:\n"),
            ("empty_single_quoted", "required-checks:\n  - name: '   '\n"),
            ("empty_double_quoted", 'required-checks:\n  - name: "  "\n'),
            ("comment_only_name", "required-checks:\n  - name: # comment\n"),
            ("unterminated_single_quote", "required-checks:\n  - name: 'Lint\n"),
            ("unterminated_double_quote", 'required-checks:\n  - name: "Lint\n'),
            ("dangling_escape", 'required-checks:\n  - name: "Lint\\\n'),
            ("unsupported_escape", 'required-checks:\n  - name: "Lint\\nSecurity"\n'),
            ("trailing_after_single_quote", "required-checks:\n  - name: 'Lint' extra\n"),
            ("trailing_after_double_quote", 'required-checks:\n  - name: "Lint" extra\n'),
            ("block_scalar", "required-checks:\n  - name: |\n      Lint\n"),
            ("flow_sequence", "required-checks:\n  - name: [Lint]\n"),
            ("alias", "required-checks:\n  - name: *anchor\n"),
            ("scalar_item", "required-checks:\n  - Lint & Security\n"),
            ("non_sequence_first_line", "required-checks:\n  name: Lint & Security\n"),
            ("missing_space_after_colon", "required-checks:\n  - name:Lint\n"),
            ("tab_indentation", "required-checks:\n\t- name: Lint\n"),
            ("bad_item_indent", "required-checks:\n    - name: A\n  - name: B\n"),
            ("non_sequence_at_item_indent", "required-checks:\n  - name: A\n  other: B\n"),
            ("bad_prop_indent", "required-checks:\n  -\n      events:\n        - pull_request\n    name: A\n"),
            ("bad_prop_entry", "required-checks:\n  -\n    - nested\n"),
        ]
        for label, content in cases:
            with self.subTest(case=label), self.assertRaises(release.ReleaseError):
                release.parse_required_ci_checks(content, source=Path(".github/arbitre.yaml"))

    def test_load_required_ci_checks_handles_missing_and_unreadable_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaisesRegex(release.ReleaseError, "not found"):
                release.load_required_ci_checks(root)

            config_path = root / ".github" / "arbitre.yaml"
            config_path.parent.mkdir(parents=True, exist_ok=True)
            config_path.write_bytes(b"\xff\xfe")
            with self.assertRaisesRegex(release.ReleaseError, "Failed to read arbitre configuration"):
                release.load_required_ci_checks(root)

    def test_load_required_ci_checks_handles_os_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_arbitre_config(root)
            with (
                patch.object(Path, "read_text", side_effect=OSError("permission denied")),
                self.assertRaisesRegex(release.ReleaseError, "Failed to read arbitre configuration"),
            ):
                release.load_required_ci_checks(root)


class RequiredCIChecksTests(unittest.TestCase):
    def _base_env(self, gh_output: Path | None = None) -> dict[str, str]:
        env = {
            "DRY_RUN": "false",
            "TARGET_REF": "refs/heads/main",
            "TARGET_REPO": "shota-kamezawa/phaslit",
            "TARGET_SHA": "abc123def456" * 3 + "abcd",
        }
        if gh_output is not None:
            env["GITHUB_OUTPUT"] = str(gh_output)
        return env

    def test_succeeds_across_paginated_slurp_pages_with_extra_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
            _write_arbitre_config(root)
            gh_output = root / "github-output.txt"
            env = self._base_env(gh_output)
            pages = [
                {
                    "check_runs": [
                        _check_run(10, "Dependabot", "completed", "success"),
                        _check_run(11, "Lint & Security", "completed", "success"),
                    ]
                },
                {
                    "check_runs": [
                        _check_run(12, "Build & Test", "completed", "success"),
                        _check_run(13, "Formal Verify", "completed", "success"),
                        _check_run(14, "GenMC Verify", "completed", "success"),
                    ]
                },
            ]
            commands: list[list[str]] = []
            runner = _make_preflight_runner(api_stdout=json.dumps(pages), recorded_commands=commands)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.run_preflight(root_dir=root, environ=env, runner=runner)

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(
                commands,
                [
                    ["gh", "release", "view", "v1.2.3", "--repo", env["TARGET_REPO"]],
                    ["gh", "api", f"repos/{env['TARGET_REPO']}/git/ref/tags/v1.2.3"],
                    ["gh", "api", f"repos/{env['TARGET_REPO']}/releases/latest"],
                    [
                        "gh",
                        "api",
                        "-H",
                        "Accept: application/vnd.github.raw+json",
                        f"repos/{env['TARGET_REPO']}/contents/Resources/Info.plist?ref=v0.9.0",
                    ],
                    [
                        "gh",
                        "api",
                        "--paginate",
                        "--slurp",
                        f"repos/{env['TARGET_REPO']}/commits/{env['TARGET_SHA']}/check-runs?per_page=100",
                    ],
                ],
            )
            self.assertIn("OK: required CI checks passed", out.getvalue())
            self.assertIn("Lint & Security=#11", out.getvalue())
            self.assertIn("Build & Test=#12", out.getvalue())
            self.assertIn("Formal Verify=#13", out.getvalue())
            self.assertIn("GenMC Verify=#14", out.getvalue())
            self.assertEqual(gh_output.read_text(encoding="utf-8"), "tag=v1.2.3\nbuild_number=15\n")

    def test_evaluates_rerun_by_latest_id_regardless_of_order(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
            _write_arbitre_config(root)
            env = self._base_env()
            # Newer success (id=200) appears before older failure (id=100).
            pages = [
                {
                    "check_runs": [
                        _check_run(200, "Build & Test", "completed", "success"),
                        _check_run(100, "Build & Test", "completed", "failure"),
                        _check_run(150, "Lint & Security", "completed", "success"),
                        _check_run(160, "Formal Verify", "completed", "success"),
                        _check_run(170, "GenMC Verify", "completed", "success"),
                    ]
                }
            ]
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ=env,
                    runner=_make_preflight_runner(api_stdout=json.dumps(pages)),
                )
            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertIn("Build & Test=#200", out.getvalue())

            # Newer failure/in_progress (id=200) overrides older success (id=100).
            for latest_status, latest_conclusion in (
                ("completed", "failure"),
                ("in_progress", None),
            ):
                with self.subTest(status=latest_status, conclusion=latest_conclusion):
                    failing_pages = [
                        {
                            "check_runs": [
                                _check_run(100, "Build & Test", "completed", "success"),
                                _check_run(200, "Build & Test", latest_status, latest_conclusion),
                                _check_run(150, "Lint & Security", "completed", "success"),
                                _check_run(160, "Formal Verify", "completed", "success"),
                                _check_run(170, "GenMC Verify", "completed", "success"),
                            ]
                        }
                    ]
                    err2 = io.StringIO()
                    with redirect_stdout(io.StringIO()), redirect_stderr(err2):
                        code2 = release.run_preflight(
                            root_dir=root,
                            environ=env,
                            runner=_make_preflight_runner(api_stdout=json.dumps(failing_pages)),
                        )
                    self.assertEqual(code2, 1)
                    self.assertIn("Build & Test", err2.getvalue())
                    self.assertIn("id=200", err2.getvalue())
                    self.assertIn(f"status={latest_status}", err2.getvalue())
                    self.assertIn(f"conclusion={latest_conclusion}", err2.getvalue())

    def test_fails_for_incomplete_checks_and_does_not_write_output(self) -> None:
        for status in ("in_progress", "queued"):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
                _write_arbitre_config(root)
                gh_output = root / "github-output.txt"
                pages = [
                    {
                        "check_runs": [
                            _check_run(11, "Lint & Security", "completed", "success"),
                            _check_run(12, "Build & Test", status, None),
                            _check_run(13, "Formal Verify", "completed", "success"),
                            _check_run(14, "GenMC Verify", "completed", "success"),
                        ]
                    }
                ]
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ=self._base_env(gh_output),
                        runner=_make_preflight_runner(api_stdout=json.dumps(pages)),
                    )
                self.assertEqual(code, 1)
                self.assertIn(f"Build & Test: status={status}, conclusion=None (id=12)", err.getvalue())
                self.assertFalse(gh_output.exists())

    def test_fails_for_failed_or_cancelled_checks(self) -> None:
        for conclusion in ("failure", "cancelled"):
            with self.subTest(conclusion=conclusion), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
                _write_arbitre_config(root)
                pages = [
                    {
                        "check_runs": [
                            _check_run(11, "Lint & Security", "completed", conclusion),
                            _check_run(12, "Build & Test", "completed", "success"),
                            _check_run(13, "Formal Verify", "completed", "success"),
                            _check_run(14, "GenMC Verify", "completed", "success"),
                        ]
                    }
                ]
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ=self._base_env(),
                        runner=_make_preflight_runner(api_stdout=json.dumps(pages)),
                    )
                self.assertEqual(code, 1)
                self.assertIn(f"Lint & Security: status=completed, conclusion={conclusion} (id=11)", err.getvalue())

    def test_fails_when_required_check_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
            _write_arbitre_config(root)
            missing_one = [
                {
                    "check_runs": [
                        _check_run(11, "Lint & Security", "completed", "success"),
                        _check_run(12, "Build & Test", "completed", "success"),
                        _check_run(13, "Formal Verify", "completed", "success"),
                    ]
                }
            ]
            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ=self._base_env(),
                    runner=_make_preflight_runner(api_stdout=json.dumps(missing_one)),
                )
            self.assertEqual(code, 1)
            self.assertIn("GenMC Verify: missing", err.getvalue())

            empty_pages = [{"check_runs": []}]
            err2 = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err2):
                code2 = release.run_preflight(
                    root_dir=root,
                    environ=self._base_env(),
                    runner=_make_preflight_runner(api_stdout=json.dumps(empty_pages)),
                )
            self.assertEqual(code2, 1)
            for name in DEFAULT_TEST_REQUIRED_CHECKS:
                self.assertIn(f"{name}: missing", err2.getvalue())

    def test_fails_when_target_repo_or_sha_missing_in_production(self) -> None:
        for missing_key in ("TARGET_REPO", "TARGET_SHA"):
            with self.subTest(missing_key=missing_key), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
                _write_arbitre_config(root)
                env = self._base_env()
                del env[missing_key]
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.run_preflight(
                        root_dir=root,
                        environ=env,
                        runner=_make_preflight_runner(),
                    )
                self.assertEqual(code, 1)
                self.assertIn(f"Required environment variable {missing_key} is not set.", err.getvalue())

    def test_fails_when_gh_api_returns_nonzero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
            _write_arbitre_config(root)
            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = release.run_preflight(
                    root_dir=root,
                    environ=self._base_env(),
                    runner=_make_preflight_runner(api_returncode=1, api_stderr="HTTP 403: Resource not accessible"),
                )
            self.assertEqual(code, 1)
            self.assertIn("exit code 1", err.getvalue())
            self.assertIn("HTTP 403: Resource not accessible", err.getvalue())

    def test_rejects_empty_or_duplicate_required_checks(self) -> None:
        for bad_checks in ((), ("Lint & Security", "Lint & Security")):
            with self.subTest(bad_checks=bad_checks):
                with self.assertRaises(release.ReleaseError):
                    release.evaluate_required_ci_checks([], bad_checks)
                with self.assertRaises(release.ReleaseError):
                    release.verify_required_ci_checks(
                        target_repo="shota-kamezawa/phaslit",
                        target_sha="a" * 40,
                        runner=_make_preflight_runner(),
                        required_checks=bad_checks,
                    )

    def test_parse_check_runs_pages_accepts_single_dict_and_rejects_invalid_payloads(self) -> None:
        single = {"check_runs": [_check_run(1, "Lint & Security", "completed", "success")]}
        parsed = release.parse_check_runs_pages(json.dumps(single))
        self.assertEqual(parsed, single["check_runs"])

        invalid_payloads = [
            "not-json",
            json.dumps("string-root"),
            json.dumps(["not-a-dict"]),
            json.dumps([{"wrong_key": []}]),
            json.dumps([{"check_runs": "not-a-list"}]),
            json.dumps([{"check_runs": ["not-a-dict"]}]),
        ]
        for payload in invalid_payloads:
            with self.subTest(payload=payload), self.assertRaises(release.ReleaseError):
                release.parse_check_runs_pages(payload)

    def test_rejects_non_int_or_bool_check_run_id(self) -> None:
        for bad_id in (True, "123", None):
            with self.subTest(bad_id=bad_id):
                runs = [{"id": bad_id, "name": "Lint & Security", "status": "completed", "conclusion": "success"}]
                with self.assertRaisesRegex(release.ReleaseError, "Invalid check-run id"):
                    release.evaluate_required_ci_checks(runs, ("Lint & Security",))

    def test_required_ci_checks_match_ci_workflow_job_names(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        workflows_dir = repo_root / ".github" / "workflows"
        job_names: set[str] = set()
        for wf in sorted(workflows_dir.glob("ci-*.yml")):
            in_jobs = False
            for line in wf.read_text(encoding="utf-8").splitlines():
                if line == "jobs:":
                    in_jobs = True
                    continue
                if in_jobs and line and not line[0].isspace():
                    in_jobs = False
                    continue
                if in_jobs:
                    match = re.match(r'^    name:\s*["\']?(.+?)["\']?\s*$', line)
                    if match:
                        job_names.add(match.group(1))

        configured_checks = release.load_required_ci_checks(repo_root)
        self.assertGreater(len(job_names), 0)
        self.assertEqual(len(configured_checks), len(set(configured_checks)))
        self.assertEqual(set(configured_checks), job_names)


class PackageAndChecksumTests(unittest.TestCase):
    def test_package_rejects_non_arm64(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = release.run_package(
                    root_dir=Path(tmp),
                    environ={"TAG": "v1.0.0"},
                    machine_fn=lambda: "x86_64",
                )
            self.assertEqual(code, 1)
            self.assertIn("Apple Silicon (arm64)", err.getvalue())

    def test_package_creates_dmg_and_verify_digest_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "build" / "Phaslit.app").mkdir(parents=True)
            gh_output = root / "github-output.txt"
            dmg_payload = b"fake-dmg-image-bytes"
            expected_dmg_digest = hashlib.sha256(dmg_payload).hexdigest()
            recorded_commands: list[list[str]] = []
            applications_link_target: list[str] = []

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                recorded_commands.append(cmd)
                if cmd[0] == "ditto":
                    Path(cmd[2]).mkdir(parents=True, exist_ok=True)
                    return subprocess.CompletedProcess(cmd, 0)
                if cmd[:4] == ["diskutil", "image", "create", "from"]:
                    self.assertEqual(cmd[4:8], ["--format", "UDZO", "--volumeName", "Phaslit"])
                    srcfolder = Path(cmd[8])
                    app_link = srcfolder / "Applications"
                    self.assertTrue(app_link.is_symlink())
                    applications_link_target.append(str(app_link.readlink()))
                    Path(cmd[9]).write_bytes(dmg_payload)
                    return subprocess.CompletedProcess(cmd, 0)
                if cmd[:2] == ["hdiutil", "verify"]:
                    self.assertTrue(Path(cmd[-1]).is_file())
                    return subprocess.CompletedProcess(cmd, 0)
                raise AssertionError(f"Unexpected command: {cmd}")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.run_package(
                    root_dir=root,
                    environ={"TAG": "v1.2.3", "GITHUB_OUTPUT": str(gh_output)},
                    runner=fake_runner,
                    machine_fn=lambda: "arm64",
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(applications_link_target, ["/Applications"])
            self.assertEqual(len(recorded_commands), 3)
            self.assertEqual(recorded_commands[0][0], "ditto")
            self.assertEqual(recorded_commands[1][:4], ["diskutil", "image", "create", "from"])
            self.assertEqual(recorded_commands[2][:2], ["hdiutil", "verify"])

            archive_name = "Phaslit-v1.2.3-macos-arm64.dmg"
            self.assertEqual(sorted(p.name for p in (root / "dist").iterdir()), [archive_name])
            self.assertEqual(
                gh_output.read_text(encoding="utf-8"),
                f"archive_name={archive_name}\narchive_sha256={expected_dmg_digest}\n",
            )

            # Verify digest passes with matching DMG digest
            verify_out = io.StringIO()
            with redirect_stdout(verify_out):
                verify_code = release.run_verify_digest(
                    root_dir=root,
                    environ={
                        "ARCHIVE_NAME": archive_name,
                        "EXPECTED_SHA256": expected_dmg_digest,
                    },
                )
            self.assertEqual(verify_code, 0)
            self.assertIn(f"OK: verified {archive_name}", verify_out.getvalue())

            # Mismatched EXPECTED_SHA256 fails
            mismatch_err = io.StringIO()
            with redirect_stderr(mismatch_err):
                bad_code = release.run_verify_digest(
                    root_dir=root,
                    environ={
                        "ARCHIVE_NAME": archive_name,
                        "EXPECTED_SHA256": "0" * 64,
                    },
                )
            self.assertEqual(bad_code, 1)
            self.assertIn("does not match build digest", mismatch_err.getvalue())

            # Missing archive file fails
            missing_err = io.StringIO()
            with redirect_stderr(missing_err):
                missing_code = release.run_verify_digest(
                    root_dir=root,
                    environ={
                        "ARCHIVE_NAME": "Phaslit-v9.9.9-macos-arm64.dmg",
                        "EXPECTED_SHA256": expected_dmg_digest,
                    },
                )
            self.assertEqual(missing_code, 1)
            self.assertIn("Archive not found", missing_err.getvalue())


class PublishTests(unittest.TestCase):
    def _base_env(self) -> dict[str, str]:
        return {
            "TARGET_REPO": "shota-kamezawa/phaslit",
            "TARGET_SHA": "deadbeef" * 5,
            "TAG": "v1.2.3",
            "BUILD_NUMBER": "12",
            "ARCHIVE_NAME": "Phaslit-v1.2.3-macos-arm64.dmg",
        }

    def test_fails_when_release_or_remote_tag_already_exists(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self._base_env()

            def existing_release(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="exists", stderr="")
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="not found")

            err = io.StringIO()
            with redirect_stderr(err):
                code = release.run_publish(root_dir=root, environ=env, runner=existing_release)
            self.assertEqual(code, 1)
            self.assertIn("GitHub Release v1.2.3 already exists", err.getvalue())

            def existing_tag(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["gh", "api"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="{}", stderr="")
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="release not found")

            err2 = io.StringIO()
            with redirect_stderr(err2):
                code2 = release.run_publish(root_dir=root, environ=env, runner=existing_tag)
            self.assertEqual(code2, 1)
            self.assertIn("Remote tag v1.2.3 already exists", err2.getvalue())

    def test_fails_without_creating_release_on_unexpected_duplicate_check_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self._base_env()
            commands: list[list[str]] = []

            def failing_release_view(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                if cmd[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="HTTP 500: Internal Server Error")
                raise AssertionError(f"Unexpected command: {cmd}")

            err = io.StringIO()
            with redirect_stderr(err):
                code = release.run_publish(root_dir=root, environ=env, runner=failing_release_view)
            self.assertEqual(code, 1)
            self.assertIn("Failed to check GitHub Release v1.2.3", err.getvalue())
            self.assertIn("HTTP 500: Internal Server Error", err.getvalue())
            self.assertEqual(len(commands), 1)

    def test_creates_release_with_expected_notes_and_dmg_asset(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self._base_env()
            commands: list[list[str]] = []

            def fake_gh(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                if cmd[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="release not found")
                if cmd[:3] == ["gh", "api", "repos/shota-kamezawa/phaslit/git/ref/tags/v1.2.3"]:
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="gh: Not Found (HTTP 404)")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            code = release.run_publish(root_dir=root, environ=env, runner=fake_gh)
            self.assertEqual(code, 0)
            self.assertEqual(len(commands), 3)
            create_cmd = commands[2]
            self.assertEqual(create_cmd[:4], ["gh", "release", "create", "v1.2.3"])
            notes_index = create_cmd.index("--notes") + 1
            notes = create_cmd[notes_index]
            self.assertIn("Phaslit-v1.2.3-macos-arm64.dmg", notes)
            self.assertIn("ドラッグ＆ドロップ", notes)
            self.assertIn("ビルド番号: `12`", notes)
            self.assertNotIn("Intel Mac", notes)
            self.assertLess(notes.index("このまま開く"), notes.index("xattr -dr com.apple.quarantine"))
            self.assertIn(
                "gh attestation verify Phaslit-v1.2.3-macos-arm64.dmg --repo shota-kamezawa/phaslit",
                notes,
            )
            self.assertNotIn("shasum", notes)
            self.assertNotIn(".sha256", notes)
            self.assertNotIn(".zip", notes)
            generate_notes_index = create_cmd.index("--generate-notes")
            self.assertEqual(
                create_cmd[generate_notes_index + 1 :],
                [str(root / "dist" / "Phaslit-v1.2.3-macos-arm64.dmg")],
            )


if __name__ == "__main__":
    unittest.main()
