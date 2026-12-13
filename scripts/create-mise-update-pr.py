#!/usr/bin/env python3
"""Create or update the mise tools update PR with a GitHub-signed commit.

Uses standard runner tools (`git` and `gh`) and GitHub's GraphQL
`createCommitOnBranch` mutation so that every automated commit carries a
GitHub Verified signature satisfying the repository's `required_signatures`
ruleset without relying on third-party GitHub Actions.
"""

from __future__ import annotations

import argparse
import base64
import json
import re
import subprocess
import sys
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Sequence

DEFAULT_HEAD_BRANCH = "chore/update-mise-tools"
DEFAULT_COMMIT_MESSAGE = "chore: mise 管理ツールのバージョンを更新"
DEFAULT_PR_TITLE = "chore: mise 管理ツールのバージョンを更新"
DEFAULT_PATHS = ("mise.toml", "mise.lock")

HEX_SHA_RE = re.compile(r"^[0-9a-f]{40}$")


class UpdateMisePRError(RuntimeError):
    """Raised when git or GitHub API operations fail."""


@dataclass(frozen=True)
class CommandResult:
    returncode: int
    stdout: str
    stderr: str


CommandRunner = Callable[[Sequence[str], str | None, Path | None], CommandResult]


@dataclass(frozen=True)
class BranchState:
    exists: bool
    head_oid: str | None
    parent_oids: tuple[str, ...]
    file_oids: dict[str, str | None]


@dataclass(frozen=True)
class OpenPullRequest:
    number: int
    title: str
    body: str
    url: str


def default_command_runner(
    args: Sequence[str],
    input_text: str | None = None,
    cwd: Path | None = None,
) -> CommandResult:
    completed = subprocess.run(
        list(args),
        input=input_text,
        cwd=str(cwd) if cwd is not None else None,
        text=True,
        capture_output=True,
        check=False,
    )
    return CommandResult(
        returncode=completed.returncode,
        stdout=completed.stdout,
        stderr=completed.stderr,
    )


def run_checked(
    runner: CommandRunner,
    args: Sequence[str],
    *,
    input_text: str | None = None,
    cwd: Path | None = None,
) -> str:
    result = runner(args, input_text, cwd)
    if result.returncode != 0:
        cmd_str = " ".join(args)
        detail = result.stderr.strip() or result.stdout.strip()
        raise UpdateMisePRError(
            f"Command failed (exit {result.returncode}): {cmd_str}\n{detail}".rstrip()
        )
    return result.stdout


def split_repo(repo: str) -> tuple[str, str]:
    parts = repo.split("/")
    if len(parts) != 2 or not parts[0] or not parts[1]:
        raise UpdateMisePRError(f"Invalid --repo format (expected owner/name): {repo!r}")
    return parts[0], parts[1]


def normalize_pr_body(body: str) -> str:
    return body.replace("\r\n", "\n").strip()


def detect_changed_paths(
    runner: CommandRunner,
    root: Path,
    paths: Sequence[str],
) -> list[str]:
    diff_out = run_checked(
        runner,
        ["git", "diff", "--name-only", "--", *paths],
        cwd=root,
    )
    untracked_out = run_checked(
        runner,
        ["git", "ls-files", "--others", "--exclude-standard", "--", *paths],
        cwd=root,
    )
    changed_set = {
        line.strip()
        for line in (diff_out.splitlines() + untracked_out.splitlines())
        if line.strip()
    }
    return [path for path in paths if path in changed_set]


def get_base_sha(runner: CommandRunner, root: Path) -> str:
    sha = run_checked(runner, ["git", "rev-parse", "HEAD"], cwd=root).strip()
    if not HEX_SHA_RE.match(sha):
        raise UpdateMisePRError(f"Unexpected HEAD SHA from git rev-parse: {sha!r}")
    return sha


def get_local_blob_oids(
    runner: CommandRunner,
    root: Path,
    paths: Sequence[str],
) -> dict[str, str]:
    oids: dict[str, str] = {}
    for rel_path in paths:
        file_path = root / rel_path
        if not file_path.is_file():
            raise UpdateMisePRError(f"Target file does not exist: {file_path}")
        oid = run_checked(runner, ["git", "hash-object", rel_path], cwd=root).strip()
        if not HEX_SHA_RE.match(oid):
            raise UpdateMisePRError(f"Unexpected blob OID for {rel_path}: {oid!r}")
        oids[rel_path] = oid
    return oids


