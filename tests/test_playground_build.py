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

    def test_playground_seo_csp_worker_and_pwa_contracts(self) -> None:
        import json
        import struct

        web_dir = REPO_ROOT / "playground" / "web"
        index_html = (web_dir / "index.html").read_text(encoding="utf-8")

        # 1. SEO / Open Graph / Twitter Card metadata
        for needle in (
            '<meta name="description"',
            'property="og:type"',
            'property="og:title"',
            'property="og:description"',
            'property="og:url"',
            'property="og:image"',
            'name="twitter:card"',
            'name="twitter:title"',
            'name="twitter:description"',
            'name="twitter:image"',
            'rel="manifest" href="./manifest.webmanifest"',
        ):
            self.assertIn(needle, index_html, f"index.html missing {needle}")

        # 2. Strict CSP & zero external CDN scripts/stylesheets
        csp_match = re.search(
            r'<meta\s+http-equiv="Content-Security-Policy"\s+content="([^"]+)"',
            index_html,
        )
        self.assertIsNotNone(csp_match, "index.html must declare a Content-Security-Policy meta tag")
        assert csp_match is not None
        csp = csp_match.group(1)
        self.assertIn("default-src 'self'", csp)
        self.assertIn("worker-src 'self'", csp)
        self.assertIn("object-src 'none'", csp)
        self.assertIsNone(
            re.search(r'<script[^>]+src="https?://', index_html, re.IGNORECASE),
            "index.html must not load external CDN scripts",
        )
        self.assertIsNone(
            re.search(r'<link[^>]+rel="stylesheet"[^>]+href="https?://', index_html, re.IGNORECASE),
            "index.html must not load external CDN stylesheets",
        )

        # 3. Static local social preview card PNG (1200x630)
        og_png = web_dir / "og-card.png"
        self.assertTrue(og_png.is_file(), "playground/web/og-card.png must exist")
        raw_png = og_png.read_bytes()
        self.assertTrue(raw_png.startswith(b"\x89PNG\r\n\x1a\n"), "og-card.png must be a valid PNG")
        width, height = struct.unpack(">II", raw_png[16:24])
        self.assertEqual((width, height), (1200, 630), "og-card.png must be 1200x630")

        # 4. Web App Manifest & zero-CDN Service Worker
        manifest_path = web_dir / "manifest.webmanifest"
        self.assertTrue(manifest_path.is_file(), "manifest.webmanifest must exist")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest.get("start_url"), "./")
        self.assertEqual(manifest.get("display"), "standalone")
        icons = manifest.get("icons") or []
        self.assertTrue(len(icons) >= 1, "manifest.webmanifest must list local icons")
        for icon in icons:
            src = str(icon.get("src", ""))
            self.assertFalse(src.startswith(("http://", "https://")), f"external icon forbidden: {src}")
            self.assertTrue((web_dir / src.lstrip("./")).is_file(), f"missing manifest icon asset: {src}")

        sw_path = web_dir / "sw.js"
        self.assertTrue(sw_path.is_file(), "playground/web/sw.js must exist")
        sw_js = sw_path.read_text(encoding="utf-8")
        for asset in (
            "./index.html",
            "./app.js",
            "./runtime.js",
            "./worker.js",
            "./share.js",
            "./export.js",
            "./dist/latticelog_playground.wasm",
            "./dist/latticelog_playground.js",
        ):
            self.assertIn(asset, sw_js, f"sw.js precache list missing {asset}")
        self.assertIn("self.location.origin", sw_js, "sw.js must restrict caching to same-origin requests")
        self.assertNotIn("https://", sw_js, "sw.js must not reference external CDN URLs")
        self.assertNotIn("http://", sw_js, "sw.js must not reference external HTTP URLs")

        # 5. Web Worker & Share/Export modules + UI controls
        for mod_name in ("worker.js", "share.js", "export.js"):
            self.assertTrue((web_dir / mod_name).is_file(), f"playground/web/{mod_name} must exist")

        worker_js = (web_dir / "worker.js").read_text(encoding="utf-8")
        self.assertIn("./runtime.js", worker_js)
        self.assertIn("DatalogError", worker_js)

        for control_id in (
            "btn-pg-share",
            "btn-pg-copy-ts",
            "btn-pg-cancel",
            "pg-timeout-ms",
            "btn-dag-export-svg",
            "btn-audit-export-sarif",
            "btn-pg-export-sarif",
        ):
            self.assertIn(f'id="{control_id}"', index_html, f"index.html missing control #{control_id}")

    def test_mkdocs_seo_overrides_and_social_card_asset(self) -> None:
        import tempfile
        import prepare_docs_site as prep

        mkdocs_text = (REPO_ROOT / "mkdocs.yml").read_text(encoding="utf-8")
        self.assertIn("custom_dir: docs/overrides", mkdocs_text)

        override_path = REPO_ROOT / "docs" / "overrides" / "main.html"
        self.assertTrue(override_path.is_file(), "docs/overrides/main.html must exist for MkDocs OG/Twitter tags")
        override_html = override_path.read_text(encoding="utf-8")
        self.assertIn('extends "base.html"', override_html)
        for tag in (
            'property="og:type"',
            'property="og:title"',
            'property="og:description"',
            'property="og:image"',
            'name="twitter:card"',
            'name="twitter:title"',
            'name="twitter:image"',
        ):
            self.assertIn(tag, override_html, f"docs/overrides/main.html missing {tag}")

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "docs_src"
            written = prep.prepare_docs_site(out)
            self.assertEqual(len(written), 24, "prepare_docs_site must still return the 24 markdown pages")
            og_asset = out / "assets" / "og-card.png"
            self.assertTrue(og_asset.is_file(), "prepare_docs_site must stage assets/og-card.png")
            self.assertTrue(og_asset.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))

    def test_k8s_audit_web_demo_hygiene_security_and_pages_contract(self) -> None:
        self.assertIn(
            "examples/k8s_yaml_audit/web/dist/*",
            check_repo_hygiene._FORBIDDEN_GLOBS,
            "check_repo_hygiene.py must block examples/k8s_yaml_audit/web/dist/* from being committed",
        )
        gitignore = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8")
        self.assertIn(
            "examples/k8s_yaml_audit/web/dist/",
            gitignore.splitlines(),
            ".gitignore must ignore examples/k8s_yaml_audit/web/dist/",
        )

        web_dir = REPO_ROOT / "examples" / "k8s_yaml_audit" / "web"
        index_html = (web_dir / "index.html").read_text(encoding="utf-8")
        self.assertIn("Content-Security-Policy", index_html)
        self.assertIn("default-src 'self'", index_html)
        self.assertIn("object-src 'none'", index_html)
        self.assertIsNone(
            re.search(r'<script[^>]+src="https?://', index_html, re.IGNORECASE),
            "k8s-audit index.html must not load external CDN scripts",
        )
        self.assertIsNone(
            re.search(r'<link[^>]+rel="stylesheet"[^>]+href="https?://', index_html, re.IGNORECASE),
            "k8s-audit index.html must not load external CDN stylesheets",
        )

        unsafe_sink_re = re.compile(r"\.(?:innerHTML|outerHTML|insertAdjacentHTML)\b|\bdocument\.write\b")
        for js_name in ("app.js", "dag.js", "export.js", "i18n.js", "runtime.js"):
            js_text = (web_dir / js_name).read_text(encoding="utf-8")
            self.assertIsNone(
                unsafe_sink_re.search(js_text),
                f"examples/k8s_yaml_audit/web/{js_name} must never use unsafe HTML sinks",
            )

        runtime_js = (web_dir / "runtime.js").read_text(encoding="utf-8")
        self.assertIn("latticelog_k8s_yaml_audit.wasm", runtime_js)
        self.assertIn("latticelog_k8s_yaml_audit.js", runtime_js)
        self.assertLess(
            runtime_js.index("supportsWasmGcJsString"),
            runtime_js.index("fetch("),
            "k8s-audit runtime.js must probe Wasm-GC js-string support before fetching .wasm",
        )

        wf_text = (REPO_ROOT / ".github" / "workflows" / "docs-pages.yml").read_text(encoding="utf-8")
        self.assertIn("examples/k8s_yaml_audit/**", wf_text)
        self.assertIn("moon -C examples/k8s_yaml_audit update", wf_text)
        self.assertIn("node examples/k8s_yaml_audit/build_web.mjs --smoke --require-wasm", wf_text)
        self.assertIn("_build/site/k8s-audit", wf_text)


if __name__ == "__main__":
    unittest.main()
