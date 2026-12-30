from __future__ import annotations

import unittest
from unittest import mock

from _loader import load_task_module

test_default = load_task_module("task_test_default", "test/_default.py")
check_release_version = load_task_module("task_check_release_version", "check/release-version.py")
ci_swift_version_hash = load_task_module("task_ci_swift_version_hash", "ci/swift-version-hash.py")
ci_source_mtimes = load_task_module("task_ci_source_mtimes", "ci/source-mtimes.py")
ci_prepare_mise = load_task_module("task_ci_prepare_mise", "ci/prepare-mise-update-pr.py")
ci_prepare_dprint = load_task_module("task_ci_prepare_dprint", "ci/prepare-dprint-update-pr.py")
release_preflight = load_task_module("task_release_preflight", "release/preflight.py")
release_package = load_task_module("task_release_package", "release/package.py")
release_verify_checksum = load_task_module("task_release_verify_checksum", "release/verify-checksum.py")
release_publish = load_task_module("task_release_publish", "release/publish.py")


class ThinTaskEntrypointTests(unittest.TestCase):
    def test_test_default_delegates_usage_env(self) -> None:
        env = {
            "usage_sanitizer": "tsan",
            "usage_filter": "Foo",
            "usage_skip": "Bar",
            "usage_scratch_path": ".build/custom",
        }
        with mock.patch.object(test_default, "run_swift_tests", return_value=0) as patched:
            self.assertEqual(test_default.main(environ=env), 0)
            patched.assert_called_once_with(
                sanitizer="tsan",
                filters=["Foo"],
                skips=["Bar"],
                scratch_path=".build/custom",
                environ=env,
            )

    def test_check_release_version_delegates_to_run_verify_version(self) -> None:
        env = {"usage_version": "1.2.3", "usage_info_plist": "Resources/Info.plist"}
        with mock.patch.object(check_release_version, "run_verify_version", return_value=0) as patched:
            self.assertEqual(check_release_version.main(environ=env), 0)
            patched.assert_called_once_with("1.2.3", info_plist="Resources/Info.plist")

    def test_ci_wrappers_delegate_directly(self) -> None:
        env = {"GITHUB_OUTPUT": "github-output.txt"}
        with mock.patch.object(ci_swift_version_hash, "run_swift_version_hash", return_value=0) as patched:
            self.assertEqual(ci_swift_version_hash.main(environ=env), 0)
            patched.assert_called_once_with(environ=env)

        with mock.patch.object(ci_source_mtimes, "run_source_mtimes", return_value=0) as patched:
            mtime_env = {"usage_mode": "restore", "usage_manifest": ".build/custom.json"}
            self.assertEqual(ci_source_mtimes.main(environ=mtime_env), 0)
            patched.assert_called_once_with("restore", manifest_path=".build/custom.json")

        with mock.patch.object(ci_prepare_mise, "run_prepare_mise_update_pr", return_value=0) as patched:
            out_env = {"usage_output": "body.md"}
            self.assertEqual(ci_prepare_mise.main(environ=out_env), 0)
            patched.assert_called_once_with(output_path="body.md", environ=out_env)

        with mock.patch.object(ci_prepare_dprint, "run_prepare_dprint_update_pr", return_value=0) as patched:
            out_env = {"usage_output": "body.md"}
            self.assertEqual(ci_prepare_dprint.main(environ=out_env), 0)
            patched.assert_called_once_with(output_path="body.md", environ=out_env)

    def test_release_wrappers_delegate_directly(self) -> None:
        env = {"TAG": "v1.0.0"}
        with mock.patch.object(release_preflight, "run_preflight", return_value=0) as patched:
            self.assertEqual(release_preflight.main(environ=env), 0)
            patched.assert_called_once_with(environ=env)

        with mock.patch.object(release_package, "run_package", return_value=0) as patched:
            self.assertEqual(release_package.main(environ=env), 0)
            patched.assert_called_once_with(environ=env)

        dist_env = {"usage_dist_dir": "dist"}
        with mock.patch.object(release_verify_checksum, "run_verify_checksum", return_value=0) as patched:
            self.assertEqual(release_verify_checksum.main(environ=dist_env), 0)
            patched.assert_called_once_with(dist_dir="dist", environ=dist_env)

        with mock.patch.object(release_publish, "run_publish", return_value=0) as patched:
            self.assertEqual(release_publish.main(environ=dist_env), 0)
            patched.assert_called_once_with(dist_dir="dist", environ=dist_env)


if __name__ == "__main__":
    unittest.main()