def run_graphql(
    runner: CommandRunner,
    query: str,
    variables: dict[str, object],
    *,
    cwd: Path | None = None,
) -> dict[str, object]:
    payload = json.dumps({"query": query, "variables": variables})
    raw = run_checked(
        runner,
        ["gh", "api", "graphql", "--input", "-"],
        input_text=payload,
        cwd=cwd,
    )
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise UpdateMisePRError(f"Failed to decode GraphQL response JSON: {exc}") from exc
    if not isinstance(parsed, dict):
        raise UpdateMisePRError(f"Unexpected GraphQL response type: {type(parsed).__name__}")
    errors = parsed.get("errors")
    if errors:
        raise UpdateMisePRError(f"GraphQL API returned errors: {json.dumps(errors, ensure_ascii=False)}")
    data = parsed.get("data")
    if not isinstance(data, dict):
        raise UpdateMisePRError("GraphQL response missing 'data' object")
    return data


def fetch_branch_state(
    runner: CommandRunner,
    *,
    repo: str,
    branch: str,
    paths: Sequence[str],
    cwd: Path | None = None,
) -> BranchState:
    owner, name = split_repo(repo)
    qualified_name = f"refs/heads/{branch}"

    var_decls = ["$owner: String!", "$name: String!", "$qualifiedName: String!"]
    object_fields = []
    variables: dict[str, object] = {
        "owner": owner,
        "name": name,
        "qualifiedName": qualified_name,
    }
    for idx, rel_path in enumerate(paths):
        var_name = f"expr{idx}"
        var_decls.append(f"${var_name}: String!")
        object_fields.append(f"file{idx}: object(expression: ${var_name}) {{ oid }}")
        variables[var_name] = f"{qualified_name}:{rel_path}"

    query = (
        f"query({', '.join(var_decls)}) {{ "
        "repository(owner: $owner, name: $name) { "
        "ref(qualifiedName: $qualifiedName) { "
        "target { oid ... on Commit { parents(first: 2) { nodes { oid } } } } "
        "} "
        f"{' '.join(object_fields)} "
        "} }"
    )

    data = run_graphql(runner, query, variables, cwd=cwd)
    repo_data = data.get("repository")
    if not isinstance(repo_data, dict):
        raise UpdateMisePRError(f"Repository not found in GraphQL response: {repo}")

    ref_data = repo_data.get("ref")
    if ref_data is None:
        return BranchState(exists=False, head_oid=None, parent_oids=(), file_oids={})
    if not isinstance(ref_data, dict):
        raise UpdateMisePRError("Unexpected 'ref' payload in GraphQL response")

    target = ref_data.get("target")
    if not isinstance(target, dict) or not isinstance(target.get("oid"), str):
        raise UpdateMisePRError("Unexpected 'ref.target' payload in GraphQL response")

    parents_nodes = (target.get("parents") or {}).get("nodes") or []
    parent_oids = tuple(
        node["oid"]
        for node in parents_nodes
        if isinstance(node, dict) and isinstance(node.get("oid"), str)
    )

    file_oids: dict[str, str | None] = {}
    for idx, rel_path in enumerate(paths):
        obj = repo_data.get(f"file{idx}")
        if isinstance(obj, dict) and isinstance(obj.get("oid"), str):
            file_oids[rel_path] = obj["oid"]
        else:
            file_oids[rel_path] = None

    return BranchState(
        exists=True,
        head_oid=target["oid"],
        parent_oids=parent_oids,
        file_oids=file_oids,
    )


def find_open_pr(
    runner: CommandRunner,
    *,
    repo: str,
    head: str,
    base: str,
    cwd: Path | None = None,
) -> OpenPullRequest | None:
    raw = run_checked(
        runner,
        [
            "gh",
            "pr",
            "list",
            "--repo",
            repo,
            "--head",
            head,
            "--base",
            base,
            "--state",
            "open",
            "--json",
            "number,title,body,url",
        ],
        cwd=cwd,
    )
    try:
        items = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise UpdateMisePRError(f"Failed to decode gh pr list JSON: {exc}") from exc
    if not isinstance(items, list):
        raise UpdateMisePRError("Unexpected gh pr list response format")
    if not items:
        return None
    item = items[0]
    return OpenPullRequest(
        number=int(item["number"]),
        title=str(item.get("title", "")),
        body=str(item.get("body", "")),
        url=str(item.get("url", "")),
    )


