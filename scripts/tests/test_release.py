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

from _loader import load_script_module

release = load_script_module("release", "release.py")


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
    def test_matching_version_and_build_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            plist_path = Path(tmp) / "Info.plist"
            _write_plist(plist_path, "1.2.3", "15")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.main(["verify-version", "1.2.3", str(plist_path)])

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertIn("OK: version=1.2.3, build=15", out.getvalue())

    def test_rejects_v_prefix_or_invalid_semver(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            plist_path = Path(tmp) / "Info.plist"
            _write_plist(plist_path, "1.2.3", "1")
            for bad in ("v1.2.3", "1.2", "1.2.3-beta"):
                with self.subTest(bad=bad):
                    err = io.StringIO()
                    with redirect_stderr(err):
                        code = release.main(["verify-version", bad, str(plist_path)])
                    self.assertEqual(code, 1)
                    self.assertIn("SemVer", err.getvalue())

    def test_rejects_mismatched_version_or_invalid_build_number(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            plist_path = Path(tmp) / "Info.plist"
            _write_plist(plist_path, "0.5.0", "2")
            err = io.StringIO()
            with redirect_stderr(err):
                code = release.main(["verify-version", "0.6.0", str(plist_path)])
            self.assertEqual(code, 1)
            self.assertIn("Version mismatch", err.getvalue())

            _write_plist(plist_path, "0.6.0", "0")
            err2 = io.StringIO()
            with redirect_stderr(err2):
                code2 = release.main(["verify-version", "0.6.0", str(plist_path)])
            self.assertEqual(code2, 1)
            self.assertIn("not a positive integer", err2.getvalue())

    def test_real_repository_info_plist_parses_cleanly(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        plist_path = repo_root / "Resources" / "Info.plist"
        version, build = release.read_info_plist_versions(plist_path)
        verified = release.verify_release_version(version, plist_path)
        self.assertEqual(verified.build_number, build)


class PreflightTests(unittest.TestCase):
    def test_blocks_non_main_when_not_dry_run(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "3")
            err = io.StringIO()
            with redirect_stderr(err):
                code = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ={
                        "INPUT_VERSION": "1.0.0",
                        "DRY_RUN": "false",
                        "TARGET_REF": "refs/heads/feature",
                    },
                )
            self.assertEqual(code, 1)
            self.assertIn("main branch", err.getvalue())

    def test_allows_non_main_when_dry_run_and_writes_outputs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
            gh_output = root / "github-output.txt"
            commands: list[list[str]] = []

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                self.assertIn("refs/tags/v1.0.0", cmd)
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ={
                        "INPUT_VERSION": "1.0.0",
                        "DRY_RUN": "true",
                        "TARGET_REF": "refs/heads/feature",
                        "GITHUB_OUTPUT": str(gh_output),
                    },
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(commands), 1)
            self.assertEqual(commands[0][0], "git")
            self.assertIn("SKIP: required CI checks skipped for dry_run=true", out.getvalue())
            self.assertEqual(
                gh_output.read_text(encoding="utf-8"),
                "tag=v1.0.0\nbuild_number=7\n",
            )

    def test_allows_main_when_dry_run_and_skips_ci_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")
            commands: list[list[str]] = []

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ={
                        "INPUT_VERSION": "1.0.0",
                        "DRY_RUN": "true",
                        "TARGET_REF": "refs/heads/main",
                    },
                    runner=fake_runner,
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(len(commands), 1)
            self.assertEqual(commands[0][0], "git")
            self.assertIn("SKIP: required CI checks skipped for dry_run=true", out.getvalue())

    def test_fails_when_local_tag_already_exists(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.0.0", "7")

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                return subprocess.CompletedProcess(cmd, 0, stdout="abc123\n", stderr="")

            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ={
                        "INPUT_VERSION": "1.0.0",
                        "DRY_RUN": "false",
                        "TARGET_REF": "refs/heads/main",
                    },
                    runner=fake_runner,
                )
            self.assertEqual(code, 1)
            self.assertIn("Tag v1.0.0 already exists", err.getvalue())


def _check_run(run_id: int, name: str, status: str, conclusion: str | None) -> dict[str, object]:
    return {"id": run_id, "name": name, "status": status, "conclusion": conclusion}


def _make_preflight_runner(
    *,
    api_returncode: int = 0,
    api_stdout: str = "",
    api_stderr: str = "",
    recorded_commands: list[list[str]] | None = None,
):
    def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
        if recorded_commands is not None:
            recorded_commands.append(cmd)
        if cmd[0] == "git":
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")
        if cmd[0] == "gh":
            return subprocess.CompletedProcess(cmd, api_returncode, stdout=api_stdout, stderr=api_stderr)
        raise AssertionError(f"Unexpected command: {cmd}")

    return fake_runner


class RequiredCIChecksTests(unittest.TestCase):
    def _base_env(self, gh_output: Path | None = None) -> dict[str, str]:
        env = {
            "INPUT_VERSION": "1.2.3",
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
                    ]
                },
            ]
            commands: list[list[str]] = []
            runner = _make_preflight_runner(api_stdout=json.dumps(pages), recorded_commands=commands)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.main(["preflight"], root_dir=root, environ=env, runner=runner)

            self.assertEqual(code, 0, msg=err.getvalue())
            self.assertEqual(
                commands[1],
                [
                    "gh",
                    "api",
                    "--paginate",
                    "--slurp",
                    f"repos/{env['TARGET_REPO']}/commits/{env['TARGET_SHA']}/check-runs?per_page=100",
                ],
            )
            self.assertIn("OK: required CI checks passed", out.getvalue())
            self.assertIn("Lint & Security=#11", out.getvalue())
            self.assertIn("Build & Test=#12", out.getvalue())
            self.assertIn("Formal Verify=#13", out.getvalue())
            self.assertEqual(gh_output.read_text(encoding="utf-8"), "tag=v1.2.3\nbuild_number=15\n")

    def test_evaluates_rerun_by_latest_id_regardless_of_order(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
            env = self._base_env()
            # Newer success (id=200) appears before older failure (id=100).
            pages = [
                {
                    "check_runs": [
                        _check_run(200, "Build & Test", "completed", "success"),
                        _check_run(100, "Build & Test", "completed", "failure"),
                        _check_run(150, "Lint & Security", "completed", "success"),
                        _check_run(160, "Formal Verify", "completed", "success"),
                    ]
                }
            ]
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.main(
                    ["preflight"],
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
                            ]
                        }
                    ]
                    err2 = io.StringIO()
                    with redirect_stdout(io.StringIO()), redirect_stderr(err2):
                        code2 = release.main(
                            ["preflight"],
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
                gh_output = root / "github-output.txt"
                pages = [
                    {
                        "check_runs": [
                            _check_run(11, "Lint & Security", "completed", "success"),
                            _check_run(12, "Build & Test", status, None),
                            _check_run(13, "Formal Verify", "completed", "success"),
                        ]
                    }
                ]
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.main(
                        ["preflight"],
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
                pages = [
                    {
                        "check_runs": [
                            _check_run(11, "Lint & Security", "completed", conclusion),
                            _check_run(12, "Build & Test", "completed", "success"),
                            _check_run(13, "Formal Verify", "completed", "success"),
                        ]
                    }
                ]
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.main(
                        ["preflight"],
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
            missing_one = [
                {
                    "check_runs": [
                        _check_run(11, "Lint & Security", "completed", "success"),
                        _check_run(12, "Build & Test", "completed", "success"),
                    ]
                }
            ]
            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ=self._base_env(),
                    runner=_make_preflight_runner(api_stdout=json.dumps(missing_one)),
                )
            self.assertEqual(code, 1)
            self.assertIn("Formal Verify: missing", err.getvalue())

            empty_pages = [{"check_runs": []}]
            err2 = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err2):
                code2 = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ=self._base_env(),
                    runner=_make_preflight_runner(api_stdout=json.dumps(empty_pages)),
                )
            self.assertEqual(code2, 1)
            for name in release.REQUIRED_CI_CHECKS:
                self.assertIn(f"{name}: missing", err2.getvalue())

    def test_fails_when_target_repo_or_sha_missing_in_production(self) -> None:
        for missing_key in ("TARGET_REPO", "TARGET_SHA"):
            with self.subTest(missing_key=missing_key), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                _write_plist(root / "Resources" / "Info.plist", "1.2.3", "15")
                env = self._base_env()
                del env[missing_key]
                err = io.StringIO()
                with redirect_stdout(io.StringIO()), redirect_stderr(err):
                    code = release.main(
                        ["preflight"],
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
            err = io.StringIO()
            with redirect_stdout(io.StringIO()), redirect_stderr(err):
                code = release.main(
                    ["preflight"],
                    root_dir=root,
                    environ=self._base_env(),
                    runner=_make_preflight_runner(api_returncode=1, api_stderr="HTTP 403: Resource not accessible"),
                )
            self.assertEqual(code, 1)
            self.assertIn("exit code 1", err.getvalue())
            self.assertIn("HTTP 403: Resource not accessible", err.getvalue())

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
                    release.evaluate_required_ci_checks(runs)

    def test_required_ci_checks_match_ci_workflow_job_names(self) -> None:
        workflows_dir = Path(__file__).resolve().parent.parent.parent / ".github" / "workflows"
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

        self.assertGreater(len(job_names), 0)
        for check_name in release.REQUIRED_CI_CHECKS:
            with self.subTest(check_name=check_name):
                self.assertIn(check_name, job_names)


class PackageAndChecksumTests(unittest.TestCase):
    def test_package_rejects_non_arm64(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            with redirect_stderr(err):
                code = release.main(
                    ["package"],
                    root_dir=Path(tmp),
                    environ={"TAG": "v1.0.0"},
                    machine_fn=lambda: "x86_64",
                )
            self.assertEqual(code, 1)
            self.assertIn("Apple Silicon (arm64)", err.getvalue())

    def test_package_creates_checksum_and_verify_checksum_succeeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "build" / "Phaslit.app").mkdir(parents=True)
            gh_output = root / "github-output.txt"
            payload = b"fake-zip-archive-bytes"
            expected_digest = hashlib.sha256(payload).hexdigest()

            def fake_ditto(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                self.assertEqual(cmd[0], "ditto")
                Path(cmd[-1]).write_bytes(payload)
                return subprocess.CompletedProcess(cmd, 0)

            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = release.main(
                    ["package"],
                    root_dir=root,
                    environ={"TAG": "v1.2.3", "GITHUB_OUTPUT": str(gh_output)},
                    runner=fake_ditto,
                    machine_fn=lambda: "arm64",
                )

            self.assertEqual(code, 0, msg=err.getvalue())
            archive_name = "Phaslit-v1.2.3-macos-arm64.zip"
            checksum_name = f"{archive_name}.sha256"
            checksum_content = (root / "dist" / checksum_name).read_text(encoding="utf-8")
            self.assertEqual(checksum_content, f"{expected_digest}  {archive_name}\n")
            self.assertEqual(
                gh_output.read_text(encoding="utf-8"),
                f"archive_name={archive_name}\nchecksum_name={checksum_name}\narchive_sha256={expected_digest}\n",
            )

            # Verify checksum subcommand passes with matching values
            verify_out = io.StringIO()
            with redirect_stdout(verify_out):
                verify_code = release.main(
                    ["verify-checksum"],
                    root_dir=root,
                    environ={
                        "ARCHIVE_NAME": archive_name,
                        "CHECKSUM_NAME": checksum_name,
                        "EXPECTED_SHA256": expected_digest,
                    },
                )
            self.assertEqual(verify_code, 0)

            # Mismatched EXPECTED_SHA256 fails
            mismatch_err = io.StringIO()
            with redirect_stderr(mismatch_err):
                bad_code = release.main(
                    ["verify-checksum"],
                    root_dir=root,
                    environ={
                        "ARCHIVE_NAME": archive_name,
                        "CHECKSUM_NAME": checksum_name,
                        "EXPECTED_SHA256": "0" * 64,
                    },
                )
            self.assertEqual(bad_code, 1)
            self.assertIn("does not match build digest", mismatch_err.getvalue())


class PublishTests(unittest.TestCase):
    def _base_env(self) -> dict[str, str]:
        return {
            "TARGET_REPO": "shota-kamezawa/phaslit",
            "TARGET_SHA": "deadbeef" * 5,
            "TAG": "v1.2.3",
            "BUILD_NUMBER": "12",
            "ARCHIVE_NAME": "Phaslit-v1.2.3-macos-arm64.zip",
            "CHECKSUM_NAME": "Phaslit-v1.2.3-macos-arm64.zip.sha256",
        }

    def test_fails_when_release_or_remote_tag_already_exists(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self._base_env()

            def existing_release(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="exists", stderr="")
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            err = io.StringIO()
            with redirect_stderr(err):
                code = release.main(["publish"], root_dir=root, environ=env, runner=existing_release)
            self.assertEqual(code, 1)
            self.assertIn("GitHub Release v1.2.3 already exists", err.getvalue())

            def existing_tag(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                if cmd[:2] == ["gh", "api"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="{}", stderr="")
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            err2 = io.StringIO()
            with redirect_stderr(err2):
                code2 = release.main(["publish"], root_dir=root, environ=env, runner=existing_tag)
            self.assertEqual(code2, 1)
            self.assertIn("Remote tag v1.2.3 already exists", err2.getvalue())

    def test_creates_release_with_expected_notes_and_assets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self._base_env()
            commands: list[list[str]] = []

            def fake_gh(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
                commands.append(cmd)
                if cmd[:3] in (
                    ["gh", "release", "view"],
                    ["gh", "api", "repos/shota-kamezawa/phaslit/git/ref/tags/v1.2.3"],
                ):
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="not found")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            code = release.main(["publish"], root_dir=root, environ=env, runner=fake_gh)
            self.assertEqual(code, 0)
            self.assertEqual(len(commands), 3)
            create_cmd = commands[2]
            self.assertEqual(create_cmd[:4], ["gh", "release", "create", "v1.2.3"])
            notes_index = create_cmd.index("--notes") + 1
            notes = create_cmd[notes_index]
            self.assertIn("ビルド番号: `12`", notes)
            self.assertIn("shasum -a 256 -c Phaslit-v1.2.3-macos-arm64.zip.sha256", notes)
            self.assertIn(
                "gh attestation verify Phaslit-v1.2.3-macos-arm64.zip --repo shota-kamezawa/phaslit",
                notes,
            )
            self.assertEqual(
                create_cmd[-2:],
                [
                    str(root / "dist" / "Phaslit-v1.2.3-macos-arm64.zip"),
                    str(root / "dist" / "Phaslit-v1.2.3-macos-arm64.zip.sha256"),
                ],
            )


if __name__ == "__main__":
    unittest.main()
