#!/usr/bin/env python3
"""Unit tests for MkDocs Material static docs staging and workflow contract."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import prepare_docs_site as prep  # noqa: E402


class PrepareDocsSiteTests(unittest.TestCase):
    def test_assembles_all_expected_pages_with_rewritten_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "docs_src"
            written = prep.prepare_docs_site(out)
            expected = {
                "index.md",
                "zh.md",
                "guides/01-getting-started.md",
                "guides/02-dsl-and-lattices.md",
                "guides/03-e006-and-diagnostics.md",
                "guides/04-provenance-json-rowview.md",
                "guides/05-cookbook.md",
                "guides/06-architecture-and-budgets.md",
                "reference/datalog.md",
                "reference/lattice.md",
                "reference/api-mbti.md",
                "contributing.md",
            }
            self.assertEqual(set(written), expected)

            index_text = (out / "index.md").read_text(encoding="utf-8")
            self.assertIn("](zh.md)", index_text)
            self.assertIn("](guides/01-getting-started.md)", index_text)
            self.assertIn("](reference/datalog.md)", index_text)
            self.assertNotIn("](docs/", index_text)
            self.assertNotIn("](LICENSE)", index_text)

            zh_text = (out / "zh.md").read_text(encoding="utf-8")
            self.assertIn("](index.md)", zh_text)
            self.assertIn("](guides/03-e006-and-diagnostics.md)", zh_text)

            guide1 = (out / "guides/01-getting-started.md").read_text(encoding="utf-8")
            self.assertIn("](../reference/datalog.md)", guide1)
            self.assertNotIn("](../datalog/README.md)", guide1)

            ref_dl = (out / "reference/datalog.md").read_text(encoding="utf-8")
            self.assertIn("](../guides/01-getting-started.md)", ref_dl)
            self.assertIn("](lattice.md)", ref_dl)

            api_text = (out / "reference/api-mbti.md").read_text(encoding="utf-8")
            self.assertIn('package "wehhew/latticelog"', api_text)
            self.assertIn('package "wehhew/latticelog/lattice"', api_text)

    def test_mkdocs_config_and_pages_workflow_contract(self) -> None:
        import yaml

        mkdocs_text = (ROOT / "mkdocs.yml").read_text(encoding="utf-8")
        # Strip Python-specific YAML tags before safe_load validation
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

        wf_text = (ROOT / ".github" / "workflows" / "docs-pages.yml").read_text(encoding="utf-8")
        wf = yaml.safe_load(wf_text)
        # PyYAML parses unquoted `on:` as boolean True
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
