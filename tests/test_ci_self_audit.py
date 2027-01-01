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
        self.assertEqual(len(report["advisory"]["file_stats"]), 27)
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

    def test_line_side_maps_and_sarif_output_on_clean_and_fault_injected_runs(self) -> None:
        import json
        import os
        import subprocess

        facts, side_maps = audit.extract_all_facts_with_locations(REPO_ROOT)
        # 12 EDB relations remain identical to extract_all_facts() (strict_keys safe)
        self.assertEqual(sorted(facts.keys()), sorted(self.live_facts.keys()))
        # FnDef / FnCall / DocLink / PkgDep side-maps capture real 1-based line numbers
        self.assertIn("DatalogError::make", side_maps["fn_def_lines"])
        err_file, err_line = side_maps["fn_def_lines"]["DatalogError::make"]
        self.assertEqual(err_file, "datalog/error.mbt")
        self.assertGreater(err_line, 1)
        self.assertIn("checked_add_i64", side_maps["fn_def_lines"])
        arith_file, arith_line = side_maps["fn_def_lines"]["checked_add_i64"]
        self.assertEqual(arith_file, "datalog/arith.mbt")
        self.assertGreater(arith_line, 1)
        self.assertGreater(len(side_maps["fn_call_lines"]), 100)
        self.assertGreater(len(side_maps["doc_link_lines"]), 10)
        self.assertGreater(len(side_maps["pkg_dep_lines"]), 5)

        # Verify exact line number tracking for Markdown links past fenced code blocks
        md_sample = (
            "# Header\n"
            "```md\n"
            "[Ignored](nope.md)\n"
            "```\n"
            "Real link [Guide](docs/01-getting-started.md#top)\n"
            "\n"
            "[ref]: LICENSE\n"
        )
        with_lines = audit.extract_markdown_relative_links_with_lines(md_sample)
        self.assertEqual(
            with_lines,
            [
                ("docs/01-getting-started.md#top", "docs/01-getting-started.md", 5),
                ("LICENSE", "LICENSE", 7),
            ],
        )

        # 1. Clean repo `--sarif` exits 0 with 0 results and valid SARIF 2.1.0
        with tempfile.TemporaryDirectory() as td:
            clean_sarif_path = Path(td) / "clean.sarif"
            rc = audit.main(["--sarif", str(clean_sarif_path)])
            self.assertEqual(rc, 0)
            clean_sarif = json.loads(clean_sarif_path.read_text(encoding="utf-8"))
            self.assertEqual(clean_sarif["version"], "2.1.0")
            self.assertEqual(clean_sarif["runs"][0]["results"], [])

        # 2. Fault-injected run produces SARIF with per-hop file/line codeFlows & strict §3.38.8 kinds
        mutated = copy.deepcopy(facts)
        mutated_maps = copy.deepcopy(side_maps)
        mutated["FnCall"].append({"caller": "DatalogError::make", "callee": "checked_add_i64"})
        mutated["DocLink"].append(
            {
                "src": "datalog/README.md",
                "raw_target": "../docs/missing.md",
                "resolved_target": "docs/missing.md",
                "target_exists": False,
            }
        )
        mutated_maps["doc_link_lines"][("datalog/README.md", "../docs/missing.md")] = 42

        report = audit.execute_audit_facts(mutated)
        self.assertFalse(report["passed"])
        sarif = audit.build_sarif_report(report, mutated_maps)
        self.assertEqual(sarif["version"], "2.1.0")
        results = sarif["runs"][0]["results"]
        self.assertGreaterEqual(len(results), 3)

        by_rule = {r["ruleId"]: r for r in results}
        self.assertIn("LL-AUDIT-LAYER-VIOLATION", by_rule)
        self.assertIn("LL-AUDIT-BROKEN-DOC-LINK", by_rule)
        self.assertIn("LL-AUDIT-BROKEN-PKG-README-LINK", by_rule)

        # Layer violation points to exact real `DatalogError::make` line in datalog/error.mbt
        layer_res = by_rule["LL-AUDIT-LAYER-VIOLATION"]
        self.assertEqual(
            layer_res["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
            "datalog/error.mbt",
        )
        self.assertEqual(
            layer_res["locations"][0]["physicalLocation"]["region"]["startLine"],
            err_line,
        )
        self.assertNotIn("proofDag", layer_res.get("properties", {}))
        # Per-hop codeFlows include BOTH datalog/error.mbt and datalog/arith.mbt with real lines!
        layer_hops = [
            loc
            for cf in layer_res.get("codeFlows", [])
            for tf in cf["threadFlows"]
            for loc in tf["locations"]
        ]
        layer_uris = {
            h["location"]["physicalLocation"]["artifactLocation"]["uri"]
            for h in layer_hops
        }
        self.assertIn("datalog/error.mbt", layer_uris)
        self.assertIn("datalog/arith.mbt", layer_uris)

        # Broken doc link jumps directly to line 42 in datalog/README.md
        doc_res = by_rule["LL-AUDIT-BROKEN-DOC-LINK"]
        self.assertEqual(
            doc_res["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
            "datalog/README.md",
        )
        self.assertEqual(
            doc_res["locations"][0]["physicalLocation"]["region"]["startLine"],
            42,
        )

        # All emitted `kinds` strictly belong to OASIS SARIF 2.1.0 §3.38.8 vocabulary
        for res in results:
            self.assertIn("primaryLocationLineHash", res["partialFingerprints"])
            self.assertEqual(len(res["partialFingerprints"]["primaryLocationLineHash"]), 64)
            for cf in res.get("codeFlows", []):
                for tf in cf["threadFlows"]:
                    for tfl in tf["locations"]:
                        for k in tfl.get("kinds", []):
                            self.assertIn(k, audit.OASIS_210_THREAD_FLOW_KINDS)

        # Opt-in include_raw_proof_dag embeds raw Proof DAG JSON
        sarif_raw = audit.build_sarif_report(report, mutated_maps, include_raw_proof_dag=True)
        for res in sarif_raw["runs"][0]["results"]:
            self.assertIn("proofDag", res["properties"])

        # Validate against official OASIS SARIF 2.1.0 JSON Schema when configured
        schema_path = os.environ.get("LATTICELOG_SARIF_SCHEMA_PATH", "").strip()
        require_schema = os.environ.get("LATTICELOG_REQUIRE_SARIF_SCHEMA", "") == "1"
        if require_schema and (not schema_path or not Path(schema_path).is_file()):
            self.fail(f"LATTICELOG_REQUIRE_SARIF_SCHEMA=1 requires valid schema at {schema_path!r}")
        if schema_path and Path(schema_path).is_file():
            try:
                import jsonschema  # type: ignore[import-not-found]
            except ModuleNotFoundError:
                # Fall back to Node + ajv when running under local/JS tools dir
                tools_dir = os.environ.get("LATTICELOG_NPM_TOOLS_DIR", "")
                if tools_dir and (Path(tools_dir) / "node_modules" / "ajv").is_dir():
                    with tempfile.TemporaryDirectory() as td:
                        for name, payload in (
                            ("clean.sarif", clean_sarif),
                            ("fault.sarif", sarif),
                            ("raw.sarif", sarif_raw),
                        ):
                            payload_p = Path(td) / name
                            payload_p.write_text(json.dumps(payload), encoding="utf-8")
                            js_check = (
                                "const fs=require('fs'),Ajv=require('ajv'),af=require('ajv-formats');"
                                "const s=JSON.parse(fs.readFileSync(process.argv[1],'utf8'));"
                                "delete s.$schema; if(s.id&&!s.$id){s.$id=s.id;delete s.id;}"
                                "const ajv=new Ajv({strict:false,allErrors:true}); af(ajv);"
                                "const v=ajv.compile(s);"
                                "const d=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));"
                                "if(!v(d)){console.error(JSON.stringify(v.errors,null,2));process.exit(1);}"
                            )
                            env = dict(os.environ)
                            env["NODE_PATH"] = str(Path(tools_dir) / "node_modules")
                            proc = subprocess.run(
                                ["node", "-e", js_check, schema_path, str(payload_p)],
                                capture_output=True,
                                text=True,
                                env=env,
                                check=False,
                            )
                            self.assertEqual(proc.returncode, 0, msg=proc.stderr)
                elif require_schema:
                    self.fail("LATTICELOG_REQUIRE_SARIF_SCHEMA=1 requires python jsonschema or node ajv")
            else:
                schema = json.loads(Path(schema_path).read_text(encoding="utf-8"))
                checker = jsonschema.FormatChecker()
                if require_schema:
                    self.assertIn("uri", checker.checkers)
                    self.assertIn("uri-reference", checker.checkers)
                validator = jsonschema.Draft4Validator(schema, format_checker=checker)
                validator.validate(clean_sarif)
                validator.validate(sarif)
                validator.validate(sarif_raw)

    def test_sarif_hardening_dot_segments_single_encoding_deep_chain_and_malformed_nodes(self) -> None:
        # 1. RFC 3986 dot-segment resolution & segment space preservation
        self.assertEqual(audit._normalize_artifact_uri("docs/zh/../01.md"), "docs/01.md")
        self.assertEqual(audit._normalize_artifact_uri("a/b/../c.mbt"), "a/c.mbt")
        self.assertEqual(audit._normalize_artifact_uri("foo/ bar.md"), "foo/%20bar.md")

        # 2. No double percent-encoding in codeFlows fallback URI
        space_report = {
            "ok": True,
            "engine_version": "0.2.2",
            "blocking": [
                {
                    "group": "docs",
                    "relation": "OrphanDoc",
                    "row": {"path": "docs/my guide.md"},
                    "proof": {
                        "version": 1,
                        "root": 1,
                        "nodes": {
                            "0": {
                                "type": "NegatedAbsence",
                                "rel": "ReachableDoc",
                                "key_pattern": ["docs/my guide.md"],
                            },
                            "1": {
                                "type": "RuleDerivation",
                                "rule_id": 0,
                                "head": {"rel": "OrphanDoc", "key": ["docs/my guide.md"]},
                                "premises": [],
                                "negations": [0],
                            },
                        },
                    },
                }
            ],
        }
        space_sarif = audit.build_sarif_report(space_report)
        res0 = space_sarif["runs"][0]["results"][0]
        self.assertEqual(
            res0["locations"][0]["physicalLocation"]["artifactLocation"]["uri"],
            "docs/my%20guide.md",
        )
        for hop in res0["codeFlows"][0]["threadFlows"][0]["locations"]:
            self.assertEqual(
                hop["location"]["physicalLocation"]["artifactLocation"]["uri"],
                "docs/my%20guide.md",
            )

        # 3. Deep linear chain (1,500 nodes) must not hit Python RecursionError
        deep_nodes: dict[str, dict] = {
            "0": {"type": "EdbFact", "rel": "ProdFile", "key": ["a.mbt"]}
        }
        for i in range(1, 1500):
            deep_nodes[str(i)] = {
                "type": "RuleDerivation",
                "rule_id": 0,
                "head": {"rel": "FileDep", "key": [f"f{i}.mbt"]},
                "premises": [i - 1],
            }
        deep_cfs = audit._proof_dag_to_sarif_code_flows(
            {"version": 1, "root": 1499, "nodes": deep_nodes},
            {},
            "datalog/a.mbt",
            1,
            max_hops=8,
            max_flows=2,
        )
        self.assertEqual(len(deep_cfs), 1)
        self.assertEqual(len(deep_cfs[0]["threadFlows"][0]["locations"]), 8)

        # 4. Malformed / unknown ProofNode and bad root must never crash
        for bad_dag in (
            {"version": 1, "root": None, "nodes": {}},
            {"version": 1, "root": 0, "nodes": {"0": {"type": "Widened", "rel": "X", "key": ["a"]}}},
            {
                "version": 1,
                "root": 1,
                "nodes": {
                    "0": {"type": "Truncated"},
                    "1": {"type": "RuleDerivation", "rule_id": 0, "head": {"rel": "A", "key": ["x"]}, "premises": None},
                },
            },
        ):
            cfs = audit._proof_dag_to_sarif_code_flows(bad_dag, {}, "datalog/a.mbt", 1)
            self.assertIsInstance(cfs, list)

        # 5. Dropped long candidate chain must NOT trigger false-positive truncatedHops
        mixed_nodes = {
            "0": {"type": "EdbFact", "rel": "ProdFile", "key": ["short.mbt"]},
            "1": {"type": "EdbFact", "rel": "ProdFile", "key": ["l1.mbt"]},
            "2": {"type": "RuleDerivation", "rule_id": 0, "head": {"rel": "FileDep", "key": ["l2.mbt"]}, "premises": [1]},
            "3": {"type": "RuleDerivation", "rule_id": 0, "head": {"rel": "FileDep", "key": ["l3.mbt"]}, "premises": [2]},
            "4": {"type": "RuleDerivation", "rule_id": 0, "head": {"rel": "FileDep", "key": ["l4.mbt"]}, "premises": [3]},
            "5": {"type": "LatticeJoin", "rel": "Top", "key": ["k"], "value": 1, "inputs": [0, 4]},
        }
        mixed_cfs = audit._proof_dag_to_sarif_code_flows(
            {"version": 1, "root": 5, "nodes": mixed_nodes},
            {},
            "datalog/a.mbt",
            1,
            max_hops=3,
            max_flows=1,
        )
        self.assertEqual(len(mixed_cfs[0]["threadFlows"]), 1)
        self.assertEqual(len(mixed_cfs[0]["threadFlows"][0]["locations"]), 2)
        self.assertNotIn("truncatedHops", mixed_cfs[0].get("properties", {}))
        self.assertTrue(mixed_cfs[0]["properties"]["truncatedFlows"])


if __name__ == "__main__":
    unittest.main()
