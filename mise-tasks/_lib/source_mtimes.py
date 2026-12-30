"""Save and restore source file mtimes using a content-addressed manifest.

GitHub Actions `actions/checkout` resets working tree mtimes to checkout time,
which forces Swift Build (`swiftbuild` / llbuild) to recompile every local
target even when `.build` is restored from cache. Recording `{sha256, mtime_ns}`
inside `.build` lets subsequent runs restore nanosecond-precision mtimes only
for files whose contents match the cached build, keeping modified or new files
at checkout time so incremental rebuilds remain sound.
"""

from __future__ import annotations

import hashlib
import json
import os
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any

from _lib.repo import resolve_repo_root

if TYPE_CHECKING:
    from collections.abc import Sequence

MANIFEST_VERSION = 1
DEFAULT_MANIFEST_RELPATH = Path(".build") / ".source-mtimes.json"
DEFAULT_TARGET_FILES: tuple[str, ...] = ("Package.swift", "Package.resolved")
DEFAULT_TARGET_DIRS: tuple[str, ...] = ("Sources", "Tests")
IGNORED_FILENAMES: frozenset[str] = frozenset({".DS_Store"})
VALID_MODES: frozenset[str] = frozenset({"save", "restore"})


@dataclass(frozen=True)
class RestoreSummary:
    restored: int = 0
    unchanged: int = 0
    modified: int = 0
    untracked: int = 0


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def collect_target_files(
    root_dir: Path,
    *,
    target_files: Sequence[str] = DEFAULT_TARGET_FILES,
    target_dirs: Sequence[str] = DEFAULT_TARGET_DIRS,
) -> list[Path]:
    """Collect regular tracked-input files in deterministic sorted order."""
    collected: list[Path] = []

    for rel_file in target_files:
        candidate = root_dir / rel_file
        if candidate.is_file() and not candidate.is_symlink():
            collected.append(candidate)

    for rel_dir in target_dirs:
        base_dir = root_dir / rel_dir
        if not base_dir.is_dir() or base_dir.is_symlink():
            continue
        for dirpath, dirnames, filenames in os.walk(base_dir, followlinks=False):
            dirnames.sort()
            current_dir = Path(dirpath)
            for filename in sorted(filenames):
                if filename in IGNORED_FILENAMES:
                    continue
                candidate = current_dir / filename
                if candidate.is_file() and not candidate.is_symlink():
                    collected.append(candidate)

    collected.sort(key=lambda p: p.relative_to(root_dir).as_posix())
    return collected


def resolve_manifest_path(root_dir: Path, manifest_path: str | Path | None) -> Path:
    if manifest_path is None:
        return root_dir / DEFAULT_MANIFEST_RELPATH
    candidate = Path(manifest_path)
    return candidate if candidate.is_absolute() else root_dir / candidate


def save_source_mtimes(
    root_dir: Path,
    manifest_path: Path,
    *,
    target_files: Sequence[str] = DEFAULT_TARGET_FILES,
    target_dirs: Sequence[str] = DEFAULT_TARGET_DIRS,
) -> int:
    """Record SHA-256 and nanosecond mtime for all target source files."""
    files_map: dict[str, dict[str, Any]] = {}
    for file_path in collect_target_files(root_dir, target_files=target_files, target_dirs=target_dirs):
        rel_posix = file_path.relative_to(root_dir).as_posix()
        stat_result = file_path.stat()
        files_map[rel_posix] = {
            "sha256": _sha256_file(file_path),
            "mtime_ns": stat_result.st_mtime_ns,
        }

    payload = {
        "version": MANIFEST_VERSION,
        "files": files_map,
    }
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return len(files_map)


def _parse_manifest(manifest_path: Path) -> dict[str, tuple[str, int]] | None:
    try:
        raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(
            f"Warning: Failed to read source mtime manifest at {manifest_path}: {exc}",
            file=sys.stderr,
        )
        return None

    if not isinstance(raw, dict) or raw.get("version") != MANIFEST_VERSION:
        print(
            f"Warning: Ignoring unsupported source mtime manifest at {manifest_path}.",
            file=sys.stderr,
        )
        return None

    files_raw = raw.get("files")
    if not isinstance(files_raw, dict):
        print(
            f"Warning: Ignoring malformed source mtime manifest at {manifest_path}.",
            file=sys.stderr,
        )
        return None

    parsed: dict[str, tuple[str, int]] = {}
    for rel_path, entry in files_raw.items():
        if not isinstance(rel_path, str) or not isinstance(entry, dict):
            continue
        sha256 = entry.get("sha256")
        mtime_ns = entry.get("mtime_ns")
        if isinstance(sha256, str) and isinstance(mtime_ns, int) and not isinstance(mtime_ns, bool) and mtime_ns >= 0:
            parsed[rel_path] = (sha256, mtime_ns)
    return parsed


def restore_source_mtimes(
    root_dir: Path,
    manifest_path: Path,
    *,
    target_files: Sequence[str] = DEFAULT_TARGET_FILES,
    target_dirs: Sequence[str] = DEFAULT_TARGET_DIRS,
) -> RestoreSummary | None:
    """Restore nanosecond mtimes for files whose SHA-256 matches the manifest."""
    if not manifest_path.is_file():
        return None

    entries = _parse_manifest(manifest_path)
    if entries is None:
        return None

    restored = 0
    unchanged = 0
    modified = 0
    untracked = 0

    for file_path in collect_target_files(root_dir, target_files=target_files, target_dirs=target_dirs):
        rel_posix = file_path.relative_to(root_dir).as_posix()
        expected = entries.get(rel_posix)
        if expected is None:
            untracked += 1
            continue

        expected_sha256, expected_mtime_ns = expected
        if _sha256_file(file_path) != expected_sha256:
            modified += 1
            continue

        stat_result = file_path.stat()
        if stat_result.st_mtime_ns == expected_mtime_ns:
            unchanged += 1
            continue

        os.utime(file_path, ns=(stat_result.st_atime_ns, expected_mtime_ns))
        restored += 1

    return RestoreSummary(
        restored=restored,
        unchanged=unchanged,
        modified=modified,
        untracked=untracked,
    )


def run_source_mtimes(
    mode: str | None,
    *,
    manifest_path: str | Path | None = None,
    root_dir: Path | None = None,
) -> int:
    """CLI entrypoint for saving or restoring source file mtimes."""
    if mode not in VALID_MODES:
        supported = ", ".join(sorted(VALID_MODES))
        print(f"Error: Unsupported mode '{mode}'. Expected one of: {supported}.", file=sys.stderr)
        return 2

    resolved_root = resolve_repo_root(Path(__file__)) if root_dir is None else root_dir
    resolved_manifest = resolve_manifest_path(resolved_root, manifest_path)

    if mode == "save":
        count = save_source_mtimes(resolved_root, resolved_manifest)
        print(f"Saved source mtime manifest ({count} files): {resolved_manifest}")
        return 0

    summary = restore_source_mtimes(resolved_root, resolved_manifest)
    if summary is None:
        print(f"Skipped source mtime restore (no valid manifest at {resolved_manifest}).")
        return 0

    print(
        "Restored source mtimes: "
        f"restored={summary.restored}, "
        f"unchanged={summary.unchanged}, "
        f"modified={summary.modified}, "
        f"new={summary.untracked}"
    )
    return 0
