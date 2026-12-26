from __future__ import annotations

import json
import os
import py_compile
import re
import tempfile
import tomllib
import unittest
from dataclasses import dataclass
from pathlib import Path

from _loader import load_lib_module

formal_suites = load_lib_module("formal_suites")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"

MAX_INLINE_WORKFLOW_RUN_LINES = 5

MISE_RUN_PATTERN = re.compile(r"\bmise\s+run(?:\s+--[a-zA-Z0-9-]+)*\s+([A-Za-z0-9:_-]+)")
SCRIPT_REF_PATTERN = re.compile(r"(?:\./)?(scripts/[A-Za-z0-9_.-]+)")

DPRINT_PLUGIN_PATTERN = re.compile(
    r"^(?:npm:(?:@[a-z0-9._-]+/)?[a-z0-9._-]+@[0-9]+\.[0-9]+\.[0-9]+"
    r"|https://\S+-v?[0-9]+\.[0-9]+\.[0-9]+\.wasm)@[0-9a-f]{64}$"
)


def is_pinned_dprint_plugin(spec: object) -> bool:
    """Return True when a dprint plugin spec has a fixed SemVer version and a sha256 checksum."""
    return isinstance(spec, str) and DPRINT_PLUGIN_PATTERN.match(spec) is not None


def _strip_yaml_scalar(raw: str) -> str:
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    return value


def extract_lefthook_job_globs(lefthook_text: str, job_name: str) -> list[str]:
    """Extract `glob` patterns for the named job from lefthook.yml without external deps."""
    lines = lefthook_text.splitlines()
    job_pattern = re.compile(r'^-\s+name:\s*["\']?' + re.escape(job_name) + r'["\']?\s*$')

    start_idx: int | None = None
    job_indent = 0
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if job_pattern.match(stripped):
            start_idx = idx + 1
            job_indent = len(line) - len(line.lstrip(" "))
            break

    if start_idx is None:
        raise LookupError(f"Job '{job_name}' not found in lefthook.yml")

    idx = start_idx
    while idx < len(lines):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            idx += 1
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent <= job_indent:
            break
        if stripped.startswith("glob:"):
            rest = stripped[len("glob:") :].strip()
            if rest.startswith("[") and rest.endswith("]"):
                inner = rest[1:-1].strip()
                if not inner:
                    return []
                return [_strip_yaml_scalar(item) for item in inner.split(",") if item.strip()]
            if rest:
                return [_strip_yaml_scalar(rest)]

            glob_indent = indent
            globs: list[str] = []
            idx += 1
            while idx < len(lines):
                item_line = lines[idx]
                item_stripped = item_line.strip()
                if not item_stripped or item_stripped.startswith("#"):
                    idx += 1
                    continue
                item_indent = len(item_line) - len(item_line.lstrip(" "))
                if item_indent <= glob_indent or not item_stripped.startswith("- "):
                    break
                globs.append(_strip_yaml_scalar(item_stripped[2:]))
                idx += 1
            return globs
        idx += 1

    return []


@dataclass(frozen=True)
class WorkflowRunStep:
    workflow_file: str
    job_id: str
    step_name: str
    run_script: str


