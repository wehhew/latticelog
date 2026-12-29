#!/usr/bin/env python3
"""Unit tests for bilingual MkDocs Material static docs staging and workflow contract."""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import prepare_docs_site as prep  # noqa: E402


class PrepareDocsSiteTests(unittest.TestCase):
    def test_assembles_all_26_bilingual_pages_with_rewritten_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "docs_src"
            written = prep.prepare_docs_site(out)
            expected = {
                "index.md",
                "zh/index.md",
                "guides/01-getting-started.md",
                "guides/02-dsl-and-lattices.md",
                "guides/03-e006-and-diagnostics.md",
                "guides/04-provenance-json-rowview.md",
                "guides/05-cookbook.md",
                "guides/06-architecture-and-budgets.md",
                "guides/07-ecosystem-overview.md",
                "guides/08-glossary-and-cheatsheet.md",
                "zh/guides/01-getting-started.md",
                "zh/guides/02-dsl-and-lattices.md",
                "zh/guides/03-e006-and-diagnostics.md",
                "zh/guides/04-provenance-json-rowview.md",
                "zh/guides/05-cookbook.md",
                "zh/guides/06-architecture-and-budgets.md",
                "zh/guides/07-ecosystem-overview.md",
                "zh/guides/08-glossary-and-cheatsheet.md",
                "reference/datalog.md",
                "reference/lattice.md",
                "reference/api-mbti.md",
                "contributing.md",
                "zh/reference/datalog.md",
                "zh/reference/lattice.md",
                "zh/reference/api-mbti.md",
                "zh/contributing.md",
            }
            self.assertEqual(set(written), expected)

            index_text = (out / "index.md").read_text(encoding="utf-8")
            self.assertIn("](zh/index.md)", index_text)
            self.assertIn("](guides/01-getting-started.md)", index_text)
            self.assertIn("](zh/guides/01-getting-started.md)", index_text)
            self.assertIn("](reference/datalog.md)", index_text)
            self.assertNotIn("](docs/", index_text)
            self.assertNotIn("](LICENSE)", index_text)
            self.assertNotIn("](CHANGELOG.md)", index_text)

            zh_text = (out / "zh/index.md").read_text(encoding="utf-8")
            self.assertIn("](../index.md)", zh_text)
            self.assertIn("](guides/03-e006-and-diagnostics.md)", zh_text)
            self.assertIn("](reference/datalog.md)", zh_text)
            self.assertNotIn("](docs/", zh_text)
            self.assertNotIn("](CHANGELOG.md)", zh_text)

            guide1_en = (out / "guides/01-getting-started.md").read_text(encoding="utf-8")
            self.assertIn("**English** | [简体中文](../zh/guides/01-getting-started.md)", guide1_en)
            self.assertIn("](../reference/datalog.md)", guide1_en)
            self.assertNotIn("](../datalog/README.md)", guide1_en)

            guide1_zh = (out / "zh/guides/01-getting-started.md").read_text(encoding="utf-8")
            self.assertIn("[English](../../guides/01-getting-started.md) | **简体中文**", guide1_zh)
            self.assertIn("](../reference/datalog.md)", guide1_zh)

            ref_dl_zh = (out / "zh/reference/datalog.md").read_text(encoding="utf-8")
            self.assertIn("[English](../../reference/datalog.md) | **简体中文**", ref_dl_zh)
            self.assertIn("](../guides/01-getting-started.md)", ref_dl_zh)
            self.assertIn("](lattice.md)", ref_dl_zh)

            api_en = (out / "reference/api-mbti.md").read_text(encoding="utf-8")
            api_zh = (out / "zh/reference/api-mbti.md").read_text(encoding="utf-8")
            for text in (api_en, api_zh):
                self.assertIn('package "wehhew/latticelog"', text)
                self.assertIn('package "wehhew/latticelog/lattice"', text)

    def test_mkdocs_config_and_pages_workflow_contract(self) -> None:
        try:
            import yaml
        except ModuleNotFoundError:
            if os.environ.get("CI", "").lower() == "true":
                raise
            self.skipTest(
                "PyYAML not installed; run: python3 -m pip install -r requirements-dev.txt"
            )

        mkdocs_text = (ROOT / "mkdocs.yml").read_text(encoding="utf-8")
        sanitized = mkdocs_text.replace(
            "!!python/name:pymdownx.superfences.fence_code_format",
            "pymdownx.superfences.fence_code_format",
        ).replace(
            "!!python/object/apply:pymdownx.slugs.slugify",
            "",
        )
        cfg = yaml.safe_load(sanitized)
        self.assertEqual(cfg["site_name"], "latticelog")
        self.assertEqual(cfg["docs_dir"], "_build/docs_src")
        self.assertEqual(cfg["site_dir"], "_build/site")
        self.assertEqual(cfg["theme"]["name"], "material")
        self.assertEqual(len(cfg["extra"]["alternate"]), 2)

        wf_text = (ROOT / ".github" / "workflows" / "docs-pages.yml").read_text(encoding="utf-8")
        wf = yaml.safe_load(wf_text)
        triggers = wf.get("on", wf.get(True))
        self.assertIn("push", triggers)
        self.assertIn("pull_request", triggers)
        self.assertIn("workflow_dispatch", triggers)
        self.assertEqual(wf["permissions"]["pages"], "write")
        self.assertEqual(wf["permissions"]["id-token"], "write")
        self.assertIn("mkdocs build --strict", wf_text)
        self.assertIn("actions/deploy-pages@v4", wf_text)


if __name__ == "__main__":
    unittest.main()
