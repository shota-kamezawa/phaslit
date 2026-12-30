from __future__ import annotations

import unittest
from dataclasses import dataclass
from typing import Any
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


@dataclass(frozen=True)
class WrapperDelegationCase:
    label: str
    module: Any
    target_attr: str
    environ: dict[str, str]
    expected_args: tuple[Any, ...]
    expected_kwargs: dict[str, Any]


class ThinTaskEntrypointTests(unittest.TestCase):
    def test_test_default_delegates_usage_env(self) -> None:
        # Given
        env = {
            "usage_sanitizer": "tsan",
            "usage_filter": "Foo",
            "usage_skip": "Bar",
            "usage_scratch_path": ".build/custom",
        }

        with mock.patch.object(test_default, "run_swift_tests", return_value=0) as patched:
            # When
            code = test_default.main(environ=env)

            # Then
            self.assertEqual(code, 0)
            patched.assert_called_once_with(
                sanitizer="tsan",
                filters=["Foo"],
                skips=["Bar"],
                scratch_path=".build/custom",
                environ=env,
            )

    def test_check_release_version_delegates_to_run_verify_version(self) -> None:
        # Given
        env = {"usage_version": "1.2.3", "usage_info_plist": "Resources/Info.plist"}

        with mock.patch.object(check_release_version, "run_verify_version", return_value=0) as patched:
            # When
            code = check_release_version.main(environ=env)

            # Then
            self.assertEqual(code, 0)
            patched.assert_called_once_with("1.2.3", info_plist="Resources/Info.plist")

    def test_ci_wrappers_delegate_directly(self) -> None:
        # Given
        hash_env = {"GITHUB_OUTPUT": "github-output.txt"}
        mtime_env = {"usage_mode": "restore", "usage_manifest": ".build/custom.json"}
        out_env = {"usage_output": "body.md"}
        cases = (
            WrapperDelegationCase(
                label="ci/swift-version-hash",
                module=ci_swift_version_hash,
                target_attr="run_swift_version_hash",
                environ=hash_env,
                expected_args=(),
                expected_kwargs={"environ": hash_env},
            ),
            WrapperDelegationCase(
                label="ci/source-mtimes",
                module=ci_source_mtimes,
                target_attr="run_source_mtimes",
                environ=mtime_env,
                expected_args=("restore",),
                expected_kwargs={"manifest_path": ".build/custom.json"},
            ),
            WrapperDelegationCase(
                label="ci/prepare-mise-update-pr",
                module=ci_prepare_mise,
                target_attr="run_prepare_mise_update_pr",
                environ=out_env,
                expected_args=(),
                expected_kwargs={"output_path": "body.md", "environ": out_env},
            ),
            WrapperDelegationCase(
                label="ci/prepare-dprint-update-pr",
                module=ci_prepare_dprint,
                target_attr="run_prepare_dprint_update_pr",
                environ=out_env,
                expected_args=(),
                expected_kwargs={"output_path": "body.md", "environ": out_env},
            ),
        )

        for case in cases:
            with (
                self.subTest(case=case.label),
                mock.patch.object(case.module, case.target_attr, return_value=0) as patched,
            ):
                # When
                code = case.module.main(environ=case.environ)

                # Then
                self.assertEqual(code, 0)
                patched.assert_called_once_with(*case.expected_args, **case.expected_kwargs)

    def test_release_wrappers_delegate_directly(self) -> None:
        # Given
        tag_env = {"TAG": "v1.0.0"}
        dist_env = {"usage_dist_dir": "dist"}
        cases = (
            WrapperDelegationCase(
                label="release/preflight",
                module=release_preflight,
                target_attr="run_preflight",
                environ=tag_env,
                expected_args=(),
                expected_kwargs={"environ": tag_env},
            ),
            WrapperDelegationCase(
                label="release/package",
                module=release_package,
                target_attr="run_package",
                environ=tag_env,
                expected_args=(),
                expected_kwargs={"environ": tag_env},
            ),
            WrapperDelegationCase(
                label="release/verify-checksum",
                module=release_verify_checksum,
                target_attr="run_verify_checksum",
                environ=dist_env,
                expected_args=(),
                expected_kwargs={"dist_dir": "dist", "environ": dist_env},
            ),
            WrapperDelegationCase(
                label="release/publish",
                module=release_publish,
                target_attr="run_publish",
                environ=dist_env,
                expected_args=(),
                expected_kwargs={"dist_dir": "dist", "environ": dist_env},
            ),
        )

        for case in cases:
            with (
                self.subTest(case=case.label),
                mock.patch.object(case.module, case.target_attr, return_value=0) as patched,
            ):
                # When
                code = case.module.main(environ=case.environ)

                # Then
                self.assertEqual(code, 0)
                patched.assert_called_once_with(*case.expected_args, **case.expected_kwargs)


if __name__ == "__main__":
    unittest.main()
