#!/usr/bin/env python3
"""Unit tests for `scripts/check_version_sync.py`."""

from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import check_version_sync  # noqa: E402


def _write_lf(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8", newline="\n")


def _build_fixture_repo(root: Path, ver: str = "0.2.2") -> None:
    _write_lf(root / "datalog" / "moon.mod", f'name = "wehhew/latticelog"\nversion = "{ver}"\n')
    for mod_rel in (
        "playground/moon.mod",
        "bindings/js/bridge/moon.mod",
        "tools/analysis_kit/moon.mod",
        "tools/ci_audit/moon.mod",
        "tools/codegen/moon.mod",
        "tools/souffle_diff/moon.mod",
    ):
        _write_lf(
            root / mod_rel,
            f'name = "wehhew/mod"\nversion = "{ver}"\nimport {{\n  "wehhew/latticelog@{ver}",\n}}\n',
        )
    _write_lf(
        root / "bindings/js/package.json",
        json.dumps({"name": "@latticelog/core", "version": ver}, indent=2) + "\n",
    )
    _write_lf(
        root / "bindings/js/src/index.ts",
        f'export const VERSION: string = "{ver}";\n',
    )
    _write_lf(
        root / "scripts/build_playground.mjs",
        f"const EXPECTED_VERSION = '{ver}';\n",
    )
    _write_lf(
        root / "scripts/build_npm_core.mjs",
        f'export const EXPECTED_VERSION = "{ver}";\n',
    )


class VersionSyncTests(unittest.TestCase):
    def test_real_repo_passes(self) -> None:
        expected, errors = check_version_sync.check_version_sync(REPO_ROOT)
        self.assertIsNotNone(expected)
        self.assertEqual(errors, [])
        self.assertEqual(check_version_sync.main(["--repo-root", str(REPO_ROOT)]), 0)

    def test_tampering_each_target_triggers_nonzero_and_exact_path(self) -> None:
        tamper_cases = [
            ("playground/moon.mod", lambda s: s.replace('version = "0.2.2"', 'version = "0.2.1"')),
            (
                "tools/ci_audit/moon.mod",
                lambda s: s.replace('"wehhew/latticelog@0.2.2"', '"wehhew/latticelog@0.2.0"'),
            ),
            (
                "bindings/js/bridge/moon.mod",
                lambda s: s.replace('version = "0.2.2"', 'version = "0.9.9"'),
            ),
            ("bindings/js/package.json", lambda s: s.replace('"0.2.2"', '"0.2.3"')),
            ("bindings/js/src/index.ts", lambda s: s.replace('"0.2.2"', '"0.2.0"')),
            ("scripts/build_playground.mjs", lambda s: s.replace("'0.2.2'", "'0.2.1'")),
            ("scripts/build_npm_core.mjs", lambda s: s.replace('"0.2.2"', '"0.2.1"')),
        ]
        for rel, mutator in tamper_cases:
            with self.subTest(target=rel):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _build_fixture_repo(root)
                    target = root / rel
                    target.write_text(
                        mutator(target.read_text(encoding="utf-8")),
                        encoding="utf-8",
                        newline="\n",
                    )
                    _, errors = check_version_sync.check_version_sync(root)
                    self.assertTrue(errors, f"expected error when tampering {rel}")
                    self.assertTrue(
                        any(rel in e for e in errors),
                        f"expected exact path {rel} in errors: {errors}",
                    )
                    self.assertEqual(check_version_sync.main(["--repo-root", str(root)]), 1)


if __name__ == "__main__":
    unittest.main()
