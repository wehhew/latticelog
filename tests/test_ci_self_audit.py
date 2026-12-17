"""Unit and end-to-end fault-injection tests for `scripts/ci_self_audit.py`."""

from __future__ import annotations

import copy
from pathlib import Path
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import ci_self_audit as audit  # noqa: E402


class TestMoonBitLexerAndCallExtraction(unittest.TestCase):
    def test_strips_comments_and_multiline_strings_but_keeps_interpolation_calls(self) -> None:
        src = (
            "// comment_call(1) should vanish\n"
            "fn f(x : Int) -> String {\n"
            "  let raw =\n"
            "    #| fake_in_raw(1)\n"
            "  let plain = \"fake_in_plain(2)\"\n"
            "  let interp = \"prefix \\{real_interp_call(nested_call(x))} suffix\"\n"
            "  let nested = \"outer \\{outer_call(\"inner \\{deep_call(x)}\")} end\"\n"
            "  let ml_interp =\n"
            "    $| line \\{ml_real_call(x)} text\n"
            "  let ch = '('\n"
            "  interp\n"
            "}\n"
        )
        cleaned = audit.strip_mbt_comments_and_strings(src)
        self.assertEqual(len(cleaned.splitlines()), len(src.splitlines()))
        self.assertNotIn("comment_call", cleaned)
        self.assertNotIn("fake_in_raw", cleaned)
        self.assertNotIn("fake_in_plain", cleaned)
        self.assertIn("real_interp_call", cleaned)
        self.assertIn("nested_call", cleaned)
        self.assertIn("outer_call", cleaned)
        self.assertIn("deep_call", cleaned)
        self.assertIn("ml_real_call", cleaned)

    def test_extract_mbt_facts_resolves_interp_and_struct_field_methods_without_stdlib_noise(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            (d / "error.mbt").write_text(
                "pub fn helper_fmt(x : Int) -> String {\n  x.to_string()\n}\n",
                encoding="utf-8",
                newline="\n",
            )
            (d / "index.mbt").write_text(
                "priv struct FlatHashIndex {\n  dummy : Int\n}\n"
                "fn FlatHashIndex::clear_release(self : FlatHashIndex) -> Unit {\n"
                "  let _ = self.dummy\n"
                "}\n",
                encoding="utf-8",
                newline="\n",
            )
            (d / "table.mbt").write_text(
                "priv struct Table {\n  indexes : Array[FlatHashIndex]\n}\n"
                "fn Table::clear_release(self : Table) -> String {\n"
                "  // Table::fake_comment()\n"
                "  for idx in self.indexes {\n"
                "    idx.clear_release()\n"
                "  }\n"
                "  \"msg=\\{helper_fmt(1)}\"\n"
                "}\n",
                encoding="utf-8",
                newline="\n",
            )
            # Test file must be ignored
            (d / "table_wbtest.mbt").write_text(
                "test \"ignored\" { ignore(helper_fmt(1)) }\n",
                encoding="utf-8",
                newline="\n",
            )

            facts = audit.extract_mbt_facts(d)
            calls = {(r["caller"], r["callee"]) for r in facts["FnCall"]}
            self.assertIn(("Table::clear_release", "FlatHashIndex::clear_release"), calls)
            self.assertIn(("Table::clear_release", "helper_fmt"), calls)
            files = {r["file"] for r in facts["ProdFile"]}
            self.assertNotIn("table_wbtest.mbt", files)


class TestPackageAndMarkdownParsers(unittest.TestCase):
    def test_parse_moon_pkg_imports_distinguishes_prod_and_wbtest(self) -> None:
        pkg_text = """
        // comment import { "ignored/pkg" }
        import {
          "moonbitlang/core/builtin",
          "moonbitlang/core/json" @j,
        }

        import {
          "moonbitlang/core/bigint",
          "wehhew/latticelog/lattice",
        } for "wbtest"
        """
        parsed = audit.parse_moon_pkg_imports(pkg_text)
        self.assertEqual(
            parsed,
            [
                ("moonbitlang/core/builtin", "prod"),
                ("moonbitlang/core/json", "prod"),
                ("moonbitlang/core/bigint", "wbtest"),
                ("wehhew/latticelog/lattice", "wbtest"),
            ],
        )

    def test_parse_moon_mod_imports_strips_versions(self) -> None:
        mod_text = """
        name = "wehhew/latticelog"
        import {
          "some/external@0.2.3",
          "another/lib",
        }
        """
        self.assertEqual(
            audit.parse_moon_mod_imports(mod_text),
            ["some/external", "another/lib"],
        )

    def test_parse_package_list_normalizes_windows_separators(self) -> None:
        sample = (
            "Running moon check ...\n"
            "Finished. moon: no work to do\n"
            "Check passed\n"
            "README.md\n"
            "lattice\\README.md\n"
            "lattice\\builtins.mbt\n"
            "Package to \\\\?\\F:\\repo\\_build\\publish\\pkg.zip\n"
        )
        self.assertEqual(
            audit.parse_package_list_output(sample),
            ["README.md", "lattice/README.md", "lattice/builtins.mbt"],
        )

    def test_markdown_link_parser_handles_anchors_code_fences_and_inline_code(self) -> None:
        md = (
            "# Title\n"
            "See [Guide](docs/01-getting-started.md#quick-start) and [Ext](https://example.com/a.md).\n"
            "Skip [AnchorOnly](#section) and `[CodeLink](does/not/exist.md)`.\n"
            "```markdown\n"
            "[FencedLink](also/not/real.md)\n"
            "```\n"
            "With title: [Lic](LICENSE \"Apache\") and [Ref][r1]\n"
            "\n"
            "[r1]: ../datalog/README.md#top\n"
        )
        links = audit.extract_markdown_relative_links(md)
        self.assertEqual(
            links,
            [
                ("docs/01-getting-started.md#quick-start", "docs/01-getting-started.md"),
                ("LICENSE", "LICENSE"),
                ("../datalog/README.md#top", "../datalog/README.md"),
            ],
        )

    def test_mkdocs_nav_parser_and_mapping(self) -> None:
        mkdocs = (
            "site_name: test\n"
            "nav:\n"
            "  - Home: index.md\n"
            "  - Guides:\n"
            "      - Start: guides/01-getting-started.md\n"
            "  - 中文:\n"
            "      - 快速上手: zh/guides/01-getting-started.md\n"
            "      - 参与贡献: zh/contributing.md\n"
            "      - API: zh/reference/api-mbti.md\n"
            "extra:\n"
            "  - ignored: nope.md\n"
        )
        nav = audit.parse_mkdocs_nav_pages(mkdocs)
        self.assertEqual(
            nav,
            [
                "index.md",
                "guides/01-getting-started.md",
                "zh/guides/01-getting-started.md",
                "zh/contributing.md",
                "zh/reference/api-mbti.md",
            ],
        )
        mapped = [audit.map_mkdocs_site_path_to_repo(p) for p in nav]
        self.assertEqual(
            mapped,
            [
                "README.md",
                "docs/01-getting-started.md",
                "docs/zh/01-getting-started.md",
                "docs/zh/contributing.md",
                None,
            ],
        )

    def test_format_proof_tree_and_summary_render_blocking_and_error(self) -> None:
        sample_dag = {
            "version": 1,
            "root": 2,
            "nodes": {
                "0": {"type": "EdbFact", "rel": "DocPage", "key": ["docs/orphan.md", "en", "guide:orphan.md"]},
                "1": {"type": "NegatedAbsence", "rel": "DocReach", "key_pattern": ["docs/orphan.md"], "reason": "absent_in_stratum"},
                "2": {
                    "type": "RuleDerivation",
                    "rule_name": "OrphanDoc",
                    "head": {"rel": "OrphanDoc", "key": ["docs/orphan.md"]},
                    "premises": [0],
                    "negations": [1],
                    "aggregates": [],
                },
            },
        }
        tree = audit.format_proof_tree(sample_dag)
        self.assertIn("RuleDerivation", tree)
        self.assertIn("EdbFact", tree)
        self.assertIn("NegatedAbsence", tree)

        err_md = audit.render_markdown_summary(
            {"ok": False, "passed": False, "error": {"diagnostic": "error[E013]: bad json"}}
        )
        self.assertIn("ENGINE ERROR", err_md)
        self.assertIn("error[E013]", err_md)


class TestEndToEndDogfoodAudit(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if not audit.DEFAULT_MODULE.is_file():
            raise unittest.SkipTest(
                f"Compiled audit JS module missing at {audit.DEFAULT_MODULE}; "
                "run `moon -C tools/ci_audit build --target js` to enable E2E tests."
            )
        cls.live_facts = audit.extract_all_facts(REPO_ROOT)

    def test_live_repository_passes_with_zero_blocking_violations(self) -> None:
        report = audit.execute_audit_facts(self.live_facts)
        self.assertTrue(report["ok"], msg=str(report.get("error")))
        self.assertTrue(report["passed"], msg=str(report.get("blocking")))
        self.assertEqual(report["blocking_count"], 0)
        self.assertEqual(len(report["advisory"]["file_stats"]), 26)
        self.assertEqual(len(report["advisory"]["known_cycles"]), 1)
        self.assertGreaterEqual(len(report["advisory"]["pub_can_abort"]), 10)
        summary = audit.render_markdown_summary(report)
        self.assertIn("PASS (0 blocking violations)", summary)

    def test_e2e_fault_injection_detects_violations_with_explain_proofs(self) -> None:
        mutated = copy.deepcopy(self.live_facts)
        # 1. Inject forbidden third-party prod dep
        mutated["PkgDep"].append(
            {"src": "wehhew/latticelog", "dst": "thirdparty/bad", "scope": "prod"}
        )
        # 2. Inject reverse layer call + new base-file cycle (error <-> arith)
        mutated["FnCall"].append(
            {"caller": "DatalogError::make", "callee": "checked_add_i64"}
        )
        # 3. Inject out-of-package README link
        mutated["DocLink"].append(
            {
                "src": "datalog/README.md",
                "raw_target": "../docs/01-getting-started.md",
                "resolved_target": "docs/01-getting-started.md",
                "target_exists": True,
            }
        )
        # 4. Inject orphan + bilingual drift doc
        mutated["DocPage"].append(
            {
                "path": "docs/99-unlinked-only-en.md",
                "lang": "en",
                "slug": "guide:99-unlinked-only-en.md",
            }
        )

        report = audit.execute_audit_facts(mutated)
        self.assertTrue(report["ok"])
        self.assertFalse(report["passed"])
        rels = {item["relation"] for item in report["blocking"]}
        self.assertIn("ForbiddenProdDep", rels)
        self.assertIn("UnexpectedLayerViolation", rels)
        self.assertIn("UnexpectedFileCycle", rels)
        self.assertIn("BrokenPackageReadmeLink", rels)
        self.assertIn("OrphanDoc", rels)
        self.assertIn("BilingualDrift", rels)

        for item in report["blocking"]:
            dag = item["proof"]
            self.assertIsInstance(dag, dict)
            self.assertEqual(dag.get("version"), 1)
            self.assertGreater(len(dag.get("nodes", {})), 0)
            tree = audit.format_proof_tree(dag)
            self.assertIn("[#", tree)

        summary = audit.render_markdown_summary(report)
        self.assertIn("FAIL (", summary)
        self.assertIn("Blocking Violations", summary)

    def test_cli_main_exits_zero_and_writes_summary_on_clean_repo(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            summary_path = Path(td) / "summary.md"
            rc = audit.main(["--summary-out", str(summary_path)])
            self.assertEqual(rc, 0)
            content = summary_path.read_text(encoding="utf-8")
            self.assertIn("PASS (0 blocking violations)", content)
            self.assertIn("FileStats", content)
            self.assertIn("PubCanAbort", content)

    def test_cli_main_exits_one_and_writes_proof_summary_on_violation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            summary_path = Path(td) / "fail_summary.md"
            mutated = copy.deepcopy(self.live_facts)
            mutated["PublishFile"].append({"path": "_build/leaked.wasm"})
            orig_extract = audit.extract_all_facts
            try:
                audit.extract_all_facts = lambda _root, publish_files=None: mutated  # type: ignore[assignment]
                rc = audit.main(["--summary-out", str(summary_path)])
            finally:
                audit.extract_all_facts = orig_extract  # type: ignore[assignment]
            self.assertEqual(rc, 1)
            content = summary_path.read_text(encoding="utf-8")
            self.assertIn("FAIL (", content)
            self.assertIn("PublishManifestViolation", content)
            self.assertIn("EdbFact", content)


if __name__ == "__main__":
    unittest.main()