def extract_workflow_run_steps(workflow_path: Path) -> list[WorkflowRunStep]:
    """Extract `run:` step scripts from a GitHub Actions workflow YAML file without external deps."""
    lines = workflow_path.read_text(encoding="utf-8").splitlines()
    results: list[WorkflowRunStep] = []

    in_jobs = False
    current_job: str | None = None
    in_steps = False
    current_step_name = "<unnamed>"

    idx = 0
    while idx < len(lines):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            idx += 1
            continue

        indent = len(line) - len(line.lstrip(" "))

        if indent == 0:
            in_jobs = stripped == "jobs:"
            current_job = None
            in_steps = False
            idx += 1
            continue

        if not in_jobs:
            idx += 1
            continue

        if indent == 2 and stripped.endswith(":"):
            current_job = stripped[:-1].strip()
            in_steps = False
            current_step_name = "<unnamed>"
            idx += 1
            continue

        if indent == 4 and stripped == "steps:":
            in_steps = True
            current_step_name = "<unnamed>"
            idx += 1
            continue

        if indent <= 4 and not stripped.startswith("- "):
            if indent == 4 and stripped != "steps:":
                in_steps = False
            idx += 1
            continue

        if in_steps and current_job is not None:
            if stripped.startswith("- name:"):
                current_step_name = stripped[len("- name:") :].strip().strip("\"'")
                idx += 1
                continue
            if stripped.startswith("name:") and indent >= 6:
                current_step_name = stripped[len("name:") :].strip().strip("\"'")
                idx += 1
                continue

            run_match = re.match(r"^(?:-\s+)?run:\s*(.*)$", stripped)
            if run_match:
                run_indent = indent + (2 if stripped.startswith("- ") else 0)
                rest = run_match.group(1).strip()
                if rest and rest[0] in ("|", ">"):
                    block_lines: list[str] = []
                    idx += 1
                    block_indent: int | None = None
                    while idx < len(lines):
                        next_line = lines[idx]
                        if not next_line.strip():
                            block_lines.append("")
                            idx += 1
                            continue
                        next_indent = len(next_line) - len(next_line.lstrip(" "))
                        if next_indent <= run_indent:
                            break
                        if block_indent is None:
                            block_indent = next_indent
                        block_lines.append(next_line[min(block_indent, next_indent) :])
                        idx += 1
                    script = "\n".join(block_lines).rstrip("\n")
                    results.append(
                        WorkflowRunStep(
                            workflow_file=workflow_path.name,
                            job_id=current_job,
                            step_name=current_step_name,
                            run_script=script,
                        )
                    )
                    continue
                script = rest.strip("\"'")
                results.append(
                    WorkflowRunStep(
                        workflow_file=workflow_path.name,
                        job_id=current_job,
                        step_name=current_step_name,
                        run_script=script,
                    )
                )
                idx += 1
                continue

        idx += 1

    return results


class MiseTomlContractTests(unittest.TestCase):
    def _load_mise_tasks(self) -> dict[str, dict[str, object]]:
        with (REPO_ROOT / "mise.toml").open("rb") as fh:
            data = tomllib.load(fh)
        tasks = data.get("tasks", {})
        self.assertIsInstance(tasks, dict)
        return tasks

    def test_all_mise_tasks_are_single_line_and_reference_existing_scripts(self) -> None:
        tasks = self._load_mise_tasks()
        self.assertGreater(len(tasks), 0)

        for task_name, task_def in tasks.items():
            with self.subTest(task=task_name):
                run = task_def.get("run")
                if run is not None:
                    self.assertIsInstance(run, str)
                    assert isinstance(run, str)
                    self.assertNotIn(
                        "\n",
                        run.strip(),
                        msg=f"mise.toml task '{task_name}' contains a multi-line inline script; move logic to scripts/",
                    )
                    for ref in SCRIPT_REF_PATTERN.findall(run):
                        script_path = REPO_ROOT / ref
                        if ref == "scripts/tests":
                            self.assertTrue(
                                script_path.is_dir(),
                                msg=f"mise.toml task '{task_name}' references missing directory: {ref}",
                            )
                            continue
                        self.assertTrue(
                            script_path.is_file(),
                            msg=f"mise.toml task '{task_name}' references missing script: {ref}",
                        )
                        self.assertEqual(
                            script_path.suffix,
                            ".py",
                            msg=f"mise.toml task '{task_name}' should invoke a Python script: {ref}",
                        )

    def test_mise_task_depends_exist_and_have_no_cycles(self) -> None:
        tasks = self._load_mise_tasks()
        for task_name, task_def in tasks.items():
            deps = task_def.get("depends", [])
            if isinstance(deps, str):
                deps = [deps]
            for dep in deps:
                self.assertIn(
                    dep,
                    tasks,
                    msg=f"mise.toml task '{task_name}' depends on unknown task '{dep}'",
                )

        # Cycle detection via DFS
        visiting: set[str] = set()
        visited: set[str] = set()

        def visit(name: str) -> None:
            if name in visited:
                return
            self.assertNotIn(name, visiting, msg=f"Circular depends detected at '{name}'")
            visiting.add(name)
            deps = tasks[name].get("depends", [])
            if isinstance(deps, str):
                deps = [deps]
            for dep in deps:
                visit(dep)
            visiting.remove(name)
            visited.add(name)

        for name in tasks:
            visit(name)


