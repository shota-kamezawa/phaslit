from __future__ import annotations

import importlib
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _loader import load_lib_module

repo = load_lib_module("repo")


class ResolveRepoRootTests(unittest.TestCase):
    def test_module_reloads_cleanly_and_defaults_to_repo_root(self) -> None:
        reloaded = importlib.reload(repo)
        resolved = reloaded.resolve_repo_root(environ={})
        self.assertTrue((resolved / "mise.toml").is_file())

    def test_prefers_mise_project_root_env_var(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            expected = Path(tmp).resolve()
            with mock.patch.dict("os.environ", {"MISE_PROJECT_ROOT": str(expected)}, clear=False):
                self.assertEqual(repo.resolve_repo_root(), expected)

    def test_ignores_nonexistent_mise_project_root_and_walks_up(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            (root / "mise.toml").write_text("[tools]\n", encoding="utf-8")
            nested = root / "mise-tasks" / "check" / "sample.py"
            nested.parent.mkdir(parents=True)
            nested.write_text("", encoding="utf-8")

            missing_dir = root / "does-not-exist"
            self.assertEqual(repo.resolve_repo_root(nested, environ={"MISE_PROJECT_ROOT": str(missing_dir)}), root)
            self.assertEqual(repo.resolve_repo_root(nested.parent, environ={}), root)

    def test_falls_back_to_module_ancestors_when_mise_toml_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            nested = root / "a" / "b" / "file.py"
            nested.parent.mkdir(parents=True)
            nested.write_text("", encoding="utf-8")

            resolved = repo.resolve_repo_root(nested, environ={})
            self.assertTrue((resolved / "mise.toml").is_file())


if __name__ == "__main__":
    unittest.main()
