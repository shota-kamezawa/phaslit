#!/usr/bin/env python3
"""Helper subcommands used by GitHub Actions workflows."""

from __future__ import annotations

import hashlib
import os
import subprocess
import sys
from pathlib import Path
from typing import Callable, Mapping, Sequence

USAGE_TEXT = """\
Usage: python3 scripts/ci-helpers.py <subcommand> [args...]

Subcommands:
  swift-version-hash                         Print `swift --version` and write SHA-256 hash to GITHUB_OUTPUT.
  prepare-mise-update-pr [--output <path>]   Generate PR body for mise tool updates from `git diff -- mise.toml`.
"""


class CIHelperError(Exception):
    pass


def render_mise_update_pr_body(diff_output: str) -> str:
    diff_section = (
        diff_output.rstrip("\n")
        if diff_output.strip()
        else "(mise.toml に差分はありません。mise.lock のみ更新されました)"
    )
    return (
        "## 概要\n"
        "\n"
        "`mise upgrade --bump --no-global` により `mise.toml` および `mise.lock`（`linux-x64` / `macos-arm64` / `macos-x64`）を更新しました。\n"
        "\n"
        "### `mise.toml` の差分\n"
        "\n"
        "```diff\n"
        f"{diff_section}\n"
        "```\n"
        "\n"
        "> [!NOTE]\n"
        "> この PR は `GITHUB_TOKEN` で作成されているため、`pull_request` トリガーの CI は承認待ち（`action_required`）になります。内容を確認後、PR 画面の **Approve and run** から CI を実行してください。\n"
    )


def compute_swift_version_hash(version_output: str) -> str:
    return hashlib.sha256(version_output.encode("utf-8")).hexdigest()


def cmd_swift_version_hash(
    args: Sequence[str],
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    if args:
        raise CIHelperError(f"swift-version-hash は引数を取りません: {' '.join(args)}")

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


def cmd_prepare_mise_update_pr(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    output_path: Path | None = None
    idx = 0
    while idx < len(args):
        if args[idx] == "--output":
            if idx + 1 >= len(args):
                raise CIHelperError("--output には出力ファイルパスを指定してください。")
            output_path = Path(args[idx + 1])
            idx += 2
        else:
            raise CIHelperError(f"不明な引数です: {args[idx]}")

    if output_path is None:
        runner_temp = env.get("RUNNER_TEMP", "").strip()
        if not runner_temp:
            raise CIHelperError("RUNNER_TEMP 環境変数または --output を指定してください。")
        output_path = Path(runner_temp) / "pr-body.md"

    diff_proc = runner(
        ["git", "-C", str(root_dir), "diff", "--", "mise.toml"],
        capture_output=True,
        text=True,
    )
    if diff_proc.returncode != 0:
        if diff_proc.stderr:
            print(diff_proc.stderr, end="", file=sys.stderr)
        return int(diff_proc.returncode)

    body = render_mise_update_pr_body(diff_proc.stdout)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(body, encoding="utf-8")
    return 0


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
    resolved_root = (
        Path(__file__).resolve().parent.parent if root_dir is None else root_dir
    )
    env = os.environ if environ is None else environ

    try:
        if subcommand == "swift-version-hash":
            return cmd_swift_version_hash(rest, env, runner)
        if subcommand == "prepare-mise-update-pr":
            return cmd_prepare_mise_update_pr(rest, resolved_root, env, runner)
    except CIHelperError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(f"Error: Unknown subcommand: {subcommand}", file=sys.stderr)
    print(USAGE_TEXT, end="", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
