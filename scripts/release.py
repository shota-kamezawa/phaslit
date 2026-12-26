#!/usr/bin/env python3
"""Release verification, packaging, checksum validation, and GitHub Release publishing."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Callable, Mapping, Sequence

SEMVER_PATTERN = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
POSITIVE_INT_PATTERN = re.compile(r"^[1-9][0-9]*$")
SHA256_HEX_PATTERN = re.compile(r"^[0-9a-f]{64}$")
CHECKSUM_LINE_PATTERN = re.compile(r"^([0-9a-f]{64})\s+\*?(.+)$")

ARBITRE_CONFIG_REL_PATH = Path(".github") / "arbitre.yaml"
_MAPPING_ENTRY_PATTERN = re.compile(r"^([A-Za-z0-9_-]+):(.*)$")

USAGE_TEXT = """\
Usage: python3 scripts/release.py <subcommand> [args...]

Subcommands:
  verify-version <X.Y.Z> [info-plist-path]  Validate SemVer and Info.plist consistency.
  preflight                                 Verify branch, version, local tag uniqueness, and required CI checks (CI).
  package                                   Build .zip archive and .sha256 checksum (CI).
  verify-checksum [--dist-dir <dir>]        Verify downloaded archive against .sha256 and expected digest (CI).
  publish [--dist-dir <dir>]                Create GitHub Release and tag after duplicate checks (CI).
