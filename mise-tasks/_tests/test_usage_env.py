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
        # Given
        cases = (
            ("missing with default False", {}, False, False),
            ("missing with default True", {}, True, True),
            ("empty string -> False", {"usage_force": ""}, False, False),
            ("lowercase true -> True", {"usage_force": "true"}, False, True),
            ("uppercase TRUE -> True", {"usage_force": "TRUE"}, False, True),
            ("numeric 1 -> True", {"usage_force": "1"}, False, True),
            ("lowercase false -> False", {"usage_force": "false"}, False, False),
            ("numeric 0 -> False", {"usage_force": "0"}, False, False),
        )

        for label, environ, default, expected in cases:
            with self.subTest(case=label):
                # When
                actual = usage_env.usage_bool("force", environ=environ, default=default)

                # Then
                self.assertEqual(actual, expected)

    def test_usage_str_and_path(self) -> None:
        # Given
        str_cases = (
            ("missing without default -> None", {}, None, None),
            ("missing with default -> default", {}, "all", "all"),
            ("empty string falls back to default", {"usage_spec": ""}, "all", "all"),
            ("non-empty value returned verbatim", {"usage_spec": "Swap"}, None, "Swap"),
            ("whitespace value preserved", {"usage_spec": "  "}, None, "  "),
        )
        path_cases = (
            ("missing without default -> None", {}, None, None),
            ("missing with default -> default", {}, Path("/repo"), Path("/repo")),
            ("explicit path converted to Path", {"usage_root": "/work/repo"}, None, Path("/work/repo")),
        )

        for label, environ, default, expected in str_cases:
            with self.subTest(kind="str", case=label):
                # When
                actual = usage_env.usage_str("spec", environ=environ, default=default)

                # Then
                self.assertEqual(actual, expected)

        for label, environ, default, expected in path_cases:
            with self.subTest(kind="path", case=label):
                # When
                actual = usage_env.usage_path("root", environ=environ, default=default)

                # Then
                self.assertEqual(actual, expected)

    def test_usage_int_parses_and_validates_minimum(self) -> None:
        # Given
        valid_cases = (
            ("missing without default -> None", {}, None, None, None),
            ("missing with default -> default", {}, 25, None, 25),
            ("valid integer above minimum", {"usage_max_samples": "50"}, None, 1, 50),
        )

        for label, environ, default, minimum, expected in valid_cases:
            with self.subTest(kind="valid", case=label):
                # When
                actual = usage_env.usage_int(
                    "max_samples",
                    environ=environ,
                    default=default,
                    minimum=minimum,
                )

                # Then
                self.assertEqual(actual, expected)

        with self.assertRaisesRegex(ValueError, "--max-samples must be an integer"):
            usage_env.usage_int("max_samples", environ={"usage_max_samples": "abc"})
        with self.assertRaisesRegex(ValueError, "--max-samples must be >= 1"):
            usage_env.usage_int("max_samples", environ={"usage_max_samples": "0"}, minimum=1)

    def test_usage_list_splits_shell_quoted_values(self) -> None:
        # Given
        cases = (
            ("missing -> empty list", {}, []),
            ("whitespace only -> empty list", {"usage_paths": "   "}, []),
            ("shell-quoted tokens preserved", {"usage_paths": "'a b.py' c.py"}, ["a b.py", "c.py"]),
        )

        for label, environ, expected in cases:
            with self.subTest(case=label):
                # When
                actual = usage_env.usage_list("paths", environ=environ)

                # Then
                self.assertEqual(actual, expected)


if __name__ == "__main__":
    unittest.main()
