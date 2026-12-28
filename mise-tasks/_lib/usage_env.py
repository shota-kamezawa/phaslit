"""Helpers for reading mise `# USAGE` environment variables (`usage_*`)."""

from __future__ import annotations

import os
import shlex
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Mapping


def _raw_value(name: str, environ: Mapping[str, str] | None) -> str | None:
    env = os.environ if environ is None else environ
    return env.get(f"usage_{name}")


def usage_bool(
    name: str,
    *,
    environ: Mapping[str, str] | None = None,
    default: bool = False,
) -> bool:
    """Read a boolean `# USAGE` flag from `usage_<name>`."""
    raw = _raw_value(name, environ)
    if raw is None or raw == "":
        return default
    return raw.strip().lower() in ("true", "1", "yes")


def usage_str(
    name: str,
    *,
    environ: Mapping[str, str] | None = None,
    default: str | None = None,
) -> str | None:
    """Read a string `# USAGE` flag or argument from `usage_<name>`."""
    raw = _raw_value(name, environ)
    if raw is None or raw == "":
        return default
    return raw


def usage_path(
    name: str,
    *,
    environ: Mapping[str, str] | None = None,
    default: Path | None = None,
) -> Path | None:
    """Read a filesystem path from `usage_<name>`."""
    raw = usage_str(name, environ=environ)
    if raw is None:
        return default
    return Path(raw)


def usage_int(
    name: str,
    *,
    environ: Mapping[str, str] | None = None,
    default: int | None = None,
    minimum: int | None = None,
    label: str | None = None,
) -> int | None:
    """Read an integer from `usage_<name>`, validating optional minimum bound."""
    raw = usage_str(name, environ=environ)
    if raw is None:
        return default
    display = label or f"--{name.replace('_', '-')}"
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"{display} must be an integer (got {raw!r}).") from exc
    if minimum is not None and value < minimum:
        raise ValueError(f"{display} must be >= {minimum} (got {raw!r}).")
    return value


def usage_list(
    name: str,
    *,
    environ: Mapping[str, str] | None = None,
) -> list[str]:
    """Read a variadic (`var=#true` or `[args]...`) `# USAGE` value from `usage_<name>`."""
    raw = _raw_value(name, environ)
    if not raw or not raw.strip():
        return []
    return shlex.split(raw)
