#!/usr/bin/env python3
"""Contract tests for Playground build hygiene, GitHub Pages CI, and doc links."""

from __future__ import annotations

import os
from pathlib import Path
import re
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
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


class PlaygroundBuildContractTests(unittest.TestCase):
    def test_hygiene_and_gitignore_block_playground_dist(self) -> None:
        self.assertIn(
            "playground/web/dist/*",
            check_repo_hygiene._FORBIDDEN_GLOBS,
            "check_repo_hygiene.py must block playground/web/dist/* from being committed",
        )
        gitignore = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8")
        self.assertIn(
            "playground/web/dist/",
            gitignore.splitlines(),
            ".gitignore must ignore playground/web/dist/",
        )

    def test_playground_workspace_isolation_and_manifest(self) -> None:
        root_work = (REPO_ROOT / "moon.work").read_text(encoding="utf-8")
        self.assertNotIn("playground", root_work, "playground/ must remain outside root moon.work")

        pg_work = (REPO_ROOT / "playground" / "moon.work").read_text(encoding="utf-8")
        self.assertIn("../datalog", pg_work)
        self.assertIn('"."', pg_work)

        pg_mod = (REPO_ROOT / "playground" / "moon.mod").read_text(encoding="utf-8")
        self.assertIn('name = "wehhew/latticelog_playground"', pg_mod)
        self.assertIn('license = "Apache-2.0"', pg_mod)
        self.assertIn("wehhew/latticelog@", pg_mod)
        self.assertIn("+missing_doc", pg_mod)

    def test_frontend_security_and_runtime_guards(self) -> None:
        dag_js = (REPO_ROOT / "playground" / "web" / "dag.js").read_text(encoding="utf-8")
        clear_match = re.search(r"clear\([^)]*\)\s*\{(?P<body>.*?)\n  \}", dag_js, re.DOTALL)
        self.assertIsNotNone(clear_match, "ProofDagViewer.clear() not found in dag.js")
        assert clear_match is not None
        self.assertNotIn(
            "innerHTML",
            clear_match.group("body"),
            "ProofDagViewer.clear() must use textContent/replaceChildren instead of innerHTML",
        )
        self.assertNotIn("$custom.type", dag_js, "dag.js must not read nonexistent $custom.type")

        runtime_js = (REPO_ROOT / "playground" / "web" / "runtime.js").read_text(encoding="utf-8")
        self.assertIn("import.meta.url", runtime_js)
        self.assertIn("latticelog_playground.wasm", runtime_js)
        self.assertIn("latticelog_playground.js", runtime_js)
        self.assertIn("importedStringConstants", runtime_js)
        self.assertLess(
            runtime_js.index("supportsWasmGcJsString"),
            runtime_js.index("fetch("),
            "runtime.js must probe Wasm-GC js-string support before fetching .wasm",
        )

        index_html = (REPO_ROOT / "playground" / "web" / "index.html").read_text(encoding="utf-8")
        npm_anchor_match = re.search(r'<a\b[^>]*\bid="link-npm"[^>]*>', index_html)
        self.assertIsNotNone(
            npm_anchor_match,
            "playground/web/index.html must expose the topbar <a id=\"link-npm\"> link",
        )
        assert npm_anchor_match is not None
        npm_tag = npm_anchor_match.group(0)
        self.assertIn(
            'href="https://www.npmjs.com/package/@latticelog/core"',
            npm_tag,
            "link-npm must point to @latticelog/core on npmjs",
        )
        self.assertIn('target="_blank"', npm_tag, "link-npm must open in a new tab")
        rel_match = re.search(r'\brel="([^"]+)"', npm_tag)
        self.assertIsNotNone(rel_match, "link-npm must declare a rel attribute")
        assert rel_match is not None
        rel_tokens = set(rel_match.group(1).split())
        self.assertTrue(
            {"noopener", "noreferrer"}.issubset(rel_tokens),
            "link-npm rel must contain both noopener and noreferrer",
        )
        i18n_js = (REPO_ROOT / "playground" / "web" / "i18n.js").read_text(encoding="utf-8")
        self.assertEqual(
            len(re.findall(r"\bnavNpm\s*:", i18n_js)),
            2,
            "playground/web/i18n.js must define navNpm in both zh and en locales",
        )
        self.assertEqual(
            len(re.findall(r"\bnavNpmTitle\s*:", i18n_js)),
            2,
            "playground/web/i18n.js must define navNpmTitle in both zh and en locales",
        )
        app_js = (REPO_ROOT / "playground" / "web" / "app.js").read_text(encoding="utf-8")
        self.assertIn("$('link-npm')", app_js, "playground/web/app.js must wire link-npm i18n")

    def test_docs_pages_workflow_playground_contract(self) -> None:
        wf_path = REPO_ROOT / ".github" / "workflows" / "docs-pages.yml"
        wf_text = wf_path.read_text(encoding="utf-8")
        wf = _load_yaml_or_skip(self, wf_text)

        triggers = wf.get("on", wf.get(True))
        for event_name in ("push", "pull_request"):
            paths = triggers[event_name]["paths"]
            self.assertIn("playground/**", paths, f"{event_name}.paths missing playground/**")
            self.assertIn("datalog/**", paths, f"{event_name}.paths missing datalog/**")
            self.assertIn(
                "scripts/build_playground.mjs",
                paths,
                f"{event_name}.paths missing scripts/build_playground.mjs",
            )

        concurrency = wf.get("concurrency", {})
        group_expr = str(concurrency.get("group", ""))
        cancel_expr = str(concurrency.get("cancel-in-progress", ""))
        self.assertIn("pull_request", group_expr)
        self.assertIn("github.event.pull_request.number", group_expr)
        self.assertIn("pull_request", cancel_expr)

        build_steps = wf["jobs"]["build"]["steps"]
        node_step = next(
            (s for s in build_steps if str(s.get("uses", "")).startswith("actions/setup-node@")),
            None,
        )
        self.assertIsNotNone(node_step, "docs-pages.yml must set up Node.js")
        assert node_step is not None
        self.assertEqual(str(node_step.get("with", {}).get("node-version")), "24")

        self.assertIn("hustcer/setup-moonbit@", wf_text)
        self.assertIn("esbuild@0.28.2", wf_text)
        self.assertIn("node scripts/build_playground.mjs --smoke --require-wasm", wf_text)

        mkdocs_idx = next(
            (i for i, s in enumerate(build_steps) if "mkdocs build --strict" in str(s.get("run", ""))),
            -1,
        )
        copy_idx = next(
            (
                i
                for i, s in enumerate(build_steps)
                if "playground/web" in str(s.get("run", ""))
                and "_build/site/playground" in str(s.get("run", ""))
            ),
            -1,
        )
        upload_idx = next(
            (
                i
                for i, s in enumerate(build_steps)
                if str(s.get("uses", "")).startswith("actions/upload-pages-artifact@")
            ),
            -1,
        )
        self.assertGreaterEqual(mkdocs_idx, 0, "mkdocs build --strict step missing")
        self.assertGreaterEqual(copy_idx, 0, "playground/web copy step missing")
        self.assertGreaterEqual(upload_idx, 0, "upload-pages-artifact step missing")
        self.assertGreater(
            copy_idx,
            mkdocs_idx,
            "playground/web must be copied into _build/site/playground AFTER mkdocs build --strict",
        )
        self.assertLess(
            copy_idx,
            upload_idx,
            "playground/web must be copied into _build/site/playground BEFORE upload-pages-artifact",
        )

    def test_mkdocs_and_markdown_use_absolute_playground_urls(self) -> None:
        mkdocs_text = (REPO_ROOT / "mkdocs.yml").read_text(encoding="utf-8")
        self.assertIn("https://wehhew.github.io/latticelog/playground/", mkdocs_text)

        md_files = [
            REPO_ROOT / "README.md",
            REPO_ROOT / "README.zh-CN.md",
            REPO_ROOT / "datalog" / "README.md",
            REPO_ROOT / "datalog" / "lattice" / "README.md",
            *sorted((REPO_ROOT / "docs").rglob("*.md")),
        ]
        rel_playground_re = re.compile(r"\]\(\s*(?:\./)?playground(?:/|\))")
        for md in md_files:
            text = md.read_text(encoding="utf-8")
            self.assertIsNone(
                rel_playground_re.search(text),
                f"Relative playground link forbidden in {md.relative_to(REPO_ROOT).as_posix()}",
            )


if __name__ == "__main__":
    unittest.main()