"""


class ReleaseError(Exception):
    pass


@dataclass(frozen=True)
class VerifiedVersion:
    version: str
    build_number: str
    info_plist_path: Path


def write_github_output(
    values: Mapping[str, str],
    output_path: str | Path | None,
) -> None:
    if not output_path:
        return
    path = Path(output_path)
    with path.open("a", encoding="utf-8") as fh:
        for key, value in values.items():
            if "\n" in value or "\r" in value:
                raise ReleaseError(f"GITHUB_OUTPUT value for '{key}' contains a newline.")
            fh.write(f"{key}={value}\n")


def read_info_plist_versions(info_plist_path: Path) -> tuple[str, str]:
    if not info_plist_path.is_file():
        raise ReleaseError(f"Info.plist not found: {info_plist_path}")
    try:
        with info_plist_path.open("rb") as fh:
            data = plistlib.load(fh)
    except (OSError, plistlib.InvalidFileException, ValueError) as exc:
        raise ReleaseError(f"Failed to read Info.plist ({info_plist_path}): {exc}") from exc

    if not isinstance(data, dict):
        raise ReleaseError(f"Invalid Info.plist root structure: {info_plist_path}")

    short_version = data.get("CFBundleShortVersionString")
    build_version = data.get("CFBundleVersion")
    if not isinstance(short_version, str):
        raise ReleaseError("Info.plist is missing string CFBundleShortVersionString.")
    if not isinstance(build_version, str):
        raise ReleaseError("Info.plist is missing string CFBundleVersion.")
    return short_version, build_version


def verify_release_version(
    expected_version: str,
    info_plist_path: Path,
) -> VerifiedVersion:
    if not SEMVER_PATTERN.match(expected_version):
        raise ReleaseError(f"Version must be a 3-part SemVer (X.Y.Z) without leading 'v' (got: '{expected_version}').")

    plist_version, plist_build = read_info_plist_versions(info_plist_path)

    if not SEMVER_PATTERN.match(plist_version):
        raise ReleaseError(
            f"Info.plist CFBundleShortVersionString is not a 3-part SemVer (X.Y.Z) (got: '{plist_version}')."
        )
    if not POSITIVE_INT_PATTERN.match(plist_build):
        raise ReleaseError(f"Info.plist CFBundleVersion is not a positive integer (got: '{plist_build}').")
    if plist_version != expected_version:
        raise ReleaseError(
            "Version mismatch "
            f"(expected: '{expected_version}', Info.plist CFBundleShortVersionString: '{plist_version}')."
        )

    return VerifiedVersion(
        version=plist_version,
        build_number=plist_build,
        info_plist_path=info_plist_path,
    )


def compute_sha256(file_path: Path) -> str:
    hasher = hashlib.sha256()
    with file_path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def parse_checksum_file(checksum_path: Path) -> tuple[str, str]:
    if not checksum_path.is_file():
        raise ReleaseError(f"Checksum file not found: {checksum_path}")
    lines = [line.strip() for line in checksum_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    if len(lines) != 1:
        raise ReleaseError(f"Invalid line count in checksum file (expected: 1, got: {len(lines)}): {checksum_path}")
    match = CHECKSUM_LINE_PATTERN.match(lines[0])
    if not match:
        raise ReleaseError(f"Invalid checksum file format: {lines[0]}")
    return match.group(1), match.group(2)


def verify_checksum_and_digest(
    dist_dir: Path,
    archive_name: str,
    checksum_name: str,
    expected_sha256: str,
) -> str:
    archive_path = dist_dir / archive_name
    checksum_path = dist_dir / checksum_name

    if not archive_path.is_file():
        raise ReleaseError(f"Archive not found: {archive_path}")

    recorded_digest, recorded_name = parse_checksum_file(checksum_path)
    if recorded_name != archive_name:
        raise ReleaseError(f"Checksum file target name mismatch (expected: {archive_name}, actual: {recorded_name}).")

    actual_sha256 = compute_sha256(archive_path)
    if actual_sha256 != recorded_digest:
        raise ReleaseError(
            f"Archive SHA-256 does not match checksum file (checksum file: {recorded_digest}, actual: {actual_sha256})."
        )

    if not SHA256_HEX_PATTERN.match(expected_sha256) or actual_sha256 != expected_sha256:
        raise ReleaseError(
            "Downloaded artifact SHA-256 does not match build digest "
            f"(expected: {expected_sha256}, actual: {actual_sha256})."
        )
    return actual_sha256


def render_release_notes(
    *,
    build_number: str,
    checksum_name: str,
    archive_name: str,
    target_repo: str,
) -> str:
    return (
        "## ダウンロード・インストール（macOS Apple Silicon）\n"
        "\n"
        f"- 配布バイナリは **Apple Silicon（arm64）向け単体ビルド**（ビルド番号: `{build_number}`）です。"
        "Intel Mac の場合はソースからビルドしてください。\n"
        "- 本アプリは **アドホック署名（Apple Notarization なし）** のため、初回起動時に macOS の"
        " Gatekeeper 警告が表示されることがあります。"
        "起動できない場合は、`/Applications` に配置後に以下を実行するか、"
        "システム設定「プライバシーとセキュリティ」から「このまま開く」を選択してください。\n"
        "\n"
        "```bash\n"
        "xattr -dr com.apple.quarantine /Applications/Phaslit.app\n"
        "```\n"
        "\n"
        "### チェックサム検証\n"
        "\n"
        "```bash\n"
        f"shasum -a 256 -c {checksum_name}\n"
        "```\n"
        "\n"
        "### ビルド来歴検証（Artifact Attestation）\n"
        "\n"
        "[GitHub CLI](https://cli.github.com/) を使用して、このアーカイブが本リポジトリの"
        " GitHub Actions ワークフローでビルドされたことを検証できます。\n"
        "\n"
        "```bash\n"
        f"gh attestation verify {archive_name} --repo {target_repo}\n"
        "```\n"
    )


def _require_env(env: Mapping[str, str], key: str) -> str:
    value = env.get(key, "").strip()
    if not value:
        raise ReleaseError(f"Required environment variable {key} is not set.")
    return value


def parse_check_runs_pages(payload: str) -> list[dict[str, object]]:
    try:
        parsed = json.loads(payload)
    except json.JSONDecodeError as exc:
        raise ReleaseError(f"Failed to parse GitHub check-runs JSON response: {exc}") from exc

    if isinstance(parsed, list):
        pages = parsed
    elif isinstance(parsed, dict):
        pages = [parsed]
    else:
        raise ReleaseError("Unexpected GitHub check-runs JSON root structure (expected list or object).")

    collected: list[dict[str, object]] = []
    for page_index, page in enumerate(pages):
        if not isinstance(page, dict):
            raise ReleaseError(f"Invalid check-runs page at index {page_index} (expected object).")
        runs = page.get("check_runs")
        if not isinstance(runs, list):
            raise ReleaseError(f"Invalid check-runs page at index {page_index}: missing list 'check_runs'.")
        for run_index, run in enumerate(runs):
            if not isinstance(run, dict):
                raise ReleaseError(
                    f"Invalid check-run entry at page {page_index}, index {run_index} (expected object)."
                )
            collected.append(run)
    return collected


def _strip_inline_comment_unquoted(raw: str) -> str:
    if raw.startswith("#"):
        return ""
    for idx, ch in enumerate(raw):
        if ch == "#" and raw[idx - 1].isspace():
            return raw[:idx].strip()
    return raw.strip()


def _parse_yaml_mapping_entry(text: str, *, line_no: int, source: Path) -> tuple[str, str]:
    match = _MAPPING_ENTRY_PATTERN.match(text)
    if not match:
        raise ReleaseError(f"Unsupported YAML entry in {source}:{line_no}: expected 'key: value' mapping.")
    key, raw_rest = match.group(1), match.group(2)
    if raw_rest and not raw_rest[0].isspace():
        raise ReleaseError(f"Unsupported YAML entry in {source}:{line_no}: missing space after '{key}:'.")
    return key, raw_rest.strip()


def _parse_yaml_scalar(raw: str, *, line_no: int, source: Path) -> str:
    text = raw.strip()
    if not text:
        raise ReleaseError(f"Empty value in {source}:{line_no}.")
    if text[0] in ("|", ">", "[", "{", "&", "*"):
        raise ReleaseError(f"Unsupported YAML syntax in {source}:{line_no}: {text!r}")

    if text[0] == "'":
        chars: list[str] = []
        idx = 1
        while idx < len(text):
            ch = text[idx]
            if ch == "'":
                if idx + 1 < len(text) and text[idx + 1] == "'":
                    chars.append("'")
                    idx += 2
                    continue
                trailing = text[idx + 1 :].strip()
                if trailing and not trailing.startswith("#"):
                    raise ReleaseError(f"Unexpected trailing text after quoted value in {source}:{line_no}.")
                value = "".join(chars)
                if not value.strip():
                    raise ReleaseError(f"Empty or whitespace-only check name in {source}:{line_no}.")
                return value
            chars.append(ch)
            idx += 1
        raise ReleaseError(f"Unterminated single-quoted value in {source}:{line_no}.")

    if text[0] == '"':
        chars = []
        idx = 1
        while idx < len(text):
            ch = text[idx]
            if ch == "\\":
                if idx + 1 >= len(text):
                    raise ReleaseError(f"Unterminated escape sequence in {source}:{line_no}.")
                escaped = text[idx + 1]
                if escaped not in ('"', "\\"):
                    raise ReleaseError(f"Unsupported escape sequence '\\{escaped}' in {source}:{line_no}.")
                chars.append(escaped)
                idx += 2
                continue
            if ch == '"':
                trailing = text[idx + 1 :].strip()
                if trailing and not trailing.startswith("#"):
                    raise ReleaseError(f"Unexpected trailing text after quoted value in {source}:{line_no}.")
                value = "".join(chars)
                if not value.strip():
                    raise ReleaseError(f"Empty or whitespace-only check name in {source}:{line_no}.")
                return value
            chars.append(ch)
            idx += 1
        raise ReleaseError(f"Unterminated double-quoted value in {source}:{line_no}.")

    value = _strip_inline_comment_unquoted(text)
    if not value:
        raise ReleaseError(f"Empty or comment-only check name in {source}:{line_no}.")
    return value


def parse_required_ci_checks(content: str, *, source: Path) -> tuple[str, ...]:
    checks: list[str] = []
    seen: set[str] = set()
    section_found = False
    in_section = False
    item_indent: int | None = None
    prop_indent: int | None = None
    in_item = False
    current_name: str | None = None
    current_start_line = 0

    def finalize_item() -> None:
        nonlocal in_item, current_name
        if not in_item:
            return
        if current_name is None:
            raise ReleaseError(f"Missing 'name' in required-checks entry starting at {source}:{current_start_line}.")
        if current_name in seen:
            raise ReleaseError(f"Duplicate check name '{current_name}' in {source}:{current_start_line}.")
        seen.add(current_name)
        checks.append(current_name)
        in_item = False
        current_name = None

    def check_section_header(stripped: str, line_no: int) -> bool:
        nonlocal section_found
        match = _MAPPING_ENTRY_PATTERN.match(stripped)
        if not match or match.group(1) != "required-checks":
            return False
        raw_rest = match.group(2)
        if raw_rest and not raw_rest[0].isspace():
            return False
        if section_found:
            raise ReleaseError(f"Duplicate 'required-checks' section in {source}:{line_no}.")
        if _strip_inline_comment_unquoted(raw_rest.strip()):
            raise ReleaseError(f"'required-checks' in {source}:{line_no} must be a block sequence.")
        section_found = True
        return True

    for line_no, line in enumerate(content.splitlines(), start=1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        leading = line[: len(line) - len(line.lstrip())]
        indent = len(leading)

        if not in_section:
            if indent == 0 and check_section_header(stripped, line_no):
                in_section = True
            continue

        if "\t" in leading:
            raise ReleaseError(f"Tab indentation is not supported in {source}:{line_no}.")

        is_seq_item = stripped == "-" or stripped.startswith("- ")
        if indent == 0 and not is_seq_item:
            finalize_item()
            in_section = False
            check_section_header(stripped, line_no)
            continue

        if item_indent is None:
            if not is_seq_item:
                raise ReleaseError(f"Expected sequence item under 'required-checks' in {source}:{line_no}.")
            item_indent = indent

        if indent < item_indent:
            raise ReleaseError(f"Invalid indentation under 'required-checks' in {source}:{line_no}.")

        if indent == item_indent:
            if not is_seq_item:
                raise ReleaseError(f"Expected sequence item under 'required-checks' in {source}:{line_no}.")
            finalize_item()
            in_item = True
            current_start_line = line_no
            prop_indent = None
            after_dash = line[item_indent + 1 :]
            after_dash_stripped = after_dash.strip()
            if not after_dash_stripped or after_dash_stripped.startswith("#"):
                continue
            prop_indent = item_indent + 1 + (len(after_dash) - len(after_dash.lstrip(" ")))
            key, rest = _parse_yaml_mapping_entry(after_dash_stripped, line_no=line_no, source=source)
            if key == "name":
                current_name = _parse_yaml_scalar(rest, line_no=line_no, source=source)
            continue

        if prop_indent is None:
            prop_indent = indent
        if indent < prop_indent:
            raise ReleaseError(f"Invalid indentation in required-checks entry at {source}:{line_no}.")
        if indent == prop_indent:
            key, rest = _parse_yaml_mapping_entry(stripped, line_no=line_no, source=source)
            if key == "name":
                if current_name is not None:
                    raise ReleaseError(f"Duplicate 'name' key in required-checks entry at {source}:{line_no}.")
                current_name = _parse_yaml_scalar(rest, line_no=line_no, source=source)

    finalize_item()
    if not section_found:
        raise ReleaseError(f"Missing 'required-checks' section in {source}.")
    if not checks:
        raise ReleaseError(f"'required-checks' section is empty in {source}.")
    return tuple(checks)


def load_required_ci_checks(root_dir: Path) -> tuple[str, ...]:
    config_path = root_dir / ARBITRE_CONFIG_REL_PATH
    if not config_path.is_file():
        raise ReleaseError(f"arbitre configuration not found: {config_path}")
    try:
        content = config_path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise ReleaseError(f"Failed to read arbitre configuration ({config_path}): {exc}") from exc
    return parse_required_ci_checks(content, source=config_path)


def _validate_required_checks(required_checks: Sequence[str]) -> tuple[str, ...]:
    if not required_checks:
        raise ReleaseError("Required CI checks list must not be empty.")
    validated: list[str] = []
    seen: set[str] = set()
    for check_name in required_checks:
        if check_name in seen:
            raise ReleaseError(f"Duplicate required CI check name: '{check_name}'.")
        seen.add(check_name)
        validated.append(check_name)
    return tuple(validated)


def evaluate_required_ci_checks(
    check_runs: Sequence[Mapping[str, object]],
    required_checks: Sequence[str],
) -> dict[str, int]:
    validated_checks = _validate_required_checks(required_checks)
    required_set = set(validated_checks)
    latest_by_name: dict[str, tuple[int, Mapping[str, object]]] = {}

    for run in check_runs:
        name = run.get("name")
        if not isinstance(name, str) or name not in required_set:
            continue
        run_id = run.get("id")
        if not isinstance(run_id, int) or isinstance(run_id, bool):
            raise ReleaseError(f"Invalid check-run id for '{name}': {run_id!r}")
        previous = latest_by_name.get(name)
        if previous is None or run_id > previous[0]:
            latest_by_name[name] = (run_id, run)

    verified_ids: dict[str, int] = {}
    failures: list[str] = []
    for check_name in validated_checks:
        entry = latest_by_name.get(check_name)
        if entry is None:
            failures.append(f"{check_name}: missing")
            continue
        run_id, run = entry
        status = run.get("status")
        conclusion = run.get("conclusion")
        if status != "completed" or conclusion != "success":
            failures.append(f"{check_name}: status={status}, conclusion={conclusion} (id={run_id})")
            continue
        verified_ids[check_name] = run_id

    if failures:
        raise ReleaseError(f"Required CI checks are not all completed and successful: {'; '.join(failures)}")
    return verified_ids


def verify_required_ci_checks(
    *,
    target_repo: str,
    target_sha: str,
    runner: Callable[..., subprocess.CompletedProcess[str]],
    required_checks: Sequence[str],
) -> dict[str, int]:
    validated_checks = _validate_required_checks(required_checks)
    endpoint = f"repos/{target_repo}/commits/{target_sha}/check-runs?per_page=100"
    api_res = runner(
        ["gh", "api", "--paginate", "--slurp", endpoint],
        capture_output=True,
        text=True,
    )
    if api_res.returncode != 0:
        detail = (api_res.stderr or api_res.stdout or "").strip()
        suffix = f": {detail}" if detail else ""
        raise ReleaseError(
            f"Failed to fetch check-runs for {target_repo}@{target_sha} (exit code {api_res.returncode}){suffix}"
        )

    check_runs = parse_check_runs_pages(api_res.stdout)
    return evaluate_required_ci_checks(check_runs, validated_checks)


def cmd_verify_version(args: Sequence[str], root_dir: Path) -> int:
    if len(args) < 1 or len(args) > 2:
        print(
            "Usage: python3 scripts/release.py verify-version <expected-semver-X.Y.Z> [info-plist-path]",
            file=sys.stderr,
        )
        return 1
    expected_version = args[0]
    info_plist_path = Path(args[1]) if len(args) == 2 else root_dir / "Resources" / "Info.plist"
    verified = verify_release_version(expected_version, info_plist_path)
    print(f"OK: version={verified.version}, build={verified.build_number} ({verified.info_plist_path})")
    return 0


def cmd_preflight(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    if args:
        raise ReleaseError(f"preflight takes no arguments: {' '.join(args)}")

    input_version = _require_env(env, "INPUT_VERSION")
    dry_run = env.get("DRY_RUN", "false").strip()
    target_ref = _require_env(env, "TARGET_REF")

    if dry_run != "true" and target_ref != "refs/heads/main":
        raise ReleaseError(
            f"Production releases can only run from the main branch (current ref: {target_ref}).\n"
            "Set dry_run=true to run verification only."
        )

    verified = verify_release_version(input_version, root_dir / "Resources" / "Info.plist")
    print(f"OK: version={verified.version}, build={verified.build_number} ({verified.info_plist_path})")

    tag = f"v{verified.version}"
    tag_check = runner(
        ["git", "-C", str(root_dir), "rev-parse", "-q", "--verify", f"refs/tags/{tag}"],
        capture_output=True,
        text=True,
    )
    if tag_check.returncode == 0:
        raise ReleaseError(f"Tag {tag} already exists.")

    required_checks = load_required_ci_checks(root_dir)

    if dry_run == "true":
        print(f"SKIP: required CI checks skipped for dry_run=true (configured: {len(required_checks)})")
    else:
        target_repo = _require_env(env, "TARGET_REPO")
        target_sha = _require_env(env, "TARGET_SHA")
        verified_checks = verify_required_ci_checks(
            target_repo=target_repo,
            target_sha=target_sha,
            runner=runner,
            required_checks=required_checks,
        )
        summary = ", ".join(f"{name}=#{run_id}" for name, run_id in verified_checks.items())
        print(f"OK: required CI checks passed for {target_repo}@{target_sha} ({summary})")

    write_github_output(
        {"tag": tag, "build_number": verified.build_number},
        env.get("GITHUB_OUTPUT"),
    )
    return 0


def cmd_package(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
    machine_fn: Callable[[], str],
) -> int:
    if args:
        raise ReleaseError(f"package takes no arguments: {' '.join(args)}")

    arch = machine_fn()
    if arch != "arm64":
        raise ReleaseError(f"Unexpected architecture ({arch}). Run on an Apple Silicon (arm64) runner.")

    tag = _require_env(env, "TAG")
    app_bundle = root_dir / "build" / "Phaslit.app"
    if not app_bundle.exists():
        raise ReleaseError(f"Built bundle not found: {app_bundle}")

    dist_dir = root_dir / "dist"
    archive_name = f"Phaslit-{tag}-macos-arm64.zip"
    checksum_name = f"{archive_name}.sha256"

    if dist_dir.exists():
        shutil.rmtree(dist_dir)
    dist_dir.mkdir(parents=True, exist_ok=True)

    archive_path = dist_dir / archive_name
    ditto_res = runner(
        [
            "ditto",
            "-c",
            "-k",
            "--sequesterRsrc",
            "--keepParent",
            str(app_bundle),
            str(archive_path),
        ]
    )
    if ditto_res.returncode != 0:
        return int(ditto_res.returncode)

    if not archive_path.is_file():
        raise ReleaseError(f"Archive was not created: {archive_path}")

    archive_sha256 = compute_sha256(archive_path)
    if not SHA256_HEX_PATTERN.match(archive_sha256):
        raise ReleaseError(f"Computed SHA-256 digest has invalid format ({archive_sha256}).")

    checksum_path = dist_dir / checksum_name
    checksum_path.write_text(f"{archive_sha256}  {archive_name}\n", encoding="utf-8")

    # Self-verify checksum file format and digest
    verify_checksum_and_digest(dist_dir, archive_name, checksum_name, archive_sha256)

    write_github_output(
        {
            "archive_name": archive_name,
            "checksum_name": checksum_name,
            "archive_sha256": archive_sha256,
        },
        env.get("GITHUB_OUTPUT"),
    )
    print(f"OK: packaged {archive_name} ({archive_sha256})")
    return 0


def _parse_dist_dir_arg(args: Sequence[str], default_dist_dir: Path) -> Path:
    dist_dir = default_dist_dir
    idx = 0
    while idx < len(args):
        if args[idx] == "--dist-dir":
            if idx + 1 >= len(args):
                raise ReleaseError("--dist-dir requires a directory path.")
            dist_dir = Path(args[idx + 1])
            idx += 2
        else:
            raise ReleaseError(f"Unknown argument: {args[idx]}")
    return dist_dir


def cmd_verify_checksum(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
) -> int:
    dist_dir = _parse_dist_dir_arg(args, root_dir / "dist")
    archive_name = _require_env(env, "ARCHIVE_NAME")
    checksum_name = _require_env(env, "CHECKSUM_NAME")
    expected_sha256 = _require_env(env, "EXPECTED_SHA256")

    actual = verify_checksum_and_digest(dist_dir, archive_name, checksum_name, expected_sha256)
    print(f"OK: verified {archive_name} ({actual})")
    return 0


def cmd_publish(
    args: Sequence[str],
    root_dir: Path,
    env: Mapping[str, str],
    runner: Callable[..., subprocess.CompletedProcess[str]],
) -> int:
    dist_dir = _parse_dist_dir_arg(args, root_dir / "dist")
    target_repo = _require_env(env, "TARGET_REPO")
    target_sha = _require_env(env, "TARGET_SHA")
    tag = _require_env(env, "TAG")
    build_number = _require_env(env, "BUILD_NUMBER")
    archive_name = _require_env(env, "ARCHIVE_NAME")
    checksum_name = _require_env(env, "CHECKSUM_NAME")

    release_view = runner(
        ["gh", "release", "view", tag, "--repo", target_repo],
        capture_output=True,
        text=True,
    )
    if release_view.returncode == 0:
        raise ReleaseError(f"GitHub Release {tag} already exists.")

    tag_api = runner(
        ["gh", "api", f"repos/{target_repo}/git/ref/tags/{tag}"],
        capture_output=True,
        text=True,
    )
    if tag_api.returncode == 0:
        raise ReleaseError(f"Remote tag {tag} already exists.")

    notes = render_release_notes(
        build_number=build_number,
        checksum_name=checksum_name,
        archive_name=archive_name,
        target_repo=target_repo,
    )

    create_res = runner(
        [
            "gh",
            "release",
            "create",
            tag,
            "--repo",
            target_repo,
            "--target",
            target_sha,
            "--title",
            tag,
            "--notes",
            notes,
            "--generate-notes",
            str(dist_dir / archive_name),
            str(dist_dir / checksum_name),
        ]
    )
    return int(create_res.returncode)


def main(
    argv: Sequence[str] | None = None,
    *,
    root_dir: Path | None = None,
    environ: Mapping[str, str] | None = None,
    runner: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    machine_fn: Callable[[], str] = platform.machine,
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
        if subcommand == "verify-version":
            return cmd_verify_version(rest, resolved_root)
        if subcommand == "preflight":
            return cmd_preflight(rest, resolved_root, env, runner)
        if subcommand == "package":
            return cmd_package(rest, resolved_root, env, runner, machine_fn)
        if subcommand == "verify-checksum":
            return cmd_verify_checksum(rest, resolved_root, env)
        if subcommand == "publish":
            return cmd_publish(rest, resolved_root, env, runner)
    except ReleaseError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    print(f"Error: Unknown subcommand: {subcommand}", file=sys.stderr)
    print(USAGE_TEXT, end="", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
