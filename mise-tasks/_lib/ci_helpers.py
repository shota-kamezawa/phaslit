"""Helper functions used by GitHub Actions CI tasks."""

from __future__ import annotations

import hashlib
import os
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

from _lib.repo import resolve_repo_root

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping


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


def run_swift_version_hash(
    *,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    env = os.environ if environ is None else environ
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


def _run_prepare_update_pr(
    *,
    output_path: str | Path | None,
    root_dir: Path | None,
    environ: Mapping[str, str] | None,
    runner: Callable[..., subprocess.CompletedProcess[str]],
    target_file: str,
    renderer: Callable[[str], str],
) -> int:
    """Generate PR body file from `git diff -- <target_file>`."""
    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    env = os.environ if environ is None else environ

    try:
        if output_path is not None:
            resolved_output = Path(output_path)
        else:
            runner_temp = env.get("RUNNER_TEMP", "").strip()
            if not runner_temp:
                raise CIHelperError("Specify either the RUNNER_TEMP environment variable or --output.")
            resolved_output = Path(runner_temp) / "pr-body.md"
    except CIHelperError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    diff_proc = runner(
        ["git", "-C", str(resolved_root), "diff", "--", target_file],
        capture_output=True,
        text=True,
    )
    if diff_proc.returncode != 0:
        if diff_proc.stderr:
            print(diff_proc.stderr, end="", file=sys.stderr)
        return int(diff_proc.returncode)

    body = renderer(diff_proc.stdout)
    resolved_output.parent.mkdir(parents=True, exist_ok=True)
    resolved_output.write_text(body, encoding="utf-8")
    return 0


def run_prepare_mise_update_pr(
    *,
    output_path: str | Path | None = None,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    return _run_prepare_update_pr(
        output_path=output_path,
        root_dir=root_dir,
        environ=environ,
        runner=runner,
        target_file="mise.toml",
        renderer=render_mise_update_pr_body,
    )


def run_prepare_dprint_update_pr(
    *,
    output_path: str | Path | None = None,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
) -> int:
    """Generate PR body file for `dprint config update` changes."""
    return _run_prepare_update_pr(
        output_path=output_path,
        root_dir=root_dir,
        environ=environ,
        runner=runner,
        target_file="dprint.json",
        renderer=render_dprint_update_pr_body,
    )
