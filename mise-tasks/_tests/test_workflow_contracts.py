from __future__ import annotations

import json
import os
import py_compile
import re
import subprocess
import tempfile
import tomllib
import unittest
from dataclasses import dataclass
from pathlib import Path

from _loader import load_lib_module

formal_suites = load_lib_module("formal_suites")

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
TASKS_DIR = REPO_ROOT / "mise-tasks"
WORKFLOWS_DIR = REPO_ROOT / ".github" / "workflows"

MAX_INLINE_WORKFLOW_RUN_LINES = 5

MISE_RUN_PATTERN = re.compile(r"\bmise\s+run(?:\s+--[a-zA-Z0-9-]+)*\s+([A-Za-z0-9:_-]+)")
MISE_PASSTHROUGH_PATTERN = re.compile(r"\bmise\s+run\b[^\n]*\s--\s")
MISE_DIRECTIVE_PATTERN = re.compile(r"^# MISE (.+)$")
USAGE_DIRECTIVE_PATTERN = re.compile(r"^# USAGE ")
UNSPACED_DIRECTIVE_PATTERN = re.compile(r"^#(?:MISE|USAGE)\b", re.MULTILINE)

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


def discover_file_tasks(tasks_dir: Path = TASKS_DIR) -> dict[str, Path]:
    """Discover all mise file tasks under mise-tasks/ (excluding _lib and _tests)."""
    tasks: dict[str, Path] = {}
    for path in sorted(tasks_dir.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(tasks_dir)
        if any(part in ("_lib", "_tests", "__pycache__") or part.startswith(".") for part in rel.parts):
            continue
        parts = list(rel.with_suffix("").parts)
        if parts[-1] == "_default":
            parts = parts[:-1]
        task_name = ":".join(parts)
        tasks[task_name] = path
    return tasks


def parse_mise_header(task_path: Path) -> dict[str, object]:
    """Parse `# MISE key=value` directives from the top of a file task."""
    toml_lines: list[str] = []
    for idx, line in enumerate(task_path.read_text(encoding="utf-8").splitlines()):
        if idx == 0 and line.startswith("#!"):
            continue
        match = MISE_DIRECTIVE_PATTERN.match(line)
        if match:
            toml_lines.append(match.group(1))
        elif USAGE_DIRECTIVE_PATTERN.match(line) or not line.strip():
            continue
        else:
            break
    if not toml_lines:
        return {}
    return tomllib.loads("\n".join(toml_lines))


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
    def _load_mise_toml(self) -> dict[str, object]:
        with (REPO_ROOT / "mise.toml").open("rb") as fh:
            data = tomllib.load(fh)
        self.assertIsInstance(data, dict)
        return data

    def test_mise_toml_delegates_all_tasks_to_file_tasks(self) -> None:
        config = self._load_mise_toml()
        self.assertNotIn("tasks", config, msg="All tasks must be defined as file tasks under mise-tasks/")
        self.assertNotIn("task_templates", config, msg="task_templates must not be defined in mise.toml")

        task_config = config.get("task_config")
        self.assertIsInstance(task_config, dict)
        assert isinstance(task_config, dict)
        excludes = task_config.get("excludes")
        self.assertEqual(excludes, ["mise-tasks/_lib", "mise-tasks/_tests"])

        env = config.get("env")
        self.assertIsInstance(env, dict)
        assert isinstance(env, dict)
        self.assertEqual(env.get("PYTHONPATH"), "{{config_root}}/mise-tasks")


class DprintConfigContractTests(unittest.TestCase):
    def _load_config(self) -> dict[str, object]:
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
        self.assertIn("S101", per_file.get("mise-tasks/_tests/**", []))


class LefthookContractTests(unittest.TestCase):
    def test_all_lefthook_mise_tasks_exist_and_test_tasks_globs_cover_configs(self) -> None:
        mise_tasks = set(discover_file_tasks().keys())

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

        self.assertIsNone(
            MISE_PASSTHROUGH_PATTERN.search(lefthook_text),
            msg="lefthook.yml must not pass raw CLI arguments via '--'; define # USAGE options on the file task",
        )

        for expected_glob in (
            '".gitignore"',
            '"mise-tasks/**"',
            '"mise.toml"',
            '"lefthook.yml"',
            '"dprint.json"',
            '"ruff.toml"',
            '".github/arbitre.yaml"',
            '".github/actions/**"',
            '".github/workflows/*.yml"',
        ):
            self.assertIn(expected_glob, lefthook_text)

        self.assertIn("mise tasks validate\n", lefthook_text)
        self.assertEqual(
            extract_lefthook_job_globs(lefthook_text, "validate:tasks"),
            ["mise-tasks/**", "mise.toml"],
        )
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
            ["specs/quint/**", "mise-tasks/check/formal.py", "mise-tasks/_lib/formal_suites.py"],
            msg=(
                "lefthook.yml check:formal glob must stay scoped to "
                "specs/quint/**, mise-tasks/check/formal.py, and mise-tasks/_lib/formal_suites.py"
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


class FileTasksHygieneContractTests(unittest.TestCase):
    def test_all_file_tasks_have_valid_headers_shebang_and_syntax(self) -> None:
        tasks = discover_file_tasks()
        self.assertGreater(len(tasks), 0)

        for task_name, task_path in tasks.items():
            with self.subTest(task=task_name, path=task_path.relative_to(REPO_ROOT).as_posix()):
                self.assertTrue(
                    os.access(task_path, os.X_OK),
                    msg=f"File task must be executable: {task_path.relative_to(REPO_ROOT)}",
                )
                self.assertIn(
                    task_path.suffix,
                    {".py", ".sh"},
                    msg=f"Unsupported file task extension: {task_path}",
                )
                first_line = task_path.read_text(encoding="utf-8").splitlines()[0]
                expected_shebang = "#!/usr/bin/env python3" if task_path.suffix == ".py" else "#!/usr/bin/env bash"
                self.assertEqual(first_line, expected_shebang)
                content = task_path.read_text(encoding="utf-8")
                self.assertIsNone(
                    UNSPACED_DIRECTIVE_PATTERN.search(content),
                    msg=(
                        f"File task '{task_name}' must use '# MISE' / '# USAGE' with a space after '#' "
                        "for consistency across .py and .sh tasks"
                    ),
                )
                header = parse_mise_header(task_path)
                desc = header.get("description")
                self.assertIsInstance(desc, str)
                assert isinstance(desc, str)
                self.assertTrue(desc.strip(), msg=f"File task '{task_name}' must define a non-empty # MISE description")

                if task_path.suffix == ".py":
                    with tempfile.TemporaryDirectory() as tmp:
                        py_compile.compile(
                            str(task_path),
                            cfile=str(Path(tmp) / f"{task_path.stem}.pyc"),
                            doraise=True,
                        )

    def test_no_file_task_or_support_module_is_gitignored(self) -> None:
        paths = [
            *discover_file_tasks().values(),
            *(
                p
                for subdir in ("_lib", "_tests")
                for p in sorted((TASKS_DIR / subdir).rglob("*.py"))
                if p.is_file() and "__pycache__" not in p.parts
            ),
        ]
        rel_paths = sorted(p.relative_to(REPO_ROOT).as_posix() for p in paths)
        self.assertGreater(len(rel_paths), 0)
        proc = subprocess.run(  # noqa: S603  # fixed git check-ignore invocation
            ["git", "-C", str(REPO_ROOT), "check-ignore", "--", *rel_paths],  # noqa: S607  # uses git from PATH
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(
            proc.returncode,
            1,
            msg=f"File tasks or support modules matched .gitignore:\n{proc.stdout}{proc.stderr}",
        )
        self.assertEqual(proc.stdout, "")

    def test_support_files_under_lib_and_tests_are_not_executable(self) -> None:
        for subdir in ("_lib", "_tests"):
            base = TASKS_DIR / subdir
            self.assertTrue(base.is_dir(), msg=f"Missing support directory: {base}")
            for file_path in sorted(base.rglob("*.py")):
                if "__pycache__" in file_path.parts:
                    continue
                with self.subTest(path=file_path.relative_to(REPO_ROOT).as_posix()):
                    self.assertFalse(
                        os.access(file_path, os.X_OK),
                        msg=f"Support file must not be executable: {file_path.relative_to(REPO_ROOT)}",
                    )

    def test_every_python_file_task_has_unit_tests(self) -> None:
        tasks = discover_file_tasks()
        test_blobs = "\n".join(p.read_text(encoding="utf-8") for p in sorted((TASKS_DIR / "_tests").glob("test_*.py")))

        for task_name, task_path in tasks.items():
            if task_path.suffix != ".py":
                continue
            rel_path = task_path.relative_to(TASKS_DIR).as_posix()
            with self.subTest(task=task_name, rel_path=rel_path):
                self.assertIn(
                    f'"{rel_path}"',
                    test_blobs,
                    msg=f"Python file task {rel_path} is not loaded by any test under mise-tasks/_tests/",
                )

    def test_lib_modules_are_valid_python_and_referenced_by_tasks_and_tests(self) -> None:
        lib_dir = TASKS_DIR / "_lib"
        lib_modules = sorted(
            p for p in lib_dir.rglob("*.py") if p.is_file() and "__pycache__" not in p.relative_to(lib_dir).parts
        )
        self.assertGreater(len(lib_modules), 0)

        task_blobs = "\n".join(
            p.read_text(encoding="utf-8") for p in discover_file_tasks().values() if p.suffix == ".py"
        )
        test_blobs = "\n".join(p.read_text(encoding="utf-8") for p in sorted((TASKS_DIR / "_tests").glob("test_*.py")))

        for module_path in lib_modules:
            rel_no_suffix = module_path.relative_to(lib_dir).with_suffix("")
            dotted_name = "_lib." + ".".join(rel_no_suffix.parts)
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
                    task_blobs,
                    msg=f"Library module {dotted_name} is not referenced by any Python file task under mise-tasks/",
                )
                self.assertTrue(
                    f'load_lib_module("{module_stem}")' in test_blobs or dotted_name in test_blobs,
                    msg=f"Library module {dotted_name} is not tested under mise-tasks/_tests/",
                )

    def test_no_production_task_or_lib_duplicates_usage_text(self) -> None:
        production_files = [
            *discover_file_tasks().values(),
            *(p for p in sorted((TASKS_DIR / "_lib").rglob("*.py")) if p.is_file() and "__pycache__" not in p.parts),
        ]
        for file_path in production_files:
            content = file_path.read_text(encoding="utf-8")
            with self.subTest(path=file_path.relative_to(REPO_ROOT).as_posix()):
                self.assertNotIn(
                    "USAGE_TEXT",
                    content,
                    msg=(
                        f"{file_path.relative_to(REPO_ROOT)} must not define or reference USAGE_TEXT; "
                        "keep CLI usage in # MISE / # USAGE headers"
                    ),
                )

    def test_python_tasks_and_libs_do_not_use_sys_argv_or_argparse(self) -> None:
        python_files = [
            *(p for p in discover_file_tasks().values() if p.suffix == ".py"),
            *(p for p in sorted((TASKS_DIR / "_lib").rglob("*.py")) if p.is_file() and "__pycache__" not in p.parts),
        ]
        for file_path in python_files:
            content = file_path.read_text(encoding="utf-8")
            with self.subTest(path=file_path.relative_to(REPO_ROOT).as_posix()):
                self.assertNotIn(
                    "sys.argv",
                    content,
                    msg=(
                        f"{file_path.relative_to(REPO_ROOT)} must read CLI inputs from usage_* env vars, not sys.argv"
                    ),
                )
                self.assertNotIn(
                    "import argparse",
                    content,
                    msg=(
                        f"{file_path.relative_to(REPO_ROOT)} must read CLI inputs from usage_* env vars, not argparse"
                    ),
                )


class WorkflowContractTests(unittest.TestCase):
    def test_workflows_reference_existing_tasks_without_passthrough_and_limit_inline_runs(self) -> None:
        mise_tasks = set(discover_file_tasks().keys())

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
                    self.assertIsNone(
                        MISE_PASSTHROUGH_PATTERN.search(step.run_script),
                        msg=(
                            f"{step.workflow_file} ({step.step_name}) must not pass raw CLI arguments via '--'; "
                            "define # USAGE options on the file task"
                        ),
                    )

                    non_empty_lines = [line for line in step.run_script.splitlines() if line.strip()]
                    self.assertLessEqual(
                        len(non_empty_lines),
                        MAX_INLINE_WORKFLOW_RUN_LINES,
                        msg=(
                            f"{step.workflow_file} / {step.job_id} / '{step.step_name}' has "
                            f"{len(non_empty_lines)} inline lines (max {MAX_INLINE_WORKFLOW_RUN_LINES}); "
                            "extract logic into mise-tasks/."
                        ),
                    )

        lint_steps = extract_workflow_run_steps(WORKFLOWS_DIR / "ci-lint-and-security.yml")
        self.assertTrue(
            any(step.run_script == "mise tasks validate" for step in lint_steps),
            msg="ci-lint-and-security.yml must run 'mise tasks validate'",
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

    def test_workflows_restrict_cache_saves_to_main_branch(self) -> None:
        action_text = (REPO_ROOT / ".github" / "actions" / "setup-mise" / "action.yml").read_text(encoding="utf-8")
        self.assertRegex(
            action_text,
            r"(?m)^[ \t]*cache:[ \t]*\$\{\{[ \t]*inputs\.cache[ \t]*\}\}[ \t]*$",
            msg="setup-mise action must forward inputs.cache to jdx/mise-action",
        )
        cache_save_match = re.search(r"(?m)^[ \t]*cache_save:[ \t]*(\S.*)$", action_text)
        self.assertIsNotNone(cache_save_match, msg="setup-mise action must define cache_save for jdx/mise-action")
        assert cache_save_match is not None
        self.assertIn(
            "github.ref == 'refs/heads/main'",
            cache_save_match.group(1),
            msg="setup-mise action cache_save must default to main branch only",
        )

        for wf in sorted(WORKFLOWS_DIR.glob("*.yml")):
            wf_text = wf.read_text(encoding="utf-8")
            with self.subTest(workflow=wf.name):
                self.assertIsNone(
                    re.search(r"(?m)^[ \t]*(?:-[ \t]+)?uses:[ \t]*actions/cache@", wf_text),
                    msg=f"{wf.name} must split actions/cache into restore and save steps",
                )
                steps = _extract_workflow_step_blocks(wf_text)
                for step_block in steps:
                    if re.search(r"(?m)^[ \t]*(?:-[ \t]+)?uses:[ \t]*actions/cache/save@", step_block):
                        if_match = re.search(r"(?m)^[ \t]*if:[ \t]*(\S.*)$", step_block)
                        self.assertIsNotNone(
                            if_match,
                            msg=f"{wf.name} actions/cache/save step must restrict execution with an if condition",
                        )
                        assert if_match is not None
                        self.assertIn(
                            "github.ref == 'refs/heads/main'",
                            if_match.group(1),
                            msg=f"{wf.name} actions/cache/save step must restrict saving to refs/heads/main",
                        )

        release_text = (WORKFLOWS_DIR / "release.yml").read_text(encoding="utf-8")
        setup_mise_steps = [
            block
            for block in _extract_workflow_step_blocks(release_text)
            if re.search(r"(?m)^[ \t]*(?:-[ \t]+)?uses:[ \t]*\$/\.github/actions/setup-mise[ \t]*$", block)
        ]
        self.assertGreater(len(setup_mise_steps), 0, msg="release.yml must use $/.github/actions/setup-mise")
        for step_block in setup_mise_steps:
            self.assertRegex(
                step_block,
                r"(?m)^[ \t]*cache:[ \t]*false[ \t]*$",
                msg="release.yml setup-mise steps must disable caching with 'cache: false'",
            )


def _extract_workflow_step_blocks(workflow_text: str) -> list[str]:
    """Split a workflow YAML into raw step blocks under `steps:` without external deps."""
    blocks: list[str] = []
    lines = workflow_text.splitlines()
    in_steps = False
    steps_indent = 0
    item_indent: int | None = None
    current: list[str] = []

    def flush() -> None:
        if current:
            blocks.append("\n".join(current))
            current.clear()

    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            if item_indent is not None:
                current.append(line)
            continue

        indent = len(line) - len(line.lstrip(" "))
        if stripped == "steps:":
            flush()
            in_steps = True
            steps_indent = indent
            item_indent = None
            continue

        if not in_steps:
            continue

        if indent <= steps_indent and not (indent == steps_indent and stripped.startswith("- ")):
            flush()
            in_steps = False
            item_indent = None
            continue

        if stripped.startswith("- ") and (item_indent is None or indent == item_indent):
            flush()
            item_indent = indent
            current.append(line)
        elif item_indent is not None and indent > item_indent:
            current.append(line)
        else:
            flush()
            in_steps = False
            item_indent = None

    flush()
    return blocks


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
