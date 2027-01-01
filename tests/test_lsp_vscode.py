#!/usr/bin/env python3
"""Contract and drift-guard tests for zero-dep in-process LSP (`tools/lsp/`) and VS Code extension (`editors/vscode/`)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
LSP_DIR = REPO_ROOT / "tools" / "lsp"
VSCODE_DIR = REPO_ROOT / "editors" / "vscode"
BUILTINS_MBT = REPO_ROOT / "datalog" / "builtins.mbt"

sys.path.insert(0, str(REPO_ROOT / "scripts"))
import check_repo_hygiene  # noqa: E402


def _load_yaml_or_skip(test_case: unittest.TestCase, text: str) -> dict:
    try:
        import yaml
    except ModuleNotFoundError:
        if os.environ.get("CI", "").lower() == "true":
            raise
        test_case.skipTest("PyYAML not installed")
    return yaml.safe_load(text)


def _extract_live_builtin_names() -> list[str]:
    src = BUILTINS_MBT.read_text(encoding="utf-8")
    m = re.search(
        r"fn all_builtin_fn_names\(\)\s*->\s*Array\[String\]\s*\{(.*?)\n\}",
        src,
        re.DOTALL,
    )
    if not m:
        raise AssertionError("could not locate `all_builtin_fn_names` in datalog/builtins.mbt")
    return re.findall(r'"([a-z0-9_]+)"', m.group(1))


class LspAndVsCodeContractTests(unittest.TestCase):
    def test_zero_external_runtime_deps_and_hygiene_rules(self) -> None:
        self.assertTrue((LSP_DIR / "package.json").is_file(), "missing tools/lsp/package.json")
        self.assertTrue((LSP_DIR / "tsconfig.json").is_file(), "missing tools/lsp/tsconfig.json")
        self.assertTrue((LSP_DIR / "src" / "server.ts").is_file(), "missing tools/lsp/src/server.ts")
        self.assertTrue((LSP_DIR / "src" / "service.ts").is_file(), "missing tools/lsp/src/service.ts")
        self.assertTrue((LSP_DIR / "src" / "protocol.ts").is_file(), "missing tools/lsp/src/protocol.ts")
        self.assertTrue((LSP_DIR / "src" / "utf16.ts").is_file(), "missing tools/lsp/src/utf16.ts")
        self.assertTrue((LSP_DIR / "src" / "scanner.ts").is_file(), "missing tools/lsp/src/scanner.ts")
        self.assertTrue((LSP_DIR / "src" / "builtins.ts").is_file(), "missing tools/lsp/src/builtins.ts")
        self.assertTrue((VSCODE_DIR / "src" / "extension.ts").is_file(), "missing editors/vscode/src/extension.ts")
        self.assertTrue((REPO_ROOT / "scripts" / "build_vscode_vsix.mjs").is_file(), "missing scripts/build_vscode_vsix.mjs")

        lsp_pkg = json.loads((LSP_DIR / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(lsp_pkg["license"], "Apache-2.0")
        # Zero third-party runtime dependencies (only optional workspace @latticelog/core)
        lsp_deps = lsp_pkg.get("dependencies", {})
        self.assertIsInstance(lsp_deps, dict)
        for dep in lsp_deps:
            self.assertEqual(dep, "@latticelog/core", f"Unexpected external runtime dep in tools/lsp: {dep}")

        vs_pkg = json.loads((VSCODE_DIR / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(vs_pkg["license"], "Apache-2.0")
        self.assertEqual(vs_pkg.get("main"), "./dist/extension.cjs")
        self.assertEqual(vs_pkg.get("dependencies", {}), {})
        self.assertIn("onLanguage:latticelog", vs_pkg.get("activationEvents", []))
        self.assertLessEqual(
            len(vs_pkg.get("keywords", [])),
            5,
            "VS Code Marketplace enforces at most 5 keywords in editors/vscode/package.json",
        )

        # Hygiene & .gitignore must block dist/, node_modules/, and *.vsix artifacts
        gitignore = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        for entry in (
            "editors/vscode/dist/",
            "editors/vscode/node_modules/",
            "tools/lsp/dist/",
            "tools/lsp/node_modules/",
            "*.vsix",
        ):
            self.assertIn(entry, gitignore, f"missing {entry} in .gitignore")
        for glob in (
            "editors/vscode/dist/*",
            "editors/vscode/node_modules/*",
            "tools/lsp/dist/*",
            "tools/lsp/node_modules/*",
            "*.vsix",
        ):
            self.assertIn(glob, check_repo_hygiene._FORBIDDEN_GLOBS, f"missing {glob} in check_repo_hygiene")

    def test_lsp_builtin_catalog_matches_datalog_builtins_mbt_1_to_1(self) -> None:
        live = _extract_live_builtin_names()
        self.assertEqual(len(live), 51)
        src = (LSP_DIR / "src" / "builtins.ts").read_text(encoding="utf-8")
        m = re.search(r"export const BUILTIN_DOCS\b.*?=\s*\[(.*?)\n\];", src, re.DOTALL)
        self.assertIsNotNone(m, "BUILTIN_DOCS array not found in tools/lsp/src/builtins.ts")
        assert m is not None
        catalog_names = re.findall(r'name:\s*"([a-z0-9_]+)"', m.group(1))
        self.assertEqual(len(catalog_names), len(set(catalog_names)), "duplicate builtin names in tools/lsp/src/builtins.ts")
        self.assertEqual(
            set(catalog_names),
            set(live),
            f"tools/lsp/src/builtins.ts drifted from datalog/builtins.mbt: "
            f"missing={sorted(set(live) - set(catalog_names))}, extra={sorted(set(catalog_names) - set(live))}",
        )

    def test_ci_and_release_workflows_build_vsix_and_gate_marketplace_publish(self) -> None:
        ci_text = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        ci_wf = _load_yaml_or_skip(self, ci_text)
        js_steps = ci_wf["jobs"]["js-sdk"]["steps"]
        js_run = "\n".join(str(s.get("run", "")) for s in js_steps)
        self.assertIn("node scripts/build_vscode_vsix.mjs --test", js_run)

        rel_text = (REPO_ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        self.assertNotIn("darwin-x64", rel_text)
        self.assertNotIn("macos-15-intel", rel_text)
        rel_wf = _load_yaml_or_skip(self, rel_text)
        jobs = rel_wf["jobs"]
        self.assertIn("build-vscode-vsix", jobs)
        self.assertIn("build-vscode-vsix", jobs["publish-release"]["needs"])
        vsix_run = "\n".join(str(s.get("run", "")) for s in jobs["build-vscode-vsix"]["steps"])
        self.assertIn("node scripts/build_vscode_vsix.mjs --test", vsix_run)
        pub_run = "\n".join(str(s.get("run", "")) for s in jobs["publish-release"]["steps"])
        self.assertIn(".vsix", pub_run)
        self.assertIn("publish-vscode-marketplace", jobs)
        mkt_job = jobs["publish-vscode-marketplace"]
        self.assertIn("publish-release", mkt_job["needs"])
        self.assertIn("startsWith(github.ref, 'refs/tags/v')", str(mkt_job.get("if", "")))
        mkt_text = json.dumps(mkt_job)
        self.assertIn("VSCE_PAT", mkt_text)
        self.assertIn("OVSX_PAT", mkt_text)
        self.assertNotIn('-p "$VSCE_PAT"', mkt_text)
        self.assertNotIn('-p "$OVSX_PAT"', mkt_text)


if __name__ == "__main__":
    unittest.main()
