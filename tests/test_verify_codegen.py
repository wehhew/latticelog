#!/usr/bin/env python3
"""Unit and live-compiler negative tests for `scripts/verify_codegen.py`."""

from __future__ import annotations

from pathlib import Path
import re
import shutil
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import verify_codegen as vc  # noqa: E402


class TestVerifyCodegen(unittest.TestCase):
    def test_113_keywords_match_codegen_mbt_exactly(self) -> None:
        self.assertEqual(len(vc.ALL_MOONBIT_KEYWORDS), 113)
        self.assertEqual(len(set(vc.ALL_MOONBIT_KEYWORDS)), 113)
        src = (REPO_ROOT / "tools" / "codegen" / "codegen.mbt").read_text(encoding="utf-8")
        m = re.search(
            r"fn is_moonbit_keyword\(name : String\) -> Bool \{(.*?)_ => false",
            src,
            re.DOTALL,
        )
        self.assertIsNotNone(m, "Failed to locate is_moonbit_keyword in tools/codegen/codegen.mbt")
        mbt_keywords = re.findall(r'"([a-z_]+)"', m.group(1))
        self.assertEqual(len(mbt_keywords), 113)
        self.assertEqual(set(mbt_keywords), set(vc.ALL_MOONBIT_KEYWORDS))

    def test_collect_ecosystem_dsls_covers_all_sources_without_truncation(self) -> None:
        dsls = dict(vc.collect_ecosystem_dsls(REPO_ROOT))
        expected = {
            "ci_audit",
            "playground_bridge",
            "tpl_01_sbom",
            "tpl_02_rbac",
            "tpl_03_guard",
            "tpl_04_ts_arch",
            "tpl_04_ts_taint",
            "playground_preset_1",
            "playground_preset_2",
            "playground_preset_3",
            "playground_preset_4",
            "playground_preset_5",
            "torture_112kw_collisions",
        }
        self.assertTrue(expected.issubset(dsls.keys()), f"Missing DSLs: {expected - set(dsls.keys())}")
        for name, dsl in dsls.items():
            self.assertTrue(
                "rel " in dsl or "lat " in dsl,
                f"Extracted DSL `{name}` does not contain any rel/lat declarations",
            )
        # Regression test for escaped backticks (`\``) inside playground_preset_2
        self.assertIn("rel DenyReason(", dsls["playground_preset_2"])

    def test_js_template_extractor_handles_escaped_backticks_and_slashes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            js_const = tmp / "const.mjs"
            js_const.write_text(
                "export const SAMPLE_DSL = `\n"
                "// note with \\`backticks\\` and \\${literal}\n"
                "rel AfterBacktick(x: Str).\n"
                "AfterBacktick(\"a\\\\nb\").\n"
                "`;\n",
                encoding="utf-8",
            )
            extracted = vc._extract_js_template_const(js_const, "SAMPLE_DSL")
            self.assertIn("// note with `backticks` and ${literal}", extracted)
            self.assertIn("rel AfterBacktick(x: Str).", extracted)
            self.assertIn('AfterBacktick("a\\nb").', extracted)

            js_presets = tmp / "samples.js"
            js_presets.write_text(
                "export const PLAYGROUND_PRESETS = [\n"
                "  { id: 'a', dsl: `// \\`neg\\`\nrel A(x: Int).` },\n"
                "  { id: 'b', dsl: `rel B(x: Int).` },\n"
                "  { id: 'c', dsl: `rel C(x: Int).` },\n"
                "  { id: 'd', dsl: `rel D(x: Int).` },\n"
                "  { id: 'e', dsl: `rel E(x: Int).` },\n"
                "];\n",
                encoding="utf-8",
            )
            presets = dict(vc._extract_playground_presets(js_presets))
            self.assertIn("rel A(x: Int).", presets["playground_preset_1"])

    def test_check_generated_modules_rejects_empty_and_invalid_names(self) -> None:
        with self.assertRaises(ValueError):
            vc.check_generated_modules(REPO_ROOT, {})
        with self.assertRaises(ValueError):
            vc.check_generated_modules(REPO_ROOT, {"../bad": ""})

    def test_ci_workflow_runs_verify_codegen_gate(self) -> None:
        wf = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("python scripts/verify_codegen.py", wf)
        self.assertIn("tests/test_verify_codegen.py", wf)

    @unittest.skipUnless(shutil.which("moon"), "requires MoonBit toolchain on PATH")
    def test_live_gate_rejects_unescaped_keywords_and_collisions(self) -> None:
        mbti_paths = [
            REPO_ROOT / "datalog" / "pkg.generated.mbti",
            REPO_ROOT / "datalog" / "lattice" / "pkg.generated.mbti",
        ]
        mbti_before = {p: p.read_bytes() for p in mbti_paths}

        valid_mod = (
            "///|\n/// Good.\npub(all) struct GoodRow {\n  x : @latticelog.Value\n}\n"
        )
        # Positive control: valid_mod MUST pass cleanly on its own (no [0029] unused package)
        self.assertEqual(vc.check_generated_modules(REPO_ROOT, {"good_a": valid_mod}), ["good_a"])

        # Hard invariant: check_generated_modules MUST NOT mutate tracked datalog/**/*.mbti
        for p, before_bytes in mbti_before.items():
            self.assertEqual(
                p.read_bytes(),
                before_bytes,
                f"check_generated_modules mutated tracked file {p}",
            )

        # 1. Hard parse error (`var` unescaped) MUST fail with parse error [3002] mentioning `var`
        bad_hard_kw = (
            "///|\n/// Bad.\npub(all) struct BadRow {\n  var : @latticelog.Value\n}\n"
        )
        with self.assertRaises(RuntimeError) as ctx_hard:
            vc.check_generated_modules(REPO_ROOT, {"bad_hard": bad_hard_kw})
        self.assertIn("3002", str(ctx_hard.exception))
        self.assertIn("var", str(ctx_hard.exception))

        # 2. `[0035]` reserved word (`ref` unescaped) MUST fail under --deny-warn
        bad_reserved = (
            "///|\n/// Bad.\npub(all) struct BadRefRow {\n  ref : @latticelog.Value\n}\n"
        )
        with self.assertRaises(RuntimeError) as ctx_res:
            vc.check_generated_modules(REPO_ROOT, {"bad_ref": bad_reserved})
        self.assertIn("0035", str(ctx_res.exception))
        self.assertNotIn("0029", str(ctx_res.exception))

        # 3. Live moonc v1.0.0-rc3 `[0035]` reserved word (`member` unescaped) MUST fail
        bad_rc3_reserved = (
            "///|\n/// Bad.\npub(all) struct BadMemberRow {\n  member : @latticelog.Value\n}\n"
        )
        with self.assertRaises(RuntimeError) as ctx_member:
            vc.check_generated_modules(REPO_ROOT, {"bad_member": bad_rc3_reserved})
        self.assertIn("0035", str(ctx_member.exception))
        self.assertNotIn("0029", str(ctx_member.exception))

        # 4. Cross-relation duplicate struct (`[4051]`) MUST fail
        bad_dup_struct = (
            "///|\n/// A.\npub(all) struct FooRow {\n  x : @latticelog.Value\n}\n"
            "///|\n/// B.\npub(all) struct FooRow {\n  y : @latticelog.Value\n}\n"
        )
        with self.assertRaises(RuntimeError) as ctx_dup:
            vc.check_generated_modules(REPO_ROOT, {"bad_dup": bad_dup_struct})
        self.assertIn("4051", str(ctx_dup.exception))
        self.assertNotIn("0029", str(ctx_dup.exception))

        # 5. Cross-relation duplicate function (`[4051]` toplevel identifier declared twice) MUST fail
        bad_dup_fn = (
            "///|\n/// A.\npub fn add_foo(engine : @latticelog.Engine) -> Bool raise @latticelog.DatalogError {\n"
            "  engine.add_fact(\"Foo\", ([] : Array[@latticelog.Value]))\n"
            "}\n"
            "///|\n/// B.\npub fn add_foo(engine : @latticelog.Engine) -> Bool raise @latticelog.DatalogError {\n"
            "  engine.add_fact(\"foo\", ([] : Array[@latticelog.Value]))\n"
            "}\n"
        )
        with self.assertRaises(RuntimeError) as ctx_fn:
            vc.check_generated_modules(REPO_ROOT, {"bad_fn": bad_dup_fn})
        self.assertIn("4051", str(ctx_fn.exception))
        self.assertIn("add_foo", str(ctx_fn.exception))

        # 6. Duplicate trait impl (`[4056]`) MUST fail
        bad_dup_impl = (
            "///|\n/// A.\npub(all) struct DupImplRow {\n  x : Int64\n}\n"
            "///|\npub impl @latticelog.FromRow for DupImplRow with fn from_row(rv) {\n  { x: rv.get_int64(0) }\n}\n"
            "///|\npub impl @latticelog.FromRow for DupImplRow with fn from_row(rv) {\n  { x: rv.get_int64(0) }\n}\n"
        )
        with self.assertRaises(RuntimeError) as ctx_impl:
            vc.check_generated_modules(REPO_ROOT, {"bad_impl": bad_dup_impl})
        self.assertIn("4056", str(ctx_impl.exception))

        # 7. Multi-module workspace MUST NOT skip failing second member after valid first member
        with self.assertRaises(RuntimeError) as ctx_multi:
            vc.check_generated_modules(REPO_ROOT, {"good_a": valid_mod, "bad_b": bad_rc3_reserved})
        self.assertIn("0035", str(ctx_multi.exception))
        self.assertNotIn("0029", str(ctx_multi.exception))


if __name__ == "__main__":
    unittest.main()
