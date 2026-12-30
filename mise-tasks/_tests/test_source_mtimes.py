from __future__ import annotations

import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from _loader import load_lib_module

source_mtimes = load_lib_module("source_mtimes")


def _write_with_mtime(path: Path, content: str, mtime_ns: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    os.utime(path, ns=(mtime_ns, mtime_ns))


class SourceMtimesTests(unittest.TestCase):
    def test_save_and_restore_preserves_nanosecond_mtimes_for_matching_files_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Package.swift"
            src_a = root / "Sources" / "Core" / "A.swift"
            src_b = root / "Sources" / "Core" / "B.swift"
            test_a = root / "Tests" / "ATests.swift"
            ds_store = root / "Sources" / ".DS_Store"
            symlink_file = root / "Sources" / "Link.swift"

            orig_pkg_ns = 1_700_000_001_123_456_789
            orig_a_ns = 1_700_000_002_234_567_890
            orig_b_ns = 1_700_000_003_345_678_901
            orig_test_ns = 1_700_000_004_456_789_012

            _write_with_mtime(pkg, "// pkg\n", orig_pkg_ns)
            _write_with_mtime(src_a, "let a = 1\n", orig_a_ns)
            _write_with_mtime(src_b, "let b = 2\n", orig_b_ns)
            _write_with_mtime(test_a, "let t = 3\n", orig_test_ns)
            _write_with_mtime(ds_store, "ignored", orig_a_ns)
            symlink_file.symlink_to(src_a)

            manifest = root / ".build" / ".source-mtimes.json"
            count = source_mtimes.save_source_mtimes(root, manifest)
            self.assertEqual(count, 4)

            payload = json.loads(manifest.read_text(encoding="utf-8"))
            self.assertEqual(payload["version"], source_mtimes.MANIFEST_VERSION)
            self.assertEqual(
                sorted(payload["files"].keys()),
                ["Package.swift", "Sources/Core/A.swift", "Sources/Core/B.swift", "Tests/ATests.swift"],
            )

            # Simulate a fresh checkout resetting all mtimes, modifying B.swift, and adding C.swift.
            checkout_ns = 1_750_000_000_987_654_321
            for path in (pkg, src_a, test_a):
                os.utime(path, ns=(checkout_ns, checkout_ns))
            _write_with_mtime(src_b, "let b = 999\n", checkout_ns)
            src_c = root / "Sources" / "Core" / "C.swift"
            _write_with_mtime(src_c, "let c = 3\n", checkout_ns)

            summary = source_mtimes.restore_source_mtimes(root, manifest)
            self.assertIsNotNone(summary)
            assert summary is not None
            self.assertEqual(summary.restored, 3)
            self.assertEqual(summary.unchanged, 0)
            self.assertEqual(summary.modified, 1)
            self.assertEqual(summary.untracked, 1)

            self.assertEqual(pkg.stat().st_mtime_ns, orig_pkg_ns)
            self.assertEqual(src_a.stat().st_mtime_ns, orig_a_ns)
            self.assertEqual(test_a.stat().st_mtime_ns, orig_test_ns)
            self.assertEqual(src_b.stat().st_mtime_ns, checkout_ns)
            self.assertEqual(src_c.stat().st_mtime_ns, checkout_ns)

            # Second restore with no changes reports unchanged instead of restored.
            second = source_mtimes.restore_source_mtimes(root, manifest)
            assert second is not None
            self.assertEqual(second.restored, 0)
            self.assertEqual(second.unchanged, 3)
            self.assertEqual(second.modified, 1)
            self.assertEqual(second.untracked, 1)

            # Saving after partial restore preserves original mtimes for unchanged files
            # and records the new checkout mtime for modified/new files.
            saved_after = source_mtimes.save_source_mtimes(root, manifest)
            self.assertEqual(saved_after, 5)
            updated = json.loads(manifest.read_text(encoding="utf-8"))
            self.assertEqual(updated["files"]["Sources/Core/A.swift"]["mtime_ns"], orig_a_ns)
            self.assertEqual(updated["files"]["Sources/Core/B.swift"]["mtime_ns"], checkout_ns)
            self.assertEqual(updated["files"]["Sources/Core/C.swift"]["mtime_ns"], checkout_ns)

    def test_restore_skips_cleanly_when_manifest_missing_or_invalid(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / ".build" / ".source-mtimes.json"

            out = io.StringIO()
            with redirect_stdout(out):
                code = source_mtimes.run_source_mtimes("restore", root_dir=root)
            self.assertEqual(code, 0)
            self.assertIn("Skipped source mtime restore", out.getvalue())

            # Corrupt JSON
            manifest.parent.mkdir(parents=True, exist_ok=True)
            manifest.write_text("{not-json", encoding="utf-8")
            err = io.StringIO()
            with redirect_stderr(err), redirect_stdout(io.StringIO()):
                code = source_mtimes.run_source_mtimes("restore", root_dir=root)
            self.assertEqual(code, 0)
            self.assertIn("Failed to read source mtime manifest", err.getvalue())

            # Unsupported version
            manifest.write_text(json.dumps({"version": 999, "files": {}}), encoding="utf-8")
            err = io.StringIO()
            with redirect_stderr(err), redirect_stdout(io.StringIO()):
                code = source_mtimes.run_source_mtimes("restore", root_dir=root)
            self.assertEqual(code, 0)
            self.assertIn("unsupported source mtime manifest", err.getvalue())

            # Malformed files field
            manifest.write_text(json.dumps({"version": 1, "files": []}), encoding="utf-8")
            err = io.StringIO()
            with redirect_stderr(err), redirect_stdout(io.StringIO()):
                code = source_mtimes.run_source_mtimes("restore", root_dir=root)
            self.assertEqual(code, 0)
            self.assertIn("malformed source mtime manifest", err.getvalue())

    def test_run_source_mtimes_save_and_restore_cli_and_invalid_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "Sources" / "App.swift"
            orig_ns = 1_710_000_000_111_222_333
            _write_with_mtime(src, "print(1)\n", orig_ns)

            out = io.StringIO()
            with redirect_stdout(out):
                code = source_mtimes.run_source_mtimes("save", manifest_path="custom/mtimes.json", root_dir=root)
            self.assertEqual(code, 0)
            self.assertIn("Saved source mtime manifest (1 files)", out.getvalue())

            checkout_ns = 1_760_000_000_000_000_000
            os.utime(src, ns=(checkout_ns, checkout_ns))

            out = io.StringIO()
            with redirect_stdout(out):
                code = source_mtimes.run_source_mtimes(
                    "restore",
                    manifest_path=root / "custom" / "mtimes.json",
                    root_dir=root,
                )
            self.assertEqual(code, 0)
            self.assertIn("restored=1", out.getvalue())
            self.assertEqual(src.stat().st_mtime_ns, orig_ns)

            err = io.StringIO()
            with redirect_stderr(err):
                bad_code = source_mtimes.run_source_mtimes("invalid", root_dir=root)
            self.assertEqual(bad_code, 2)
            self.assertIn("Unsupported mode", err.getvalue())

    def test_restore_ignores_malformed_file_entries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "Sources" / "App.swift"
            checkout_ns = 1_760_000_000_000_000_000
            _write_with_mtime(src, "print(1)\n", checkout_ns)

            manifest = root / ".build" / ".source-mtimes.json"
            manifest.parent.mkdir(parents=True, exist_ok=True)
            manifest.write_text(
                json.dumps(
                    {
                        "version": 1,
                        "files": {
                            "Sources/App.swift": {"sha256": "abc", "mtime_ns": True},
                            "Sources/Other.swift": "not-a-dict",
                        },
                    }
                ),
                encoding="utf-8",
            )

            summary = source_mtimes.restore_source_mtimes(root, manifest)
            assert summary is not None
            self.assertEqual(summary.untracked, 1)
            self.assertEqual(src.stat().st_mtime_ns, checkout_ns)


if __name__ == "__main__":
    unittest.main()
