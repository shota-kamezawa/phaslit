"""Shared loader and validators for Quint formal suite definitions."""

from __future__ import annotations

import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Mapping, Sequence

SUITES_CONFIG_REL_PATH = Path("specs/quint/suites.toml")
SPECS_SUBDIR = Path("specs/quint")

_TOP_LEVEL_KEYS = frozenset({"suites"})
_SUITE_KEYS = frozenset({"name", "spec", "test_module", "source_files", "cases", "trace"})
_CASE_KEYS = frozenset(
    {
        "name",
        "main_module",
        "invariants",
        "max_samples",
        "max_steps",
        "expect_violation",
        "verify_name",
        "verify_main_module",
    }
)
_TRACE_KEYS = frozenset({"swift_test_filter", "main_module", "invariants"})


class FormalSuitesConfigError(Exception):
    """Raised when specs/quint/suites.toml is missing or violates the schema."""


@dataclass(frozen=True)
class SimulationCase:
    name: str
    main_module: str
    invariants: tuple[str, ...]
    max_samples: int
    max_steps: int
    expect_violation: str | None = None


@dataclass(frozen=True)
class FormalSpecSuite:
    rel_path: str
    test_module: str
    source_files: tuple[str, ...]
    simulations: tuple[SimulationCase, ...]


@dataclass(frozen=True)
class VerificationCase:
    name: str
    main_module: str
    invariants: tuple[str, ...]
    expect_violation: str | None = None


@dataclass(frozen=True)
class FormalVerifySuite:
    rel_path: str
    cases: tuple[VerificationCase, ...]


@dataclass(frozen=True)
class TraceSpecTarget:
    name: str
    spec_rel_path: str
    main_module: str
    invariants: tuple[str, ...]
    swift_test_filter: str


@dataclass(frozen=True)
class FormalSuiteBundle:
    spec_suites: tuple[FormalSpecSuite, ...]
    verify_suites: tuple[FormalVerifySuite, ...]
    trace_targets: tuple[TraceSpecTarget, ...]


def _check_unknown_keys(table: Mapping[str, object], allowed: frozenset[str], context: str) -> None:
    unknown = sorted(set(table.keys()) - allowed)
    if unknown:
        raise FormalSuitesConfigError(f"Unknown key(s) in {context}: {', '.join(unknown)}")


def _require_non_empty_str(table: Mapping[str, object], key: str, context: str) -> str:
    if key not in table:
        raise FormalSuitesConfigError(f"Missing required key '{key}' in {context}")
    value = table[key]
    if not isinstance(value, str) or not value.strip():
        raise FormalSuitesConfigError(f"Key '{key}' in {context} must be a non-empty string")
    return value


def _optional_non_empty_str(table: Mapping[str, object], key: str, context: str) -> str | None:
    if key not in table:
        return None
    value = table[key]
    if not isinstance(value, str) or not value.strip():
        raise FormalSuitesConfigError(f"Key '{key}' in {context} must be a non-empty string")
    return value


def _require_positive_int(table: Mapping[str, object], key: str, context: str) -> int:
    if key not in table:
        raise FormalSuitesConfigError(f"Missing required key '{key}' in {context}")
    value = table[key]
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise FormalSuitesConfigError(f"Key '{key}' in {context} must be a positive integer")
    return value


def _require_non_empty_str_tuple(table: Mapping[str, object], key: str, context: str) -> tuple[str, ...]:
    if key not in table:
        raise FormalSuitesConfigError(f"Missing required key '{key}' in {context}")
    raw = table[key]
    if not isinstance(raw, list) or not raw:
        raise FormalSuitesConfigError(f"Key '{key}' in {context} must be a non-empty list of strings")
    items: list[str] = []
    for idx, item in enumerate(raw):
        if not isinstance(item, str) or not item.strip():
            raise FormalSuitesConfigError(f"Key '{key}[{idx}]' in {context} must be a non-empty string")
        items.append(item)
    return tuple(items)


def _parse_case(
    raw_case: object,
    context: str,
) -> tuple[SimulationCase, VerificationCase]:
    if not isinstance(raw_case, dict):
        raise FormalSuitesConfigError(f"{context} must be a table")
    _check_unknown_keys(raw_case, _CASE_KEYS, context)

    case_name = _require_non_empty_str(raw_case, "name", context)
    main_module = _require_non_empty_str(raw_case, "main_module", context)
    invariants = _require_non_empty_str_tuple(raw_case, "invariants", context)
    max_samples = _require_positive_int(raw_case, "max_samples", context)
    max_steps = _require_positive_int(raw_case, "max_steps", context)
    expect_violation = _optional_non_empty_str(raw_case, "expect_violation", context)
    verify_name = _optional_non_empty_str(raw_case, "verify_name", context) or case_name
    verify_main_module = _optional_non_empty_str(raw_case, "verify_main_module", context) or main_module

    sim_case = SimulationCase(
        name=case_name,
        main_module=main_module,
        invariants=invariants,
        max_samples=max_samples,
        max_steps=max_steps,
        expect_violation=expect_violation,
    )
    verify_case = VerificationCase(
        name=verify_name,
        main_module=verify_main_module,
        invariants=invariants,
        expect_violation=expect_violation,
    )
    return sim_case, verify_case


