#!/usr/bin/env python3
"""Helper subcommands used by GitHub Actions workflows."""

from __future__ import annotations

import hashlib
import os
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

USAGE_TEXT = """\
Usage: python3 scripts/ci-helpers.py <subcommand> [args...]

Subcommands:
  swift-version-hash                          Print `swift --version` and write SHA-256 hash to GITHUB_OUTPUT.
  prepare-mise-update-pr [--output <path>]    Generate PR body for mise updates from `git diff -- mise.toml`.
  prepare-dprint-update-pr [--output <path>]  Generate PR body for dprint updates from `git diff -- dprint.json`.
"""


class CIHelperError(Exception):
    pass


def _render_update_pr_body(
    *,
    summary: str,
    target_file: str,
    empty_diff_note: str,
    diff_output: str,
) -> str:
    """Render a standardized pull request body for automated dependency updates."""
    diff_section = diff_output.rstrip("\n") if diff_output.strip() else empty_diff_note
    return (
        "## 概要\n"
        "\n"
        f"{summary}\n"
        "\n"
        f"### `{target_file}` の差分\n"
        "\n"
        "```diff\n"
        f"{diff_section}\n"
        "```\n"
        "\n"
        "> [!NOTE]\n"
        "> この PR は `GITHUB_TOKEN` で作成されているため、`pull_request` トリガーの CI は承認待ち"
        "（`action_required`）になります。内容を確認後、PR 画面の **Approve and run** から CI を実行してください。\n"
    )


def render_mise_update_pr_body(diff_output: str) -> str:
    return _render_update_pr_body(
        summary=(
            "`mise upgrade --bump --no-global` により `mise.toml` および `mise.lock`"
            "（`linux-x64` / `macos-arm64` / `macos-x64`）を更新しました。"
        ),
        target_file="mise.toml",
        empty_diff_note="(mise.toml に差分はありません。mise.lock のみ更新されました)",
        diff_output=diff_output,
    )


def render_dprint_update_pr_body(diff_output: str) -> str:
    """Render PR body for `dprint config update` changes in `dprint.json`."""
    return _render_update_pr_body(
        summary=(
            "`dprint config update --yes --minimum-dependency-age P3D` により `dprint.json` の"
            "プラグインバージョンおよびチェックサムを更新しました。"
        ),
        target_file="dprint.json",
        empty_diff_note="(dprint.json に差分はありません)",
        diff_output=diff_output,
    )


def compute_swift_version_hash(version_output: str) -> str:
    return hashlib.sha256(version_output.encode("utf-8")).hexdigest()


def cmd_swift_version_hash(
    args: Sequence[str],
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    if args:
        raise CIHelperError(f"swift-version-hash takes no arguments: {' '.join(args)}")

    proc = runner(["swift", "--version"], capture_output=True, text=True)
    if proc.returncode != 0:
        if proc.stderr:
            print(proc.stderr, end="", file=sys.stderr)
        return int(proc.returncode)

    if proc.stdout:
        print(proc.stdout, end="")

    digest = compute_swift_version_hash(proc.stdout)
    github_output = env.get("GITHUB_OUTPUT")
    if github_output:
        with Path(github_output).open("a", encoding="utf-8") as fh:
            fh.write(f"hash={digest}\n")
    return 0


def _cmd_prepare_update_pr(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
    *,
    target_file: str,
    renderer: Callable[[str], str],
) -> int:
    """Generate PR body file from `git diff -- <target_file>`."""
    output_path: Path | None = None
    idx = 0
    while idx < len(args):
        if args[idx] == "--output":
            if idx + 1 >= len(args):
                raise CIHelperError("--output requires an output file path.")
            output_path = Path(args[idx + 1])
            idx += 2
        else:
            raise CIHelperError(f"Unknown argument: {args[idx]}")

    if output_path is None:
        runner_temp = env.get("RUNNER_TEMP", "").strip()
        if not runner_temp:
            raise CIHelperError("Specify either the RUNNER_TEMP environment variable or --output.")
        output_path = Path(runner_temp) / "pr-body.md"

    diff_proc = runner(
        ["git", "-C", str(root_dir), "diff", "--", target_file],
        capture_output=True,
        text=True,
    )
    if diff_proc.returncode != 0:
        if diff_proc.stderr:
            print(diff_proc.stderr, end="", file=sys.stderr)
        return int(diff_proc.returncode)

    body = renderer(diff_proc.stdout)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(body, encoding="utf-8")
    return 0


def cmd_prepare_mise_update_pr(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    return _cmd_prepare_update_pr(
        args,
        root_dir,
        env,
        runner,
        target_file="mise.toml",
        renderer=render_mise_update_pr_body,
    )


def cmd_prepare_dprint_update_pr(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    """Handle `prepare-dprint-update-pr` subcommand."""
    return _cmd_prepare_update_pr(
        args,
        root_dir,
        env,
        runner,
        target_file="dprint.json",
        renderer=render_dprint_update_pr_body,
    )


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] in ("-h", "--help"):
        print(USAGE_TEXT, end="")
        return 0 if args else 1

    subcommand = args[0]
    rest = args[1:]
    resolved_root = Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    env = os.environ if environ is None else environ

    try:
        if subcommand == "swift-version-hash":
            return cmd_swift_version_hash(rest, env, runner)
        if subcommand == "prepare-mise-update-pr":
            return cmd_prepare_mise_update_pr(rest, resolved_root, env, runner)
        if subcommand == "prepare-dprint-update-pr":
            return cmd_prepare_dprint_update_pr(rest, resolved_root, env, runner)
    except CIHelperError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(f"Error: Unknown subcommand: {subcommand}", file=sys.stderr)
    print(USAGE_TEXT, end="", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
