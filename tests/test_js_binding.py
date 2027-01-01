#!/usr/bin/env python3
"""Contract tests for `@latticelog/core` JS/TS binding hygiene, manifest, templates, and CI."""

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
        for pat in (
            "bindings/js/dist/*",
            "bindings/js/node_modules/*",
            "bindings/wasm-universal/dist/*",
            "node_modules/*",
            "*/node_modules/*",
            "*.tgz",
            "*.tsbuildinfo",
        ):
            self.assertIn(
                pat,
                check_repo_hygiene._FORBIDDEN_GLOBS,
                f"check_repo_hygiene.py must block {pat}",
            )
        gitignore_lines = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        for entry in (
            "bindings/js/dist/",
            "bindings/js/node_modules/",
            "bindings/wasm-universal/dist/",
            "node_modules/",
            "*.tgz",
            "*.tsbuildinfo",
        ):
            self.assertIn(entry, gitignore_lines, f".gitignore must ignore {entry}")

    def test_bridge_workspace_isolation_and_version_sync(self) -> None:
        root_work = (REPO_ROOT / "moon.work").read_text(encoding="utf-8")
        self.assertNotIn("bindings", root_work, "bindings/ must stay outside root moon.work")

        bridge_work = (JS_DIR / "bridge" / "moon.work").read_text(encoding="utf-8")
        self.assertIn("../../../datalog", bridge_work)
        self.assertIn('"."', bridge_work)

        univ_dir = REPO_ROOT / "bindings" / "wasm-universal"
        univ_work = (univ_dir / "moon.work").read_text(encoding="utf-8")
        self.assertIn("../../datalog", univ_work)
        self.assertIn('"."', univ_work)

        bridge_mod = (JS_DIR / "bridge" / "moon.mod").read_text(encoding="utf-8")
        self.assertIn('name = "wehhew/latticelog_js_bridge"', bridge_mod)
        self.assertIn('license = "Apache-2.0"', bridge_mod)
        self.assertIn("+missing_doc", bridge_mod)

        univ_mod = (univ_dir / "moon.mod").read_text(encoding="utf-8")
        self.assertIn('name = "wehhew/latticelog_wasm_universal"', univ_mod)
        self.assertIn('license = "Apache-2.0"', univ_mod)
        self.assertIn("+missing_doc", univ_mod)

        datalog_mod = (REPO_ROOT / "datalog" / "moon.mod").read_text(encoding="utf-8")
        m_core = re.search(r'version\s*=\s*"([^"]+)"', datalog_mod)
        self.assertIsNotNone(m_core)
        assert m_core is not None
        core_ver = m_core.group(1)

        self.assertIn(f'version = "{core_ver}"', bridge_mod)
        self.assertIn(f'"wehhew/latticelog@{core_ver}"', bridge_mod)
        self.assertIn(f'version = "{core_ver}"', univ_mod)
        self.assertIn(f'"wehhew/latticelog@{core_ver}"', univ_mod)

        pkg = json.loads((JS_DIR / "package.json").read_text(encoding="utf-8"))
        js_ver = pkg["version"]
        m_core_sv = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", core_ver)
        m_js_sv = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", js_ver)
        self.assertIsNotNone(m_core_sv)
        self.assertIsNotNone(m_js_sv)
        assert m_core_sv is not None and m_js_sv is not None
        self.assertEqual(int(m_js_sv.group(1)), int(m_core_sv.group(1)))
        self.assertEqual(int(m_js_sv.group(2)), int(m_core_sv.group(2)))
        self.assertGreaterEqual(int(m_js_sv.group(3)), int(m_core_sv.group(3)))

        index_ts = (JS_DIR / "src" / "index.ts").read_text(encoding="utf-8")
        self.assertIn(f'VERSION: string = "{js_ver}"', index_ts)

        build_mjs = (REPO_ROOT / "scripts" / "build_npm_core.mjs").read_text(encoding="utf-8")
        self.assertIn(f'EXPECTED_VERSION = "{core_ver}"', build_mjs)
        self.assertIn(f'EXPECTED_PACKAGE_VERSION = "{js_ver}"', build_mjs)

    def test_package_json_zero_runtime_deps_exports_and_templates(self) -> None:
        pkg = json.loads((JS_DIR / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(pkg["name"], "@latticelog/core")
        self.assertEqual(pkg["type"], "module")
        self.assertEqual(pkg["sideEffects"], ["./dist/index.js"])
        self.assertEqual(pkg.get("engines", {}).get("node"), ">=20.19.0")
        self.assertEqual(pkg.get("dependencies", {}), {})
        self.assertEqual(pkg.get("devDependencies", {}).get("esbuild"), "0.28.2")
        self.assertEqual(pkg.get("devDependencies", {}).get("typescript"), "5.9.3")

        files = pkg.get("files", [])
        for required in ("dist/", "README.md", "LICENSE"):
            self.assertIn(required, files)

        exports = pkg["exports"]
        for subpath in (".", "./proof", "./sarif", "./wasm", "./wasm-linear"):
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
        for wasm_sub in ("./wasm", "./wasm-linear"):
            wasm_cond = exports[wasm_sub]
            for required_cond in ("types", "workerd", "browser", "node", "import", "default"):
                self.assertIn(required_cond, wasm_cond)
        self.assertEqual(exports.get("./latticelog.wasm"), "./dist/latticelog_core.wasm")
        self.assertEqual(
            exports.get("./latticelog-universal.wasm"),
            "./dist/latticelog_universal.wasm",
        )
        self.assertTrue((REPO_ROOT / "wit" / "latticelog.wit").is_file(), "missing wit/latticelog.wit")

        templates_dir = JS_DIR / "templates"
        for tpl in (
            "01-github-action-sbom",
            "02-edge-rbac-middleware",
            "03-agent-tool-guard",
            "04-ts-code-audit",
        ):
            self.assertTrue((templates_dir / tpl / "index.mjs").is_file(), f"missing {tpl}/index.mjs")
            self.assertTrue((templates_dir / tpl / "test.mjs").is_file(), f"missing {tpl}/test.mjs")

    def test_ci_workflow_verifies_js_sdk_on_node24_and_node22(self) -> None:
        wf_path = REPO_ROOT / ".github" / "workflows" / "ci.yml"
        wf_text = wf_path.read_text(encoding="utf-8")
        wf = _load_yaml_or_skip(self, wf_text)

        jobs = wf["jobs"]
        self.assertIn("js-sdk", jobs, "ci.yml must include js-sdk job")
        self.assertIn("js-sdk-node22", jobs, "ci.yml must include js-sdk-node22 job")

        job24 = jobs["js-sdk"]
        self.assertEqual(job24["runs-on"], "ubuntu-latest")
        node24_step = next(
            (s for s in job24["steps"] if str(s.get("uses", "")).startswith("actions/setup-node@")),
            None,
        )
        self.assertIsNotNone(node24_step)
        assert node24_step is not None
        self.assertEqual(str(node24_step.get("with", {}).get("node-version")), "24")
        run24 = "\n".join(str(s.get("run", "")) for s in job24["steps"])
        self.assertIn("esbuild@0.28.2", run24)
        self.assertIn("typescript@5.9.3", run24)
        self.assertIn(
            "node scripts/build_npm_core.mjs --test --require-wasm --templates --verify-pack",
            run24,
        )

        job22 = jobs["js-sdk-node22"]
        self.assertEqual(job22["runs-on"], "ubuntu-latest")
        node22_step = next(
            (s for s in job22["steps"] if str(s.get("uses", "")).startswith("actions/setup-node@")),
            None,
        )
        self.assertIsNotNone(node22_step)
        assert node22_step is not None
        self.assertEqual(str(node22_step.get("with", {}).get("node-version")), "22")
        run22 = "\n".join(str(s.get("run", "")) for s in job22["steps"])
        self.assertIn("node scripts/build_npm_core.mjs --test", run22)

    def test_wasm_universal_bridge_parity_and_opcode_lock(self) -> None:
        bridge_dir = JS_DIR / "bridge"
        univ_dir = REPO_ROOT / "bindings" / "wasm-universal"

        # 1. Shared codec files must stay byte-for-byte synchronized across both bridges
        for shared_name in ("value_codec.mbt", "shred_codec.mbt"):
            js_bytes = (bridge_dir / shared_name).read_bytes()
            univ_bytes = (univ_dir / shared_name).read_bytes()
            self.assertEqual(
                univ_bytes,
                js_bytes,
                f"bindings/wasm-universal/{shared_name} drifted from bindings/js/bridge/{shared_name}",
            )

        # 2. Every exported `ll_<op>` in bindings/js/bridge/pkg.generated.mbti must have a matching
        #    `fn op_<op>` in bindings/wasm-universal/bridge.mbt and identical opcode numbers in
        #    bindings/wasm-universal/abi.mbt and bindings/js/src/wasm-linear-shared.ts.
        js_mbti = (bridge_dir / "pkg.generated.mbti").read_text(encoding="utf-8")
        js_exports = re.findall(r"^pub fn ll_([a-z0-9_]+)\(", js_mbti, re.MULTILINE)
        self.assertEqual(len(js_exports), 23)

        univ_bridge = (univ_dir / "bridge.mbt").read_text(encoding="utf-8")
        for name in js_exports:
            self.assertRegex(
                univ_bridge,
                rf"(?m)^fn op_{re.escape(name)}\(",
                f"bindings/wasm-universal/bridge.mbt missing internal fn op_{name}",
            )

        abi_mbt = (univ_dir / "abi.mbt").read_text(encoding="utf-8")
        mbt_ops = {
            k: int(v)
            for k, v in re.findall(r"^const (OP_[A-Z0-9_]+)\s*:\s*Int\s*=\s*(\d+)", abi_mbt, re.MULTILINE)
        }
        ts_shared = (JS_DIR / "src" / "wasm-linear-shared.ts").read_text(encoding="utf-8")
        ts_ops = {
            k: int(v)
            for k, v in re.findall(r"^const (OP_[A-Z0-9_]+)\s*=\s*(\d+);", ts_shared, re.MULTILINE)
        }
        self.assertEqual(len(mbt_ops), 23)
        self.assertEqual(mbt_ops, ts_ops, "Linear Wasm opcode table drifted between abi.mbt and wasm-linear-shared.ts")
        self.assertEqual(sorted(mbt_ops.values()), list(range(23)))

    def test_release_workflow_attaches_universal_wasm_artifact(self) -> None:
        wf_path = REPO_ROOT / ".github" / "workflows" / "release.yml"
        self.assertTrue(wf_path.is_file(), "missing .github/workflows/release.yml")
        wf_text = wf_path.read_text(encoding="utf-8")
        wf = _load_yaml_or_skip(self, wf_text)

        jobs = wf["jobs"]
        self.assertIn("build-wasm-universal", jobs)
        self.assertIn("publish-release", jobs)

        build_run = "\n".join(str(s.get("run", "")) for s in jobs["build-wasm-universal"]["steps"])
        self.assertIn("node scripts/build_wasm_universal.mjs --test", build_run)
        self.assertIn("latticelog-universal.wasm.sha256", build_run)

        pub_steps = jobs["publish-release"]["steps"]
        pub_run = "\n".join(str(s.get("run", "")) for s in pub_steps)
        pub_envs = {
            k: v
            for s in pub_steps
            for k, v in (s.get("env") or {}).items()
        }
        self.assertEqual(
            pub_envs.get("GH_REPO"),
            "${{ github.repository }}",
            "publish-release must set GH_REPO because it runs without actions/checkout",
        )
        self.assertIn("latticelog-universal.wasm", pub_run)
        self.assertIn("latticelog-universal.wasm.sha256", pub_run)
        self.assertIn("gh release", pub_run)
        self.assertIn('--repo "$GH_REPO"', pub_run)


if __name__ == "__main__":
    unittest.main()