def create_ref(
    runner: CommandRunner,
    *,
    repo: str,
    branch: str,
    sha: str,
    cwd: Path | None = None,
) -> None:
    payload = json.dumps({"ref": f"refs/heads/{branch}", "sha": sha})
    run_checked(
        runner,
        ["gh", "api", "--method", "POST", f"repos/{repo}/git/refs", "--input", "-"],
        input_text=payload,
        cwd=cwd,
    )


def force_update_ref(
    runner: CommandRunner,
    *,
    repo: str,
    branch: str,
    sha: str,
    cwd: Path | None = None,
) -> None:
    payload = json.dumps({"sha": sha, "force": True})
    run_checked(
        runner,
        [
            "gh",
            "api",
            "--method",
            "PATCH",
            f"repos/{repo}/git/refs/heads/{branch}",
            "--input",
            "-",
        ],
        input_text=payload,
        cwd=cwd,
    )


def delete_ref(
    runner: CommandRunner,
    *,
    repo: str,
    branch: str,
    cwd: Path | None = None,
) -> None:
    run_checked(
        runner,
        ["gh", "api", "--method", "DELETE", f"repos/{repo}/git/refs/heads/{branch}"],
        cwd=cwd,
    )


def create_signed_commit_on_branch(
    runner: CommandRunner,
    *,
    repo: str,
    branch: str,
    expected_head_oid: str,
    commit_message: str,
    root: Path,
    changed_paths: Sequence[str],
) -> str:
    additions = []
    for rel_path in changed_paths:
        content_bytes = (root / rel_path).read_bytes()
        encoded = base64.b64encode(content_bytes).decode("ascii")
        additions.append({"path": rel_path, "contents": encoded})

    mutation = (
        "mutation($input: CreateCommitOnBranchInput!) { "
        "createCommitOnBranch(input: $input) { "
        "commit { oid url signature { isValid state wasSignedByGitHub } } "
        "} }"
    )
    variables: dict[str, object] = {
        "input": {
            "branch": {
                "repositoryNameWithOwner": repo,
                "branchName": branch,
            },
            "expectedHeadOid": expected_head_oid,
            "message": {
                "headline": commit_message,
            },
            "fileChanges": {
                "additions": additions,
            },
        }
    }

    data = run_graphql(runner, mutation, variables, cwd=root)
    payload = data.get("createCommitOnBranch")
    commit = payload.get("commit") if isinstance(payload, dict) else None
    if not isinstance(commit, dict) or not isinstance(commit.get("oid"), str):
        raise UpdateMisePRError("createCommitOnBranch response missing commit.oid")

    signature = commit.get("signature")
    if not isinstance(signature, dict) or signature.get("isValid") is not True:
        raise UpdateMisePRError(
            f"Created commit {commit['oid']} does not have a valid GitHub signature: {signature!r}"
        )

    return commit["oid"]


def branch_matches_desired_state(
    branch_state: BranchState,
    *,
    base_sha: str,
    local_blob_oids: dict[str, str],
) -> bool:
    if not branch_state.exists:
        return False
    if base_sha not in branch_state.parent_oids:
        return False
    return all(
        branch_state.file_oids.get(path) == oid
        for path, oid in local_blob_oids.items()
    )