def _parse_trace(
    raw_trace: object,
    suite_name: str,
    spec_rel_path: str,
    sim_cases: Sequence[SimulationCase],
    context: str,
) -> TraceSpecTarget:
    if not isinstance(raw_trace, dict):
        raise FormalSuitesConfigError(f"{context} must be a table")
    _check_unknown_keys(raw_trace, _TRACE_KEYS, context)

    swift_test_filter = _require_non_empty_str(raw_trace, "swift_test_filter", context)
    explicit_main = _optional_non_empty_str(raw_trace, "main_module", context)
    explicit_invariants = (
        _require_non_empty_str_tuple(raw_trace, "invariants", context) if "invariants" in raw_trace else None
    )

    default_safety = next((case for case in sim_cases if case.expect_violation is None), None)
    if explicit_main is None:
        if default_safety is None:
            raise FormalSuitesConfigError(
                f"{context} omits 'main_module' and suite '{suite_name}' has no safety case to inherit from"
            )
        main_module = default_safety.main_module
    else:
        main_module = explicit_main

    if explicit_invariants is None:
        if default_safety is None:
            raise FormalSuitesConfigError(
                f"{context} omits 'invariants' and suite '{suite_name}' has no safety case to inherit from"
            )
        invariants = default_safety.invariants
    else:
        invariants = explicit_invariants

    return TraceSpecTarget(
        name=suite_name,
        spec_rel_path=spec_rel_path,
        main_module=main_module,
        invariants=invariants,
        swift_test_filter=swift_test_filter,
    )


