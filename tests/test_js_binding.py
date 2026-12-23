#!/usr/bin/env python3
"""Contract tests for `@latticelog/core` JS/TS binding hygiene, manifest, and CI."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
JS_DIR = REPO_ROOT / "bindings" / "js"
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import check_repo_hygiene  # noqa: E402


def _load_yaml_or_skip(test_case: unittest.TestCase, text: str) -> dict:
    try:
        import yaml
    except ModuleNotFoundError:
        if os.environ.get("CI", "").lower() == "true":
            raise
        test_case.skipTest(
            "PyYAML not installed; run: python3 -m pip install -r requirements-dev.txt"
        )
    return yaml.safe_load(text)


class JsBindingContractTests(unittest.TestCase):
    def test_hygiene_and_gitignore_block_js_build_and_deps(self) -> None:
        for pat in ("bindings/js/dist/*", "bindings/js/node_modules/*"):
            self.assertIn(
                pat,
                check_repo_hygiene._FORBIDDEN_GLOBS,
                f"check_repo_hygiene.py must block {pat}",
            )
        gitignore_lines = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        for entry in ("bindings/js/dist/", "bindings/js/node_modules/"):
            self.assertIn(entry, gitignore_lines, f".gitignore must ignore {entry}")

    def test_ffi_workspace_isolation_and_version_sync(self) -> None:
        root_work = (REPO_ROOT / "moon.work").read_text(encoding="utf-8")
        self.assertNotIn("bindings", root_work, "bindings/js/ must stay outside root moon.work")

        ffi_work = (JS_DIR / "ffi" / "moon.work").read_text(encoding="utf-8")
        self.assertIn("../../../datalog", ffi_work)
        self.assertIn('"."', ffi_work)

        ffi_mod = (JS_DIR / "ffi" / "moon.mod").read_text(encoding="utf-8")
        self.assertIn('name = "wehhew/latticelog_js_ffi"', ffi_mod)
        self.assertIn('license = "Apache-2.0"', ffi_mod)
        self.assertIn("+missing_doc", ffi_mod)

        datalog_mod = (REPO_ROOT / "datalog" / "moon.mod").read_text(encoding="utf-8")
        m_core = re.search(r'version\s*=\s*"([^"]+)"', datalog_mod)
        self.assertIsNotNone(m_core)
        assert m_core is not None
        core_ver = m_core.group(1)

        self.assertIn(f'version = "{core_ver}"', ffi_mod)
        self.assertIn(f'"wehhew/latticelog@{core_ver}"', ffi_mod)

        pkg = json.loads((JS_DIR / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(pkg["version"], core_ver)

        index_ts = (JS_DIR / "src" / "index.ts").read_text(encoding="utf-8")
        self.assertIn(f"VERSION: string = '{core_ver}'", index_ts)

        build_mjs = (REPO_ROOT / "scripts" / "build_js_pkg.mjs").read_text(encoding="utf-8")
        self.assertIn(f"EXPECTED_VERSION = '{core_ver}'", build_mjs)

    def test_package_json_zero_runtime_deps_and_exports_order(self) -> None:
        pkg = json.loads((JS_DIR / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(pkg["name"], "@latticelog/core")
        self.assertEqual(pkg["type"], "module")
        self.assertIs(pkg["sideEffects"], False)
        self.assertEqual(pkg.get("dependencies", {}), {})
        self.assertEqual(pkg.get("devDependencies", {}).get("esbuild"), "0.28.2")

        files = pkg.get("files", [])
        for required in ("dist/", "README.md", "LICENSE"):
            self.assertIn(required, files)

        exports = pkg["exports"]
        for subpath in (".", "./wasm", "./shred"):
            self.assertIn(subpath, exports, f"package.json exports missing {subpath}")
            cond = exports[subpath]
            self.assertIsInstance(cond, dict)
            keys = list(cond.keys())
            self.assertIn("types", keys)
            self.assertIn("import", keys)
            self.assertLess(
                keys.index("types"),
                keys.index("import"),
                f"exports['{subpath}'] must list 'types' before 'import'",
            )

    def test_ci_workflow_verifies_js_binding_on_node24(self) -> None:
        wf_path = REPO_ROOT / ".github" / "workflows" / "ci.yml"
        wf_text = wf_path.read_text(encoding="utf-8")
        wf = _load_yaml_or_skip(self, wf_text)

        jobs = wf["jobs"]
        self.assertIn("verify-js-binding", jobs, "ci.yml must include verify-js-binding job")
        job = jobs["verify-js-binding"]
        self.assertEqual(job["runs-on"], "ubuntu-latest")

        steps = job["steps"]
        node_step = next(
            (s for s in steps if str(s.get("uses", "")).startswith("actions/setup-node@")),
            None,
        )
        self.assertIsNotNone(node_step, "verify-js-binding must configure Node.js")
        assert node_step is not None
        self.assertEqual(str(node_step.get("with", {}).get("node-version")), "24")

        moon_step = next(
            (s for s in steps if str(s.get("uses", "")).startswith("hustcer/setup-moonbit@")),
            None,
        )
        self.assertIsNotNone(moon_step, "verify-js-binding must install MoonBit toolchain")

        combined_run = "\n".join(str(s.get("run", "")) for s in steps)
        self.assertIn("esbuild@0.28.2", combined_run)
        self.assertIn("typescript@5.9.3", combined_run)
        self.assertIn("node scripts/build_js_pkg.mjs --test --require-wasm", combined_run)


if __name__ == "__main__":
    unittest.main()