class DprintConfigContractTests(unittest.TestCase):
    def _load_config(self) -> dict[str, object]:
        # Successful json.loads confirms standard JSON without comments or trailing commas.
        data = json.loads((REPO_ROOT / "dprint.json").read_text(encoding="utf-8"))
        self.assertIsInstance(data, dict)
        return data

    def test_dprint_json_is_standard_json_without_trailing_commas(self) -> None:
        config = self._load_config()
        json_section = config.get("json")
        self.assertIsInstance(json_section, dict)
        assert isinstance(json_section, dict)
        self.assertEqual(json_section.get("trailingCommas"), "never")

    def test_dprint_json_excludes_lock_files(self) -> None:
        excludes = self._load_config().get("excludes")
        self.assertIsInstance(excludes, list)
        assert isinstance(excludes, list)
        for expected in (".github/workflows/actions.lock", "mise.lock"):
            self.assertIn(expected, excludes)

    def test_all_dprint_plugins_are_pinned_with_sha256_checksum(self) -> None:
        plugins = self._load_config().get("plugins")
        self.assertIsInstance(plugins, list)
        assert isinstance(plugins, list)
        self.assertGreater(len(plugins), 0)
        for spec in plugins:
            with self.subTest(plugin=spec):
                self.assertTrue(
                    is_pinned_dprint_plugin(spec),
                    msg=f"dprint.json plugin must be '<name>@<X.Y.Z>@<sha256>': {spec!r}",
                )

    def test_dprint_json_does_not_include_ruff_plugin_or_section(self) -> None:
        config = self._load_config()
        self.assertNotIn("ruff", config)
        plugins = config.get("plugins")
        self.assertIsInstance(plugins, list)
        assert isinstance(plugins, list)
        for spec in plugins:
            self.assertNotIn("@dprint/ruff", str(spec))

    def test_pinned_plugin_validator_accepts_npm_and_wasm_url_specs(self) -> None:
        checksum = "a" * 64
        for spec in (
            f"npm:@dprint/json@0.28.3@{checksum}",
            f"npm:dprint-plugin-yaml@0.6.0@{checksum}",
            f"https://plugins.dprint.dev/json-0.21.0.wasm@{checksum}",
            f"https://plugins.dprint.dev/g-plane/markup_fmt-v0.28.0.wasm@{checksum}",
        ):
            with self.subTest(spec=spec):
                self.assertTrue(is_pinned_dprint_plugin(spec))

    def test_pinned_plugin_validator_rejects_unpinned_specs(self) -> None:
        checksum = "a" * 64
        invalid_specs: list[tuple[str, object]] = [
            ("missing_checksum_npm", "npm:@dprint/json@0.28.3"),
            ("missing_checksum_url", "https://plugins.dprint.dev/json-0.21.0.wasm"),
            ("short_checksum", f"npm:@dprint/json@0.28.3@{'a' * 63}"),
            ("uppercase_checksum", f"npm:@dprint/json@0.28.3@{'A' * 64}"),
            ("latest_tag", f"npm:@dprint/json@latest@{checksum}"),
            ("missing_version_npm", f"npm:@dprint/json@{checksum}"),
            ("missing_version_url", f"https://plugins.dprint.dev/json.wasm@{checksum}"),
            ("insecure_url", f"http://plugins.dprint.dev/json-0.21.0.wasm@{checksum}"),
            ("non_string", 123),
        ]
        for label, spec in invalid_specs:
            with self.subTest(case=label):
                self.assertFalse(is_pinned_dprint_plugin(spec))


class RuffConfigContractTests(unittest.TestCase):
    def test_ruff_toml_is_valid_and_defines_strict_settings(self) -> None:
        with (REPO_ROOT / "ruff.toml").open("rb") as fh:
            config = tomllib.load(fh)
        self.assertEqual(config.get("target-version"), "py315")
        self.assertEqual(config.get("line-length"), 120)
        self.assertEqual(config.get("indent-width"), 4)
        self.assertIn("*.md", config.get("extend-exclude", []))

        lint = config.get("lint")
        self.assertIsInstance(lint, dict)
        assert isinstance(lint, dict)

        selected = set(lint.get("select", []))
        required_rules = {
            "B",
            "C4",
            "E",
            "F",
            "I",
            "ISC",
            "PERF",
            "PIE",
            "PTH",
            "RET",
            "RUF",
            "S",
            "SIM",
            "TC",
            "UP",
            "W",
        }
        self.assertTrue(required_rules.issubset(selected), msg=f"Missing rules: {sorted(required_rules - selected)}")
        self.assertNotIn("PT", selected)

        ignored = set(lint.get("ignore", []))
        for code in ("ISC001", "RUF001", "RUF002", "RUF003"):
            self.assertIn(code, ignored)

        per_file = lint.get("per-file-ignores", {})
        self.assertIsInstance(per_file, dict)
        self.assertIn("S101", per_file.get("scripts/tests/**", []))


