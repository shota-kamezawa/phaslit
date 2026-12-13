"""Unit tests for scripts/create-mise-update-pr.py."""

from __future__ import annotations

import base64
import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from typing import Sequence

from _loader import load_script_module

mod = load_script_module("create_mise_update_pr", "create-mise-update-pr.py")

BASE_SHA = "1" * 40
NEW_COMMIT_SHA = "2" * 40
OTHER_SHA = "3" * 40
TOML_BLOB_OID = "a" * 40
LOCK_BLOB_OID = "b" * 40
OLD_LOCK_BLOB_OID = "c" * 40


class RecordingRunner:
    """Fake git/gh command runner that records calls and returns scripted responses."""

    def __init__(self, handlers: list[tuple[Sequence[str], mod.CommandResult | Exception]]):
        self._handlers = list(handlers)
        self.calls: list[tuple[list[str], str | None]] = []

    def __call__(
        self,
        args: Sequence[str],
        input_text: str | None = None,
        cwd: Path | None = None,
    ) -> mod.CommandResult:
        del cwd
        args_list = list(args)
        self.calls.append((args_list, input_text))
        if not self._handlers:
            raise AssertionError(f"Unexpected command call: {args_list}")
        expected_prefix, outcome = self._handlers.pop(0)
        if args_list[: len(expected_prefix)] != list(expected_prefix):
            raise AssertionError(
                f"Expected command starting with {list(expected_prefix)}, got {args_list}"
            )
        if isinstance(outcome, Exception):
            raise outcome
        return outcome

    def assert_all_consumed(self) -> None:
        if self._handlers:
            remaining = [list(prefix) for prefix, _ in self._handlers]
            raise AssertionError(f"Unconsumed command handlers: {remaining}")


def ok(stdout: str = "") -> mod.CommandResult:
    return mod.CommandResult(returncode=0, stdout=stdout, stderr="")


def fail(stderr: str = "boom", returncode: int = 1) -> mod.CommandResult:
    return mod.CommandResult(returncode=returncode, stdout="", stderr=stderr)


def make_branch_query_response(
    *,
    exists: bool,
    head_oid: str = OTHER_SHA,
    parent_oids: Sequence[str] = (BASE_SHA,),
    toml_oid: str | None = TOML_BLOB_OID,
    lock_oid: str | None = LOCK_BLOB_OID,
) -> str:
    if not exists:
        return json.dumps({"data": {"repository": {"ref": None, "file0": None, "file1": None}}})
    return json.dumps(
        {
            "data": {
                "repository": {
                    "ref": {
                        "target": {
                            "oid": head_oid,
                            "parents": {"nodes": [{"oid": oid} for oid in parent_oids]},
                        }
                    },
                    "file0": {"oid": toml_oid} if toml_oid else None,
                    "file1": {"oid": lock_oid} if lock_oid else None,
                }
            }
        }
    )


def make_create_commit_response(
    *,
    oid: str = NEW_COMMIT_SHA,
    is_valid: bool = True,
    state: str = "VALID",
) -> str:
    return json.dumps(
        {
            "data": {
                "createCommitOnBranch": {
                    "commit": {
                        "oid": oid,
                        "url": f"https://github.com/owner/repo/commit/{oid}",
                        "signature": {
                            "isValid": is_valid,
                            "state": state,
                            "wasSignedByGitHub": is_valid,
                        },
                    }
                }
            }
        }
    )


class CreateOrUpdatePRTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self._tmpdir.name)
        (self.root / "mise.toml").write_text("[tools]\njactionlint = \"2.7.0\"\n", encoding="utf-8")
        (self.root / "mise.lock").write_text("lock-content\n", encoding="utf-8")
        self.body_file = self.root / "pr-body.md"
        self.body_file.write_text("## 概要\n\nupdated body\n", encoding="utf-8")

    def tearDown(self) -> None:
        self._tmpdir.cleanup()

    def test_skips_when_no_diff(self) -> None:
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only", "--", "mise.toml", "mise.lock"], ok("")),
                (
                    ["git", "ls-files", "--others", "--exclude-standard", "--", "mise.toml", "mise.lock"],
                    ok(""),
                ),
            ]
        )

        with contextlib.redirect_stdout(io.StringIO()):
            outcome = mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.root / "nonexistent-body.md",
                root=self.root,
                runner=runner,
            )

        self.assertEqual(outcome, "skipped")
        runner.assert_all_consumed()

    def test_creates_branch_signed_commit_and_new_pr(self) -> None:
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.toml\nmise.lock\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_branch_query_response(exists=False))),
                (["gh", "pr", "list"], ok("[]")),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_create_commit_response())),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "DELETE",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools-tmp-fixed123",
                    ],
                    ok(""),
                ),
                (["gh", "pr", "create"], ok("https://github.com/owner/repo/pull/99\n")),
            ]
        )

        with contextlib.redirect_stdout(io.StringIO()):
            outcome = mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
                temp_suffix_factory=lambda: "fixed123",
            )

        self.assertEqual(outcome, "created")
        runner.assert_all_consumed()

        # Verify temp ref creation payload
        tmp_ref_payload = json.loads(runner.calls[7][1] or "")
        self.assertEqual(
            tmp_ref_payload,
            {"ref": "refs/heads/chore/update-mise-tools-tmp-fixed123", "sha": BASE_SHA},
        )

        # Verify createCommitOnBranch mutation payload and Base64 contents
        commit_payload = json.loads(runner.calls[8][1] or "")
        commit_input = commit_payload["variables"]["input"]
        self.assertEqual(
            commit_input["branch"],
            {
                "repositoryNameWithOwner": "owner/repo",
                "branchName": "chore/update-mise-tools-tmp-fixed123",
            },
        )
        self.assertEqual(commit_input["expectedHeadOid"], BASE_SHA)
        self.assertEqual(
            commit_input["message"],
            {"headline": "chore: mise 管理ツールのバージョンを更新"},
        )
        additions = commit_input["fileChanges"]["additions"]
        self.assertEqual([item["path"] for item in additions], ["mise.toml", "mise.lock"])
        self.assertEqual(
            base64.b64decode(additions[0]["contents"]).decode("utf-8"),
            "[tools]\njactionlint = \"2.7.0\"\n",
        )
        self.assertEqual(
            base64.b64decode(additions[1]["contents"]).decode("utf-8"),
            "lock-content\n",
        )

        # Verify target branch creation uses the signed commit OID
        target_ref_payload = json.loads(runner.calls[9][1] or "")
        self.assertEqual(
            target_ref_payload,
            {"ref": "refs/heads/chore/update-mise-tools", "sha": NEW_COMMIT_SHA},
        )

    def test_updates_existing_branch_and_existing_open_pr_atomically(self) -> None:
        existing_pr_json = json.dumps(
            [
                {
                    "number": 43,
                    "title": "chore: mise 管理ツールのバージョンを更新",
                    "body": "## 概要\n\nold body",
                    "url": "https://github.com/owner/repo/pull/43",
                }
            ]
        )
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.lock\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (
                    ["gh", "api", "graphql", "--input", "-"],
                    ok(
                        make_branch_query_response(
                            exists=True,
                            parent_oids=(BASE_SHA,),
                            toml_oid=TOML_BLOB_OID,
                            lock_oid=OLD_LOCK_BLOB_OID,
                        )
                    ),
                ),
                (["gh", "pr", "list"], ok(existing_pr_json)),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_create_commit_response())),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "PATCH",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools",
                    ],
                    ok("{}"),
                ),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "DELETE",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools-tmp-abc",
                    ],
                    ok(""),
                ),
                (["gh", "pr", "edit", "43"], ok("https://github.com/owner/repo/pull/43\n")),
            ]
        )

        with contextlib.redirect_stdout(io.StringIO()):
            outcome = mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
                temp_suffix_factory=lambda: "abc",
            )

        self.assertEqual(outcome, "updated")
        runner.assert_all_consumed()

        # Only changed file (mise.lock) is sent in fileChanges.additions
        commit_payload = json.loads(runner.calls[8][1] or "")
        additions = commit_payload["variables"]["input"]["fileChanges"]["additions"]
        self.assertEqual([item["path"] for item in additions], ["mise.lock"])

        # Target branch is updated with PATCH force=true directly to the new signed commit
        patch_payload = json.loads(runner.calls[9][1] or "")
        self.assertEqual(patch_payload, {"sha": NEW_COMMIT_SHA, "force": True})

    def test_idempotent_noop_when_remote_branch_and_pr_already_match(self) -> None:
        existing_pr_json = json.dumps(
            [
                {
                    "number": 43,
                    "title": "chore: mise 管理ツールのバージョンを更新",
                    "body": "## 概要\r\n\r\nupdated body",
                    "url": "https://github.com/owner/repo/pull/43",
                }
            ]
        )
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.toml\nmise.lock\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (
                    ["gh", "api", "graphql", "--input", "-"],
                    ok(
                        make_branch_query_response(
                            exists=True,
                            parent_oids=(OTHER_SHA, BASE_SHA),
                            toml_oid=TOML_BLOB_OID,
                            lock_oid=LOCK_BLOB_OID,
                        )
                    ),
                ),
                (["gh", "pr", "list"], ok(existing_pr_json)),
            ]
        )

        with contextlib.redirect_stdout(io.StringIO()):
            outcome = mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
            )

        self.assertEqual(outcome, "up-to-date")
        runner.assert_all_consumed()

    def test_recreates_commit_when_base_branch_advanced(self) -> None:
        existing_pr_json = json.dumps(
            [
                {
                    "number": 43,
                    "title": "chore: mise 管理ツールのバージョンを更新",
                    "body": "## 概要\n\nupdated body\n",
                    "url": "https://github.com/owner/repo/pull/43",
                }
            ]
        )
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.toml\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (
                    ["gh", "api", "graphql", "--input", "-"],
                    ok(
                        make_branch_query_response(
                            exists=True,
                            parent_oids=(OTHER_SHA,),
                            toml_oid=TOML_BLOB_OID,
                            lock_oid=LOCK_BLOB_OID,
                        )
                    ),
                ),
                (["gh", "pr", "list"], ok(existing_pr_json)),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_create_commit_response())),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "PATCH",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools",
                    ],
                    ok("{}"),
                ),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "DELETE",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools-tmp-rebase",
                    ],
                    ok(""),
                ),
            ]
        )

        with contextlib.redirect_stdout(io.StringIO()):
            outcome = mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
                temp_suffix_factory=lambda: "rebase",
            )

        self.assertEqual(outcome, "updated-branch")
        runner.assert_all_consumed()

    def test_cleans_up_temp_branch_when_commit_fails_or_unsigned(self) -> None:
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.toml\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_branch_query_response(exists=False))),
                (["gh", "pr", "list"], ok("[]")),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (
                    ["gh", "api", "graphql", "--input", "-"],
                    ok(make_create_commit_response(is_valid=False, state="UNSIGNED")),
                ),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "DELETE",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools-tmp-err",
                    ],
                    ok(""),
                ),
            ]
        )

        with self.assertRaisesRegex(mod.UpdateMisePRError, "valid GitHub signature"):
            mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
                temp_suffix_factory=lambda: "err",
            )

        runner.assert_all_consumed()

    def test_rejects_graphql_errors_and_cleans_up_temp_branch(self) -> None:
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.toml\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_branch_query_response(exists=False))),
                (["gh", "pr", "list"], ok("[]")),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (
                    ["gh", "api", "graphql", "--input", "-"],
                    ok(json.dumps({"errors": [{"message": "Expected head oid mismatch"}]})),
                ),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "DELETE",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools-tmp-gql",
                    ],
                    fail("already deleted"),
                ),
            ]
        )

        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaisesRegex(
            mod.UpdateMisePRError, "Expected head oid mismatch"
        ):
            mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
                temp_suffix_factory=lambda: "gql",
            )

        self.assertIn("failed to delete temporary branch", stderr.getvalue())

        runner.assert_all_consumed()

    def test_validation_errors(self) -> None:
        runner = RecordingRunner([])
        with self.assertRaisesRegex(mod.UpdateMisePRError, "Invalid --repo"):
            mod.create_or_update_pr(
                repo="invalid",
                base="main",
                head="chore/update-mise-tools",
                commit_message="msg",
                title="title",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
            )

        with self.assertRaisesRegex(mod.UpdateMisePRError, "must differ"):
            mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="main",
                commit_message="msg",
                title="title",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
            )

    def test_updates_stale_branch_and_creates_pr_when_no_open_pr(self) -> None:
        runner = RecordingRunner(
            [
                (["git", "diff", "--name-only"], ok("mise.toml\n")),
                (["git", "ls-files", "--others"], ok("")),
                (["git", "rev-parse", "HEAD"], ok(f"{BASE_SHA}\n")),
                (["git", "hash-object", "mise.toml"], ok(f"{TOML_BLOB_OID}\n")),
                (["git", "hash-object", "mise.lock"], ok(f"{LOCK_BLOB_OID}\n")),
                (
                    ["gh", "api", "graphql", "--input", "-"],
                    ok(
                        make_branch_query_response(
                            exists=True,
                            parent_oids=(OTHER_SHA,),
                            toml_oid=TOML_BLOB_OID,
                            lock_oid=OLD_LOCK_BLOB_OID,
                        )
                    ),
                ),
                (["gh", "pr", "list"], ok("[]")),
                (["gh", "api", "--method", "POST", "repos/owner/repo/git/refs"], ok("{}")),
                (["gh", "api", "graphql", "--input", "-"], ok(make_create_commit_response())),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "PATCH",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools",
                    ],
                    ok("{}"),
                ),
                (
                    [
                        "gh",
                        "api",
                        "--method",
                        "DELETE",
                        "repos/owner/repo/git/refs/heads/chore/update-mise-tools-tmp-stale",
                    ],
                    ok(""),
                ),
                (["gh", "pr", "create"], ok("https://github.com/owner/repo/pull/100\n")),
            ]
        )

        with contextlib.redirect_stdout(io.StringIO()):
            outcome = mod.create_or_update_pr(
                repo="owner/repo",
                base="main",
                head="chore/update-mise-tools",
                commit_message="chore: mise 管理ツールのバージョンを更新",
                title="chore: mise 管理ツールのバージョンを更新",
                body_file=self.body_file,
                root=self.root,
                runner=runner,
                temp_suffix_factory=lambda: "stale",
            )

        self.assertEqual(outcome, "created")
        runner.assert_all_consumed()

    def test_main_returns_nonzero_on_validation_error(self) -> None:
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            exit_code = mod.main(
                [
                    "--repo",
                    "invalid-repo",
                    "--base",
                    "main",
                    "--body-file",
                    str(self.body_file),
                    "--root",
                    str(self.root),
                ]
            )
        self.assertEqual(exit_code, 1)
        self.assertIn("Invalid --repo format", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
