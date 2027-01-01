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


def _build_fixture_repo(root: Path, ver: str = "0.2.2", js_ver: str | None = None) -> None:
    pkg_ver = ver if js_ver is None else js_ver
    _write_lf(root / "datalog" / "moon.mod", f'name = "wehhew/latticelog"\nversion = "{ver}"\n')
    _write_lf(
        root / "datalog" / "lib.mbt",
        f'pub fn version() -> String {{\n  "{ver}"\n}}\n',
    )
    _write_lf(
        root / "wit" / "latticelog.wit",
        f"package wehhew:latticelog@{ver};\n",
    )
    for mod_rel in (
        "test/moon.mod",
        "playground/moon.mod",
        "bindings/js/bridge/moon.mod",
        "bindings/wasm-universal/moon.mod",
        "examples/k8s_yaml_audit/moon.mod",
        "tools/analysis_kit/moon.mod",
        "tools/ci_audit/moon.mod",
        "tools/cli/moon.mod",
        "tools/codegen/moon.mod",
        "tools/souffle_diff/moon.mod",
    ):
        extra_dep = f'  "wehhew/latticelog_codegen@{ver}",\n' if mod_rel == "tools/cli/moon.mod" else ""
        _write_lf(
            root / mod_rel,
            f'name = "wehhew/mod"\nversion = "{ver}"\nimport {{\n  "wehhew/latticelog@{ver}",\n{extra_dep}}}\n',
        )
    _write_lf(
        root / "tools/cli/npm/cli/package.json",
        json.dumps(
            {
                "name": "@latticelog/cli",
                "version": ver,
                "optionalDependencies": {
                    "@latticelog/cli-linux-x64": ver,
                    "@latticelog/cli-linux-arm64": ver,
                    "@latticelog/cli-darwin-arm64": ver,
                    "@latticelog/cli-win32-x64": ver,
                },
            },
            indent=2,
        )
        + "\n",
    )
    _write_lf(
        root / "tools/lsp/package.json",
        json.dumps({"name": "@latticelog/lsp", "version": ver}, indent=2) + "\n",
    )
    _write_lf(
        root / "editors/vscode/package.json",
        json.dumps({"name": "latticelog-vscode", "version": ver}, indent=2) + "\n",
    )
    _write_lf(
        root / "bindings/js/package.json",
        json.dumps({"name": "@latticelog/core", "version": pkg_ver}, indent=2) + "\n",
    )
    _write_lf(
        root / "bindings/js/src/index.ts",
        f'export const VERSION: string = "{pkg_ver}";\n',
    )
    _write_lf(
        root / "scripts/build_playground.mjs",
        f"const EXPECTED_VERSION = '{ver}';\n",
    )
    _write_lf(
        root / "scripts/build_npm_core.mjs",
        f'export const EXPECTED_VERSION = "{ver}";\nexport const EXPECTED_PACKAGE_VERSION = "{pkg_ver}";\n',
    )