class LefthookContractTests(unittest.TestCase):
    def test_all_lefthook_mise_tasks_exist_and_test_scripts_globs_cover_configs(self) -> None:
        with (REPO_ROOT / "mise.toml").open("rb") as fh:
            mise_tasks = set(tomllib.load(fh).get("tasks", {}).keys())

        lefthook_text = (REPO_ROOT / "lefthook.yml").read_text(encoding="utf-8")
        referenced_tasks = MISE_RUN_PATTERN.findall(lefthook_text)
        self.assertGreater(len(referenced_tasks), 0)
        for task_name in referenced_tasks:
            with self.subTest(task=task_name):
                self.assertIn(
                    task_name,
                    mise_tasks,
                    msg=f"lefthook.yml references unknown mise task '{task_name}'",
                )

        for expected_glob in (
            '"scripts/**"',
            '"mise.toml"',
            '"lefthook.yml"',
            '"dprint.json"',
            '"ruff.toml"',
            '".github/arbitre.yaml"',
            '".github/actions/**"',
            '".github/workflows/*.yml"',
        ):
            self.assertIn(expected_glob, lefthook_text)

        self.assertIn("mise run lint:swift\n", lefthook_text)
        self.assertIn("mise run format:python {staged_files}", lefthook_text)
        self.assertIn("mise run lint:python {staged_files}", lefthook_text)
        self.assertIn("mise run lint:python\n", lefthook_text)

    def test_extract_lefthook_job_globs_handles_scalar_inline_and_block_lists(self) -> None:
        sample = """\
pre-commit:
  jobs:
    - name: block-job
      glob:
        - "specs/quint/**"
        # comment
        - 'Sources/A.swift'
      run: echo block
    - name: scalar-job
      glob: "*.py"
      run: echo scalar
    - name: inline-job
      glob: ["a.swift", 'b.c']
      run: echo inline
    - name: empty-inline-job
      glob: []
      run: echo empty
    - name: no-glob-job
      run: echo none
"""
        self.assertEqual(
            extract_lefthook_job_globs(sample, "block-job"),
            ["specs/quint/**", "Sources/A.swift"],
        )
        self.assertEqual(extract_lefthook_job_globs(sample, "scalar-job"), ["*.py"])
        self.assertEqual(extract_lefthook_job_globs(sample, "inline-job"), ["a.swift", "b.c"])
        self.assertEqual(extract_lefthook_job_globs(sample, "empty-inline-job"), [])
        self.assertEqual(extract_lefthook_job_globs(sample, "no-glob-job"), [])
        with self.assertRaises(LookupError):
            extract_lefthook_job_globs(sample, "missing-job")

    def test_check_formal_globs_cover_specs_and_script_only_and_source_files_exist(self) -> None:
        lefthook_text = (REPO_ROOT / "lefthook.yml").read_text(encoding="utf-8")
        globs = extract_lefthook_job_globs(lefthook_text, "check:formal")
        self.assertEqual(
            globs,
            ["specs/quint/**", "scripts/check-formal.py", "scripts/lib/formal_suites.py"],
            msg=(
                "lefthook.yml check:formal glob must stay scoped to "
                "specs/quint/**, scripts/check-formal.py, and scripts/lib/formal_suites.py"
            ),
        )

        suites = formal_suites.load_spec_suites(REPO_ROOT)
        self.assertGreater(len(suites), 0)

        for suite in suites:
            with self.subTest(spec=suite.rel_path):
                self.assertGreater(len(suite.source_files), 0)
                for src in suite.source_files:
                    self.assertTrue(
                        (REPO_ROOT / src).is_file(),
                        msg=f"suites.toml source file does not exist: {src}",
                    )