def create_or_update_pr(
    *,
    repo: str,
    base: str,
    head: str,
    commit_message: str,
    title: str,
    body_file: Path,
    paths: Sequence[str] = DEFAULT_PATHS,
    root: Path = Path("."),
    runner: CommandRunner = default_command_runner,
    temp_suffix_factory: Callable[[], str] | None = None,
) -> str:
    split_repo(repo)
    if not base or not head:
        raise UpdateMisePRError("--base and --head must be non-empty")
    if base == head:
        raise UpdateMisePRError(f"--head must differ from --base ({base!r})")
    if not paths:
        raise UpdateMisePRError("--paths must specify at least one file")

    changed_paths = detect_changed_paths(runner, root, paths)
    if not changed_paths:
        print(f"No changes in {', '.join(paths)}; skipping branch update and PR creation.")
        return "skipped"

    if not body_file.is_file():
        raise UpdateMisePRError(f"PR body file does not exist: {body_file}")
    body_text = body_file.read_text(encoding="utf-8")

    base_sha = get_base_sha(runner, root)
    local_blob_oids = get_local_blob_oids(runner, root, paths)
    branch_state = fetch_branch_state(runner, repo=repo, branch=head, paths=paths, cwd=root)
    open_pr = find_open_pr(runner, repo=repo, head=head, base=base, cwd=root)

    commit_updated = False
    if branch_matches_desired_state(
        branch_state,
        base_sha=base_sha,
        local_blob_oids=local_blob_oids,
    ):
        print(
            f"Remote branch {head} already matches desired content on {base_sha[:12]}; "
            "skipping commit creation."
        )
    else:
        suffix = (
            temp_suffix_factory()
            if temp_suffix_factory is not None
            else uuid.uuid4().hex[:12]
        )
        tmp_branch = f"{head}-tmp-{suffix}"
        create_ref(runner, repo=repo, branch=tmp_branch, sha=base_sha, cwd=root)
        primary_error: Exception | None = None
        try:
            new_commit_oid = create_signed_commit_on_branch(
                runner,
                repo=repo,
                branch=tmp_branch,
                expected_head_oid=base_sha,
                commit_message=commit_message,
                root=root,
                changed_paths=changed_paths,
            )
            if branch_state.exists:
                force_update_ref(
                    runner,
                    repo=repo,
                    branch=head,
                    sha=new_commit_oid,
                    cwd=root,
                )
            else:
                create_ref(
                    runner,
                    repo=repo,
                    branch=head,
                    sha=new_commit_oid,
                    cwd=root,
                )
            commit_updated = True
            print(f"Updated {head} to signed commit {new_commit_oid[:12]}.")
        except Exception as exc:
            primary_error = exc
            raise
        finally:
            try:
                delete_ref(runner, repo=repo, branch=tmp_branch, cwd=root)
            except Exception as cleanup_exc:
                if primary_error is not None:
                    print(
                        f"Warning: failed to delete temporary branch {tmp_branch}: {cleanup_exc}",
                        file=sys.stderr,
                    )
                else:
                    raise

    if open_pr is not None:
        if open_pr.title == title and normalize_pr_body(open_pr.body) == normalize_pr_body(body_text):
            if commit_updated:
                print(f"Updated branch for existing PR #{open_pr.number} ({open_pr.url}).")
                return "updated-branch"
            print(f"Existing PR #{open_pr.number} is already up to date ({open_pr.url}).")
            return "up-to-date"

        run_checked(
            runner,
            [
                "gh",
                "pr",
                "edit",
                str(open_pr.number),
                "--repo",
                repo,
                "--title",
                title,
                "--body-file",
                str(body_file),
            ],
            cwd=root,
        )
        print(f"Updated existing PR #{open_pr.number} ({open_pr.url}).")
        return "updated"

    pr_url = run_checked(
        runner,
        [
            "gh",
            "pr",
            "create",
            "--repo",
            repo,
            "--base",
            base,
            "--head",
            head,
            "--title",
            title,
            "--body-file",
            str(body_file),
        ],
        cwd=root,
    ).strip()
    print(f"Created PR: {pr_url}")
    return "created"


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Create or update the mise tools update PR with a GitHub-signed commit."
    )
    parser.add_argument("--repo", required=True, help="Repository in owner/name format.")
    parser.add_argument("--base", required=True, help="Base branch name (e.g. main).")
    parser.add_argument(
        "--head",
        default=DEFAULT_HEAD_BRANCH,
        help=f"Head branch name for the update PR (default: {DEFAULT_HEAD_BRANCH}).",
    )
    parser.add_argument(
        "--commit-message",
        default=DEFAULT_COMMIT_MESSAGE,
        help="Commit message headline.",
    )
    parser.add_argument(
        "--title",
        default=DEFAULT_PR_TITLE,
        help="Pull request title.",
    )
    parser.add_argument(
        "--body-file",
        required=True,
        help="Path to markdown file containing the pull request body.",
    )
    parser.add_argument(
        "--paths",
        nargs="+",
        default=list(DEFAULT_PATHS),
        help="Repository-relative file paths to include in the commit.",
    )
    parser.add_argument(
        "--root",
        default=".",
        help="Path to the repository root (default: current directory).",
    )
    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        create_or_update_pr(
            repo=args.repo,
            base=args.base,
            head=args.head,
            commit_message=args.commit_message,
            title=args.title,
            body_file=Path(args.body_file),
            paths=tuple(args.paths),
            root=Path(args.root),
        )
    except UpdateMisePRError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