class VersionSyncTests(unittest.TestCase):
    def test_real_repo_passes(self) -> None:
        live_mod = (REPO_ROOT / "datalog" / "moon.mod").read_text(encoding="utf-8")
        live_ver = check_version_sync._extract_single(check_version_sync._MOD_VERSION_RE, live_mod)
        self.assertIsNotNone(live_ver, "failed to extract live version from datalog/moon.mod")
        assert live_ver is not None
        self.assertIsNotNone(check_version_sync._parse_strict_semver(live_ver))
        expected, errors = check_version_sync.check_version_sync(REPO_ROOT)
        self.assertEqual(expected, live_ver)
        self.assertEqual(errors, [])
        self.assertEqual(check_version_sync.main(["--repo-root", str(REPO_ROOT)]), 0)

    def test_equal_and_decoupled_patch_versions_pass(self) -> None:
        for js_ver in ("0.2.2", "0.2.3", "0.2.10"):
            with self.subTest(js_ver=js_ver):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _build_fixture_repo(root, ver="0.2.2", js_ver=js_ver)
                    expected, errors = check_version_sync.check_version_sync(root)
                    self.assertEqual(expected, "0.2.2")
                    self.assertEqual(errors, [])
                    self.assertEqual(check_version_sync.main(["--repo-root", str(root)]), 0)

    def test_tampering_each_target_triggers_nonzero_and_exact_path(self) -> None:
        tamper_cases = [
            ("datalog/lib.mbt", lambda s: s.replace('"0.2.2"', '"0.2.1"')),
            ("wit/latticelog.wit", lambda s: s.replace("@0.2.2;", "@0.2.1;")),
            ("test/moon.mod", lambda s: s.replace('version = "0.2.2"', 'version = "0.2.1"')),
            (
                "examples/k8s_yaml_audit/moon.mod",
                lambda s: s.replace('"wehhew/latticelog@0.2.2"', '"wehhew/latticelog@0.2.1"'),
            ),
            ("playground/moon.mod", lambda s: s.replace('version = "0.2.2"', 'version = "0.2.1"')),
            (
                "tools/ci_audit/moon.mod",
                lambda s: s.replace('"wehhew/latticelog@0.2.2"', '"wehhew/latticelog@0.2.0"'),
            ),
            (
                "tools/cli/moon.mod",
                lambda s: s.replace('version = "0.2.2"', 'version = "0.2.1"'),
            ),
            (
                "tools/cli/moon.mod",
                lambda s: s.replace(
                    '"wehhew/latticelog_codegen@0.2.2"', '"wehhew/latticelog_codegen@0.2.1"'
                ),
            ),
            (
                "tools/cli/npm/cli/package.json",
                lambda s: s.replace('"version": "0.2.2"', '"version": "0.2.1"'),
            ),
            (
                "tools/lsp/package.json",
                lambda s: s.replace('"version": "0.2.2"', '"version": "0.2.1"'),
            ),
            (
                "editors/vscode/package.json",
                lambda s: s.replace('"version": "0.2.2"', '"version": "0.2.1"'),
            ),
            (
                "bindings/js/bridge/moon.mod",
                lambda s: s.replace('version = "0.2.2"', 'version = "0.9.9"'),
            ),
            (
                "bindings/wasm-universal/moon.mod",
                lambda s: s.replace('version = "0.2.2"', 'version = "0.9.9"'),
            ),
            ("bindings/js/package.json", lambda s: s.replace('"0.2.3"', '"0.2.4"')),
            ("bindings/js/src/index.ts", lambda s: s.replace('"0.2.3"', '"0.2.2"')),
            ("scripts/build_playground.mjs", lambda s: s.replace("'0.2.2'", "'0.2.1'")),
            (
                "scripts/build_npm_core.mjs",
                lambda s: s.replace('EXPECTED_VERSION = "0.2.2"', 'EXPECTED_VERSION = "0.2.1"'),
            ),
            (
                "scripts/build_npm_core.mjs",
                lambda s: s.replace(
                    'EXPECTED_PACKAGE_VERSION = "0.2.3"', 'EXPECTED_PACKAGE_VERSION = "0.2.4"'
                ),
            ),
            (
                "scripts/build_npm_core.mjs",
                lambda s: s.replace('export const EXPECTED_PACKAGE_VERSION = "0.2.3";\n', ""),
            ),
        ]
        for rel, mutator in tamper_cases:
            with self.subTest(target=rel):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _build_fixture_repo(root, ver="0.2.2", js_ver="0.2.3")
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

    def test_incompatible_or_non_strict_js_semver_rejected_even_when_aligned(self) -> None:
        bad_js_versions = [
            ("0.2.1", "semver-compat"),
            ("0.3.0", "semver-compat"),
            ("1.2.2", "semver-compat"),
            ("0.2.3-rc1", "invalid-semver"),
            ("0.2.3+meta", "invalid-semver"),
            ("v0.2.3", "invalid-semver"),
            ("0.2", "invalid-semver"),
            ("0.2.03", "invalid-semver"),
            ("00.2.3", "invalid-semver"),
            ("０.２.３", "invalid-semver"),
        ]
        for bad_ver, expected_tag in bad_js_versions:
            with self.subTest(js_ver=bad_ver):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _build_fixture_repo(root, ver="0.2.2", js_ver=bad_ver)
                    _, errors = check_version_sync.check_version_sync(root)
                    self.assertTrue(errors, f"expected rejection for js_ver={bad_ver!r}")
                    self.assertTrue(
                        any(expected_tag in e for e in errors),
                        f"expected {expected_tag} in errors for {bad_ver!r}: {errors}",
                    )
                    self.assertEqual(check_version_sync.main(["--repo-root", str(root)]), 1)

    def test_non_object_package_json_and_leading_zero_core_and_comment_shadow_rejected(
        self,
    ) -> None:
        for raw_json in ("[]\n", "null\n", '"0.2.3"\n'):
            with self.subTest(raw_json=raw_json.strip()):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _build_fixture_repo(root, ver="0.2.2", js_ver="0.2.3")
                    _write_lf(root / "bindings/js/package.json", raw_json)
                    _, errors = check_version_sync.check_version_sync(root)
                    self.assertTrue(
                        any("invalid-json" in e and "bindings/js/package.json" in e for e in errors),
                        f"expected invalid-json error for {raw_json!r}, got {errors}",
                    )
                    self.assertEqual(check_version_sync.main(["--repo-root", str(root)]), 1)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _build_fixture_repo(root, ver="0.2.02", js_ver="0.2.03")
            _, errors = check_version_sync.check_version_sync(root)
            self.assertTrue(
                any("invalid-semver" in e and "datalog/moon.mod" in e for e in errors),
                f"expected invalid-semver on leading-zero core version, got {errors}",
            )
            self.assertEqual(check_version_sync.main(["--repo-root", str(root)]), 1)

        comment_shadow_cases = [
            (
                "scripts/build_npm_core.mjs",
                '// EXPECTED_PACKAGE_VERSION = "0.2.3"\n'
                'export const EXPECTED_VERSION = "0.2.2";\n'
                'export const EXPECTED_PACKAGE_VERSION = "0.2.9";\n',
            ),
            (
                "scripts/build_npm_core.mjs",
                '// EXPECTED_VERSION = "0.2.2"\n'
                'export const EXPECTED_VERSION = "0.2.9";\n'
                'export const EXPECTED_PACKAGE_VERSION = "0.2.3";\n',
            ),
            (
                "bindings/js/src/index.ts",
                '// export const VERSION = "0.2.3";\n'
                'export const VERSION: string = "0.2.9";\n',
            ),
        ]
        for rel, content in comment_shadow_cases:
            with self.subTest(comment_shadow=rel):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    _build_fixture_repo(root, ver="0.2.2", js_ver="0.2.3")
                    _write_lf(root / rel, content)
                    _, errors = check_version_sync.check_version_sync(root)
                    self.assertTrue(
                        any(rel in e for e in errors),
                        f"comment line shadowed real mismatch in {rel}: {errors}",
                    )
                    self.assertEqual(check_version_sync.main(["--repo-root", str(root)]), 1)


if __name__ == "__main__":
    unittest.main()