class ScriptsHygieneContractTests(unittest.TestCase):
    def test_all_top_level_scripts_are_executable_valid_python(self) -> None:
        top_level_files = sorted(p for p in SCRIPTS_DIR.iterdir() if p.is_file())
        self.assertGreater(len(top_level_files), 0)

        for script_path in top_level_files:
            with self.subTest(script=script_path.name):
                self.assertEqual(
                    script_path.suffix,
                    ".py",
                    msg=f"Non-Python script found under scripts/: {script_path.name}",
                )
                first_line = script_path.read_text(encoding="utf-8").splitlines()[0]
                self.assertEqual(first_line, "#!/usr/bin/env python3")
                self.assertTrue(
                    os.access(script_path, os.X_OK),
                    msg=f"Script is not executable: {script_path.name}",
                )
                with tempfile.TemporaryDirectory() as tmp:
                    py_compile.compile(
                        str(script_path),
                        cfile=str(Path(tmp) / f"{script_path.stem}.pyc"),
                        doraise=True,
                    )

    def test_every_script_is_referenced_and_has_unit_tests(self) -> None:
        top_level_scripts = sorted(p.name for p in SCRIPTS_DIR.glob("*.py"))

        config_blobs: list[str] = [
            (REPO_ROOT / "mise.toml").read_text(encoding="utf-8"),
            (REPO_ROOT / "lefthook.yml").read_text(encoding="utf-8"),
            *[p.read_text(encoding="utf-8") for p in sorted(WORKFLOWS_DIR.glob("*.yml"))],
        ]
        combined_configs = "\n".join(config_blobs)

        test_blobs = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SCRIPTS_DIR / "tests").glob("test_*.py")))

        for script_name in top_level_scripts:
            with self.subTest(script=script_name):
                self.assertIn(
                    f"scripts/{script_name}",
                    combined_configs,
                    msg=f"Script scripts/{script_name} is not referenced by mise.toml or workflows",
                )
                self.assertIn(
                    f'"{script_name}"',
                    test_blobs,
                    msg=f"Script {script_name} is not loaded by any test under scripts/tests/",
                )

    def test_lib_modules_are_valid_python_and_referenced_by_scripts_and_tests(self) -> None:
        lib_dir = SCRIPTS_DIR / "lib"
        if not lib_dir.is_dir():
            return

        lib_modules = sorted(
            p for p in lib_dir.rglob("*.py") if p.is_file() and "__pycache__" not in p.relative_to(lib_dir).parts
        )
        self.assertGreater(len(lib_modules), 0)

        script_blobs = "\n".join(p.read_text(encoding="utf-8") for p in sorted(SCRIPTS_DIR.glob("*.py")))
        test_blobs = "\n".join(p.read_text(encoding="utf-8") for p in sorted((SCRIPTS_DIR / "tests").glob("test_*.py")))

        for module_path in lib_modules:
            rel_no_suffix = module_path.relative_to(lib_dir).with_suffix("")
            dotted_name = "lib." + ".".join(rel_no_suffix.parts)
            module_stem = rel_no_suffix.parts[-1]
            with self.subTest(module=dotted_name):
                with tempfile.TemporaryDirectory() as tmp:
                    py_compile.compile(
                        str(module_path),
                        cfile=str(Path(tmp) / f"{module_stem}.pyc"),
                        doraise=True,
                    )
                self.assertIn(
                    dotted_name,
                    script_blobs,
                    msg=f"Library module {dotted_name} is not referenced by any top-level script under scripts/",
                )
                self.assertTrue(
                    f'load_lib_module("{module_stem}")' in test_blobs or dotted_name in test_blobs,
                    msg=f"Library module {dotted_name} is not tested under scripts/tests/",
                )