def load_formal_suites(root_dir: Path) -> FormalSuiteBundle:
    """Load and validate Quint suite definitions from specs/quint/suites.toml."""
    config_path = root_dir / SUITES_CONFIG_REL_PATH
    if not config_path.is_file():
        raise FormalSuitesConfigError(f"Formal suites config not found: {SUITES_CONFIG_REL_PATH.as_posix()}")

    try:
        raw_data = tomllib.loads(config_path.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        raise FormalSuitesConfigError(f"Invalid TOML in {SUITES_CONFIG_REL_PATH.as_posix()}: {exc}") from exc

    _check_unknown_keys(raw_data, _TOP_LEVEL_KEYS, SUITES_CONFIG_REL_PATH.as_posix())

    raw_suites = raw_data.get("suites")
    if not isinstance(raw_suites, list) or not raw_suites:
        raise FormalSuitesConfigError(f"Key 'suites' in {SUITES_CONFIG_REL_PATH.as_posix()} must be a non-empty array")

    spec_suites: list[FormalSpecSuite] = []
    verify_suites: list[FormalVerifySuite] = []
    trace_targets: list[TraceSpecTarget] = []
    seen_names: set[str] = set()
    seen_specs: set[str] = set()

    for suite_idx, raw_suite in enumerate(raw_suites):
        suite_ctx = f"suites[{suite_idx}]"
        if not isinstance(raw_suite, dict):
            raise FormalSuitesConfigError(f"{suite_ctx} must be a table")
        _check_unknown_keys(raw_suite, _SUITE_KEYS, suite_ctx)

        name = _require_non_empty_str(raw_suite, "name", suite_ctx)
        spec = _require_non_empty_str(raw_suite, "spec", suite_ctx)
        test_module = _require_non_empty_str(raw_suite, "test_module", suite_ctx)
        source_files = _require_non_empty_str_tuple(raw_suite, "source_files", suite_ctx)

        if name in seen_names:
            raise FormalSuitesConfigError(f"Duplicate suite name '{name}' in {suite_ctx}")
        if spec in seen_specs:
            raise FormalSuitesConfigError(f"Duplicate suite spec '{spec}' in {suite_ctx}")
        seen_names.add(name)
        seen_specs.add(spec)

        raw_cases = raw_suite.get("cases")
        if not isinstance(raw_cases, list) or not raw_cases:
            raise FormalSuitesConfigError(f"Key 'cases' in {suite_ctx} must be a non-empty array")

        sim_cases: list[SimulationCase] = []
        verify_cases: list[VerificationCase] = []
        seen_case_names: set[str] = set()
        seen_verify_names: set[str] = set()
        for case_idx, raw_case in enumerate(raw_cases):
            case_ctx = f"{suite_ctx}.cases[{case_idx}]"
            sim_case, verify_case = _parse_case(raw_case, case_ctx)
            if sim_case.name in seen_case_names:
                raise FormalSuitesConfigError(f"Duplicate case name '{sim_case.name}' in {suite_ctx}")
            if verify_case.name in seen_verify_names:
                raise FormalSuitesConfigError(f"Duplicate verify_name '{verify_case.name}' in {suite_ctx}")
            seen_case_names.add(sim_case.name)
            seen_verify_names.add(verify_case.name)
            sim_cases.append(sim_case)
            verify_cases.append(verify_case)

        spec_suites.append(
            FormalSpecSuite(
                rel_path=spec,
                test_module=test_module,
                source_files=source_files,
                simulations=tuple(sim_cases),
            )
        )
        verify_suites.append(
            FormalVerifySuite(
                rel_path=spec,
                cases=tuple(verify_cases),
            )
        )

        if "trace" in raw_suite:
            trace_targets.append(_parse_trace(raw_suite["trace"], name, spec, sim_cases, f"{suite_ctx}.trace"))

    return FormalSuiteBundle(
        spec_suites=tuple(spec_suites),
        verify_suites=tuple(verify_suites),
        trace_targets=tuple(trace_targets),
    )


def load_spec_suites(root_dir: Path) -> tuple[FormalSpecSuite, ...]:
    return load_formal_suites(root_dir).spec_suites


def load_verify_suites(root_dir: Path) -> tuple[FormalVerifySuite, ...]:
    return load_formal_suites(root_dir).verify_suites


def load_trace_targets(root_dir: Path) -> tuple[TraceSpecTarget, ...]:
    return load_formal_suites(root_dir).trace_targets


def _find_unregistered_specs(root_dir: Path, registered: set[str]) -> list[str]:
    errors: list[str] = []
    specs_dir = root_dir / SPECS_SUBDIR
    if specs_dir.is_dir():
        for found in sorted(specs_dir.rglob("*.qnt")):
            rel = found.relative_to(root_dir).as_posix()
            if rel not in registered:
                errors.append(
                    f"Unregistered Quint specification found: {rel} (add it to {SUITES_CONFIG_REL_PATH.as_posix()})"
                )
    return errors


def validate_spec_suites(root_dir: Path, suites: Sequence[FormalSpecSuite]) -> list[str]:
    errors: list[str] = []
    registered = {suite.rel_path for suite in suites}

    for suite in suites:
        spec_path = root_dir / suite.rel_path
        if not spec_path.is_file():
            errors.append(f"Registered Quint specification not found: {suite.rel_path}")
        if not suite.source_files:
            errors.append(f"Registered Quint specification has no source_files: {suite.rel_path}")
        errors.extend(
            f"Registered implementation file not found for {suite.rel_path}: {src}"
            for src in suite.source_files
            if not (root_dir / src).is_file()
        )
        if not any(case.expect_violation is None for case in suite.simulations):
            errors.append(f"Registered Quint specification has no safety simulation: {suite.rel_path}")
        if not any(case.expect_violation is not None for case in suite.simulations):
            errors.append(
                f"Registered Quint specification has no bug-injection/refutation simulation: {suite.rel_path}"
            )

    errors.extend(_find_unregistered_specs(root_dir, registered))
    return errors


def validate_verify_suites(root_dir: Path, suites: Sequence[FormalVerifySuite]) -> list[str]:
    errors: list[str] = []
    registered = {suite.rel_path for suite in suites}

    for suite in suites:
        spec_path = root_dir / suite.rel_path
        if not spec_path.is_file():
            errors.append(f"Registered Quint specification not found: {suite.rel_path}")
        if not any(case.expect_violation is None for case in suite.cases):
            errors.append(f"Registered Quint specification has no safety case: {suite.rel_path}")
        if not any(case.expect_violation is not None for case in suite.cases):
            errors.append(f"Registered Quint specification has no bug-injection/refutation case: {suite.rel_path}")

    errors.extend(_find_unregistered_specs(root_dir, registered))
    return errors


def validate_trace_targets(root_dir: Path, targets: Sequence[TraceSpecTarget]) -> list[str]:
    if not targets:
        return ["No trace verification targets are registered."]
    errors: list[str] = []
    for target in targets:
        spec_path = root_dir / target.spec_rel_path
        if not spec_path.is_file():
            errors.append(f"Registered Quint specification not found: {target.spec_rel_path}")
        if not target.invariants:
            errors.append(f"Trace target '{target.name}' has no invariants configured.")
    return errors
