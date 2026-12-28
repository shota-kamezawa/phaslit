from __future__ import annotations

import importlib
import unittest
from pathlib import Path

from _loader import load_lib_module

usage_env = load_lib_module("usage_env")


class UsageEnvTests(unittest.TestCase):
    def test_module_reloads_cleanly(self) -> None:
        reloaded = importlib.reload(usage_env)
        self.assertFalse(reloaded.usage_bool("force", environ={}))

    def test_usage_bool_parses_truthy_falsy_and_default(self) -> None:
        self.assertFalse(usage_env.usage_bool("force", environ={}))
        self.assertTrue(usage_env.usage_bool("force", environ={}, default=True))
        self.assertFalse(usage_env.usage_bool("force", environ={"usage_force": ""}))
        self.assertTrue(usage_env.usage_bool("force", environ={"usage_force": "true"}))
        self.assertTrue(usage_env.usage_bool("force", environ={"usage_force": "TRUE"}))
        self.assertTrue(usage_env.usage_bool("force", environ={"usage_force": "1"}))
        self.assertFalse(usage_env.usage_bool("force", environ={"usage_force": "false"}))
        self.assertFalse(usage_env.usage_bool("force", environ={"usage_force": "0"}))

    def test_usage_str_and_path(self) -> None:
        self.assertIsNone(usage_env.usage_str("spec", environ={}))
        self.assertEqual(usage_env.usage_str("spec", environ={}, default="all"), "all")
        self.assertEqual(usage_env.usage_str("spec", environ={"usage_spec": ""}, default="all"), "all")
        self.assertEqual(usage_env.usage_str("spec", environ={"usage_spec": "Swap"}), "Swap")
        self.assertEqual(usage_env.usage_str("spec", environ={"usage_spec": "  "}), "  ")

        self.assertIsNone(usage_env.usage_path("root", environ={}))
        self.assertEqual(usage_env.usage_path("root", environ={}, default=Path("/repo")), Path("/repo"))
        self.assertEqual(usage_env.usage_path("root", environ={"usage_root": "/work/repo"}), Path("/work/repo"))

    def test_usage_int_parses_and_validates_minimum(self) -> None:
        self.assertIsNone(usage_env.usage_int("max_samples", environ={}))
        self.assertEqual(usage_env.usage_int("max_samples", environ={}, default=25), 25)
        self.assertEqual(usage_env.usage_int("max_samples", environ={"usage_max_samples": "50"}, minimum=1), 50)

        with self.assertRaisesRegex(ValueError, "--max-samples must be an integer"):
            usage_env.usage_int("max_samples", environ={"usage_max_samples": "abc"})
        with self.assertRaisesRegex(ValueError, "--max-samples must be >= 1"):
            usage_env.usage_int("max_samples", environ={"usage_max_samples": "0"}, minimum=1)

    def test_usage_list_splits_shell_quoted_values(self) -> None:
        self.assertEqual(usage_env.usage_list("paths", environ={}), [])
        self.assertEqual(usage_env.usage_list("paths", environ={"usage_paths": "   "}), [])
        self.assertEqual(
            usage_env.usage_list("paths", environ={"usage_paths": "'a b.py' c.py"}),
            ["a b.py", "c.py"],
        )


if __name__ == "__main__":
    unittest.main()
