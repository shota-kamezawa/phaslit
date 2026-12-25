from __future__ import annotations

import hashlib
import io
import plistlib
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

            def fake_runner(cmd: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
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
            self.assertEqual(
                gh_output.read_text(encoding="utf-8"),
                "tag=v1.0.0\nbuild_number=7\n",
            )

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
