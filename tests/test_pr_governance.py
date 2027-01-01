#!/usr/bin/env python3
"""Unit tests for `scripts/check_pr_governance.py`."""

from __future__ import annotations

import json
from pathlib import Path
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import check_pr_governance  # noqa: E402


class PrGovernanceTests(unittest.TestCase):
    def test_tier0_docs_and_tests_only(self) -> None:
        res = check_pr_governance.evaluate_governance(
            ["docs/01-getting-started.md", "test/engine_test.mbt", "bindings/js/test/core.test.mjs"],
            total_loc_churn=120,
        )
        self.assertEqual(res.risk_tier, 0)
        self.assertFalse(res.hard_block)
        self.assertFalse(res.soft_reminder)

        # Large pure docs/test PR (>500 LOC) stays Tier 0
        res_large_docs = check_pr_governance.evaluate_governance(
            ["docs/07-ecosystem-overview.md", "docs/zh/07-ecosystem-overview.md"],
            total_loc_churn=800,
        )
        self.assertEqual(res_large_docs.risk_tier, 0)

    def test_tier1_surface_and_additive_mbti(self) -> None:
        res = check_pr_governance.evaluate_governance(
            ["playground/web/app.js", "README.md"],
            total_loc_churn=45,
        )
        self.assertEqual(res.risk_tier, 1)
        self.assertFalse(res.hard_block)
        self.assertFalse(res.soft_reminder)

        res_mbti = check_pr_governance.evaluate_governance(
            ["bindings/js/bridge/pkg.generated.mbti", "bindings/js/README.md"],
            mbti_diffs={"bindings/js/bridge/pkg.generated.mbti": "@@ -1 +1,2 @@\n+pub fn ll_extra() -> String\n"},
            total_loc_churn=10,
        )
        self.assertEqual(res_mbti.risk_tier, 1)
        self.assertFalse(res_mbti.hard_block)

    def test_tier2_triggers_on_workflow_datalog_mbti_removal_count_and_churn(self) -> None:
        # Workflow change -> Tier 2
        res_wf = check_pr_governance.evaluate_governance([".github/workflows/ci.yml"])
        self.assertEqual(res_wf.risk_tier, 2)

        # Kernel .mbt -> Tier 2
        res_kern = check_pr_governance.evaluate_governance(["datalog/exec.mbt", "docs/06-architecture-and-budgets.md"])
        self.assertEqual(res_kern.risk_tier, 2)

        # .mbti removal -> Tier 2
        res_del = check_pr_governance.evaluate_governance(
            ["datalog/pkg.generated.mbti", "CHANGELOG.md"],
            mbti_diffs={"datalog/pkg.generated.mbti": "@@ -5 +5 @@\n-pub fn old() -> Unit\n"},
        )
        self.assertEqual(res_del.risk_tier, 2)

        # >= 5 prod .ts files -> Tier 2
        res_5 = check_pr_governance.evaluate_governance(
            [f"bindings/js/src/f{i}.ts" for i in range(5)] + ["bindings/js/README.md"]
        )
        self.assertEqual(res_5.risk_tier, 2)

        # Production change with > 500 LOC churn -> Tier 2
        res_loc = check_pr_governance.evaluate_governance(
            ["bindings/js/src/a.ts", "bindings/js/README.md"], total_loc_churn=601
        )
        self.assertEqual(res_loc.risk_tier, 2)

    def test_contract_change_without_docs_hard_blocks_and_label_exempts(self) -> None:
        pkg_base = json.dumps({"exports": {".": "./dist/index.js"}})
        pkg_head = json.dumps({"exports": {".": "./dist/index.js", "./v2": "./dist/v2.js"}})

        blocked = check_pr_governance.evaluate_governance(
            ["bindings/js/package.json"],
            pkg_json_pair=(pkg_base, pkg_head),
            strict_contract_docs=True,
        )
        self.assertEqual(blocked.risk_tier, 2)
        self.assertTrue(blocked.hard_block)
        self.assertIn("bindings/js/package.json#exports", blocked.contract_triggers)

        exempted = check_pr_governance.evaluate_governance(
            ["bindings/js/package.json"],
            labels=["docs-not-needed"],
            pkg_json_pair=(pkg_base, pkg_head),
            strict_contract_docs=True,
        )
        self.assertFalse(exempted.hard_block)

        # Non-exports edit in package.json must NOT hard-block
        pkg_same_exports = json.dumps({"description": "updated", "exports": {".": "./dist/index.js"}})
        non_contract = check_pr_governance.evaluate_governance(
            ["bindings/js/package.json"],
            pkg_json_pair=(pkg_base, pkg_same_exports),
            strict_contract_docs=True,
        )
        self.assertFalse(non_contract.hard_block)
        self.assertTrue(non_contract.soft_reminder)

    def test_ordinary_bugfix_gives_soft_reminder_without_blocking(self) -> None:
        res = check_pr_governance.evaluate_governance(
            ["datalog/exec.mbt", "test/engine_test.mbt"],
            strict_contract_docs=True,
        )
        self.assertEqual(res.risk_tier, 2)
        self.assertFalse(res.hard_block)
        self.assertTrue(res.soft_reminder)
        md = check_pr_governance.render_summary_markdown(res)
        self.assertIn("Docs Sync Reminder", md)

    def test_wasm_universal_abi_and_wit_governance_coverage(self) -> None:
        # Modifying bindings/wasm-universal/abi.mbt + .mbti removal without docs -> Tier 2 + hard block
        blocked_breaking = check_pr_governance.evaluate_governance(
            [
                "bindings/wasm-universal/abi.mbt",
                "bindings/wasm-universal/pkg.generated.mbti",
            ],
            mbti_diffs={
                "bindings/wasm-universal/pkg.generated.mbti": (
                    "@@ -1 +1 @@\n-pub fn ll_exec(Int32, Int32, Int32, Int32) -> Int64\n"
                    "+pub fn ll_exec(Int32, Int32, Int32) -> Int64\n"
                )
            },
            total_loc_churn=20,
            strict_contract_docs=True,
        )
        self.assertEqual(blocked_breaking.risk_tier, 2)
        self.assertTrue(blocked_breaking.hard_block)
        self.assertIn(
            "bindings/wasm-universal/pkg.generated.mbti",
            blocked_breaking.contract_triggers,
        )
        self.assertIn("bindings/wasm-universal/abi.mbt", blocked_breaking.contract_triggers)

        # Opcode/frame edit in abi.mbt alone (no .mbti change) without docs -> Tier 1 + hard block
        blocked_abi = check_pr_governance.evaluate_governance(
            ["bindings/wasm-universal/abi.mbt"],
            total_loc_churn=10,
            strict_contract_docs=True,
        )
        self.assertEqual(blocked_abi.risk_tier, 1)
        self.assertTrue(blocked_abi.hard_block)
        self.assertIn("bindings/wasm-universal/abi.mbt", blocked_abi.contract_triggers)

        # Non-ABI implementation edit in bindings/wasm-universal/ -> Tier 1 + soft reminder
        impl_only = check_pr_governance.evaluate_governance(
            ["bindings/wasm-universal/bridge.mbt"],
            total_loc_churn=15,
            strict_contract_docs=True,
        )
        self.assertEqual(impl_only.risk_tier, 1)
        self.assertFalse(impl_only.hard_block)
        self.assertTrue(impl_only.soft_reminder)

        # WIT change without docs -> Tier 1 + hard block; with docs -> unblocked
        wit_blocked = check_pr_governance.evaluate_governance(
            ["wit/latticelog.wit"],
            total_loc_churn=8,
            strict_contract_docs=True,
        )
        self.assertEqual(wit_blocked.risk_tier, 1)
        self.assertTrue(wit_blocked.hard_block)
        self.assertIn("wit/latticelog.wit", wit_blocked.contract_triggers)

        wit_documented = check_pr_governance.evaluate_governance(
            ["wit/latticelog.wit", "bindings/js/README.md"],
            total_loc_churn=12,
            strict_contract_docs=True,
        )
        self.assertEqual(wit_documented.risk_tier, 1)
        self.assertFalse(wit_documented.hard_block)


if __name__ == "__main__":
    unittest.main()