class WorkflowContractTests(unittest.TestCase):
    def test_workflows_reference_existing_tasks_and_scripts_and_limit_inline_runs(self) -> None:
        with (REPO_ROOT / "mise.toml").open("rb") as fh:
            mise_tasks = set(tomllib.load(fh).get("tasks", {}).keys())

        workflow_files = sorted(WORKFLOWS_DIR.glob("*.yml"))
        self.assertGreater(len(workflow_files), 0)

        for wf in workflow_files:
            steps = extract_workflow_run_steps(wf)
            self.assertGreater(len(steps), 0, msg=f"No run steps extracted from {wf.name}")
            for step in steps:
                with self.subTest(workflow=step.workflow_file, job=step.job_id, step=step.step_name):
                    for task_name in MISE_RUN_PATTERN.findall(step.run_script):
                        self.assertIn(
                            task_name,
                            mise_tasks,
                            msg=f"{step.workflow_file} ({step.step_name}) references unknown mise task '{task_name}'",
                        )
                    for ref in SCRIPT_REF_PATTERN.findall(step.run_script):
                        self.assertTrue(
                            (REPO_ROOT / ref).is_file(),
                            msg=f"{step.workflow_file} ({step.step_name}) references missing script '{ref}'",
                        )

                    non_empty_lines = [line for line in step.run_script.splitlines() if line.strip()]
                    self.assertLessEqual(
                        len(non_empty_lines),
                        MAX_INLINE_WORKFLOW_RUN_LINES,
                        msg=(
                            f"{step.workflow_file} / {step.job_id} / '{step.step_name}' has "
                            f"{len(non_empty_lines)} inline lines (max {MAX_INLINE_WORKFLOW_RUN_LINES}); "
                            "extract logic into scripts/."
                        ),
                    )

    def test_mise_setup_is_centralized_with_minimum_release_age_matching_mise_toml(self) -> None:
        with (REPO_ROOT / "mise.toml").open("rb") as fh:
            mise_config = tomllib.load(fh)
        settings = mise_config.get("settings", {})
        self.assertIsInstance(settings, dict)
        expected_age = settings.get("minimum_release_age")
        self.assertIsInstance(expected_age, str)
        assert isinstance(expected_age, str)
        self.assertTrue(expected_age.strip(), msg="mise.toml settings.minimum_release_age must be non-empty")

        action_path = REPO_ROOT / ".github" / "actions" / "setup-mise" / "action.yml"
        self.assertTrue(action_path.is_file(), msg=f"Missing local composite action: {action_path}")
        action_text = action_path.read_text(encoding="utf-8")
        self.assertRegex(
            action_text, r"(?m)^\s*uses:\s*jdx/mise-action@", msg="setup-mise action must use jdx/mise-action"
        )
        match = re.search(r"^\s*minimum_release_age:\s*['\"]?([^'\"\s]+)['\"]?\s*$", action_text, re.MULTILINE)
        self.assertIsNotNone(match, msg="setup-mise action must specify minimum_release_age")
        assert match is not None
        self.assertEqual(
            match.group(1),
            expected_age,
            msg="setup-mise action minimum_release_age must match mise.toml settings.minimum_release_age",
        )

        workflow_files = sorted(WORKFLOWS_DIR.glob("*.yml"))
        uses_local_action = False
        for wf in workflow_files:
            wf_text = wf.read_text(encoding="utf-8")
            with self.subTest(workflow=wf.name):
                self.assertNotIn(
                    "jdx/mise-action",
                    wf_text,
                    msg=f"{wf.name} must use $/.github/actions/setup-mise instead of calling jdx/mise-action directly",
                )
            if "uses: $/.github/actions/setup-mise" in wf_text:
                uses_local_action = True
        self.assertTrue(uses_local_action, msg="At least one workflow must use $/.github/actions/setup-mise")


class GenMCDockerContractTests(unittest.TestCase):
    def test_genmc_dockerfile_from_instructions_are_pinned_with_tag_and_digest(self) -> None:
        dockerfile = REPO_ROOT / "specs" / "genmc" / "Dockerfile"
        self.assertTrue(dockerfile.is_file(), msg="Missing specs/genmc/Dockerfile")

        from_lines = [
            line.strip()
            for line in dockerfile.read_text(encoding="utf-8").splitlines()
            if line.strip().upper().startswith("FROM ")
        ]
        self.assertGreater(len(from_lines), 0, msg="specs/genmc/Dockerfile must contain at least one FROM instruction")

        pinned_pattern = re.compile(r"^FROM\s+(?:--platform=\S+\s+)?\S+:\S+@sha256:[0-9a-f]{64}(?:\s+AS\s+\S+)?$")
        for line in from_lines:
            with self.subTest(from_line=line):
                self.assertRegex(
                    line,
                    pinned_pattern,
                    msg=f"Dockerfile FROM instruction must pin both tag and sha256 digest: {line}",
                )


if __name__ == "__main__":
    unittest.main()
