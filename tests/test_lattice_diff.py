"""Unit tests for `scripts/lattice_diff.py` (offline pure-Python tests, zero Souffle required)."""

from __future__ import annotations

import copy
from pathlib import Path
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import scripts.lattice_diff as ld  # noqa: E402


class TestIntervalExactArithmetic(unittest.TestCase):
    def test_outward_saturation_64bit_boundaries(self) -> None:
        iv_min = ld.PyInterval.make(ld.INT64_MIN, ld.INT64_MIN)
        iv_max = ld.PyInterval.make(ld.INT64_MAX, ld.INT64_MAX)
        iv_neg1 = ld.PyInterval.make(-1, -1)
        iv_two = ld.PyInterval.make(2, 2)
        iv_neg2 = ld.PyInterval.make(-2, -2)
        iv_half = ld.PyInterval.make(1 << 62, 1 << 62)

        # INT64_MIN * -1 = +2^63 > INT64_MAX => outward [INT64_MAX, +inf]
        self.assertEqual(
            ld.iv_mul(iv_min, iv_neg1), ld.PyInterval.make(ld.INT64_MAX, None)
        )
        # INT64_MIN * 2 = -2^64 < INT64_MIN => outward [-inf, INT64_MIN]
        self.assertEqual(
            ld.iv_mul(iv_min, iv_two), ld.PyInterval.make(None, ld.INT64_MIN)
        )
        # INT64_MAX * 2 => outward [INT64_MAX, +inf]
        self.assertEqual(
            ld.iv_mul(iv_max, iv_two), ld.PyInterval.make(ld.INT64_MAX, None)
        )
        # Exact 2^62 * (-2) == INT64_MIN (must NOT overflow)
        self.assertEqual(
            ld.iv_mul(iv_half, iv_neg2), ld.PyInterval.make(ld.INT64_MIN, ld.INT64_MIN)
        )
        # Exact sqrt(2^63) boundary: 3037000499^2 fits, 3037000500^2 overflows
        fit = ld.PyInterval.make(3037000499, 3037000499)
        self.assertEqual(
            ld.iv_mul(fit, fit), ld.PyInterval.make(3037000499**2, 3037000499**2)
        )
        ovf = ld.PyInterval.make(3037000500, 3037000500)
        self.assertEqual(ld.iv_mul(ovf, ovf), ld.PyInterval.make(ld.INT64_MAX, None))

        # iv_add & iv_sub 64-bit saturation
        self.assertEqual(
            ld.iv_add(iv_max, ld.PyInterval.make(1, 1)),
            ld.PyInterval.make(ld.INT64_MAX, None),
        )
        self.assertEqual(
            ld.iv_add(iv_min, iv_neg1),
            ld.PyInterval.make(None, ld.INT64_MIN),
        )
        self.assertEqual(
            ld.iv_sub(ld.PyInterval.make(0, 0), iv_min),
            ld.PyInterval.make(ld.INT64_MAX, None),
        )

    def test_zero_inf_and_empty_absorption(self) -> None:
        z = ld.PyInterval.make(0, 0)
        self.assertEqual(ld.iv_mul(z, ld.IV_TOP), z)
        self.assertEqual(ld.iv_mul(ld.IV_TOP, z), z)
        self.assertEqual(ld.iv_mul(z, ld.PyInterval.make(None, -5)), z)
        self.assertEqual(ld.iv_mul(ld.PyInterval.make(5, None), z), z)
        self.assertEqual(ld.iv_mul(z, ld.IV_EMPTY), ld.IV_EMPTY)
        self.assertEqual(ld.iv_add(ld.IV_EMPTY, ld.IV_TOP), ld.IV_EMPTY)
        self.assertEqual(ld.iv_sub(ld.IV_TOP, ld.IV_EMPTY), ld.IV_EMPTY)
        self.assertEqual(ld.iv_meet(ld.IV_EMPTY, ld.IV_TOP), ld.IV_EMPTY)
        self.assertEqual(ld.iv_join(ld.IV_EMPTY, z), z)

    def test_widen_thresholds_and_narrow(self) -> None:
        ts = (-100, 0, 10, 50)
        a = ld.PyInterval.make(0, 2)
        b = ld.PyInterval.make(0, 3)
        self.assertEqual(
            ld.iv_widen_thresholds(a, b, ts), ld.PyInterval.make(0, 10)
        )
        # Exact threshold hit must NOT overshoot to next threshold
        self.assertEqual(
            ld.iv_widen_thresholds(ld.PyInterval.make(0, 5), ld.PyInterval.make(0, 10), ts),
            ld.PyInterval.make(0, 10),
        )
        # Past max threshold widens to +inf
        self.assertEqual(
            ld.iv_widen_thresholds(ld.PyInterval.make(0, 10), ld.PyInterval.make(0, 51), ts),
            ld.PyInterval.make(0, None),
        )
        # Negative direction widens down to largest threshold <= b.lo
        self.assertEqual(
            ld.iv_widen_thresholds(ld.PyInterval.make(-5, 0), ld.PyInterval.make(-6, 0), ts),
            ld.PyInterval.make(-100, 0),
        )
        # Narrowing contracts [0, +inf] against [0, 20] to [0, 20]
        self.assertEqual(
            ld.iv_narrow(ld.PyInterval.make(0, None), ld.PyInterval.make(0, 20)),
            ld.PyInterval.make(0, 20),
        )


class TestLatticeAlgebraAndCorpus(unittest.TestCase):
    def test_all_lattice_kinds_and_flat_mul_zero(self) -> None:
        self.assertEqual(ld.lattice_join("Min<Int>", 10, 3), 3)
        self.assertEqual(ld.lattice_join("Max<Int>", 10, 3), 10)
        self.assertEqual(ld.lattice_join("Min<Float>", -0.0, 1.5), 0.0)
        self.assertEqual(ld.lattice_join("Max<Float>", -2.5, -0.0), 0.0)
        self.assertIs(ld.lattice_join("BoolOr", False, True), True)
        self.assertIs(ld.lattice_join("BoolAnd", True, False), False)
        self.assertIs(ld.lattice_join("Flat<Int>", 1, 2), ld.TOP)
        self.assertEqual(ld.lattice_join("Flat<Int>", 5, 5), 5)
        self.assertEqual(ld._eval_call("flat_mul", [ld.TOP, 0]), 0)
        self.assertEqual(ld._eval_call("flat_mul", [0, ld.TOP]), 0)
        self.assertIs(ld._eval_call("flat_mul", [ld.TOP, 3]), ld.TOP)
        self.assertIs(ld._eval_call("flat_unwrap", [ld.TOP]), ld.SKIP)

        # Truncation toward zero matching MoonBit/Wasm
        self.assertEqual(ld.i64_div_trunc(-7, 2), -3)
        self.assertEqual(ld.i64_mod_trunc(-7, 2), -1)

    def test_kleene_3vl_truth_table(self) -> None:
        skip_expr = ld.CallExpr("parse_int", (ld.LitExpr("bad"),))
        cmp_skip = ld.BinExpr(">", skip_expr, ld.LitExpr(0))
        self.assertIs(
            ld.eval_expr_py(ld.BinExpr("||", cmp_skip, ld.LitExpr(True)), {}), True
        )
        self.assertIs(
            ld.eval_expr_py(ld.BinExpr("||", cmp_skip, ld.LitExpr(False)), {}), ld.SKIP
        )
        self.assertIs(
            ld.eval_expr_py(ld.BinExpr("&&", cmp_skip, ld.LitExpr(False)), {}), False
        )
        self.assertIs(
            ld.eval_expr_py(ld.BinExpr("&&", cmp_skip, ld.LitExpr(True)), {}), ld.SKIP
        )
        self.assertIs(ld.eval_expr_py(ld.UnaryExpr("!", cmp_skip), {}), ld.SKIP)

    def test_handcrafted_25_and_random_300_evaluate_cleanly(self) -> None:
        corpus = ld.build_handcrafted_corpus()
        self.assertEqual(len(corpus), 25)
        seen_lattices: set[str] = set()
        for prog in corpus:
            dsl = ld.emit_latticelog(prog)
            self.assertTrue(len(dsl) > 10)
            res = ld.eval_program_python(prog)
            self.assertIsInstance(res, ld.OracleResult)
            for d in prog.decls:
                if d.lat_col is not None:
                    seen_lattices.add(d.lat_col[1])
        self.assertEqual(
            seen_lattices,
            {
                "Min<Int>",
                "Max<Int>",
                "Min<Float>",
                "Max<Float>",
                "BoolOr",
                "BoolAnd",
                "Flat<Int>",
                "SetUnion",
                "Interval",
            },
        )
        # Verify 40 deterministic random programs across all 8 families
        families = set()
        for i in range(40):
            prog = ld.generate_random_program(20261220, i)
            families.add(prog.name.split("_", 1)[1])
            ld.emit_latticelog(prog)
            ld.eval_program_python(prog)
        self.assertEqual(len(families), 8)


class TestProofDagVerifierCatchesMutations(unittest.TestCase):
    def _sample_prog_and_oracle(self) -> tuple[ld.LatticeProgramIR, ld.OracleResult]:
        prog = ld.LatticeProgramIR(
            name="proof_unit",
            decls=(
                ld.Decl("Blk", (("k", "Str"),), is_output=False),
                ld.Decl("Score", (("k", "Str"),), ("v", "Min<Int>"), is_output=True),
                ld.Decl("Loop", (("k", "Str"),), ("r", "Interval"), is_output=True),
                ld.Decl("Safe", (("k", "Str"),), is_output=True),
            ),
            facts=(
                ld.Fact("Blk", ("x",)),
                ld.Fact("Score", ("a",), 10),
                ld.Fact("Score", ("a",), 4),
                ld.Fact("Loop", ("i",), ld.PyInterval.make(0, 0)),
            ),
            rules=(
                ld.Rule(
                    "Loop",
                    (ld.VarExpr("k"),),
                    ld.CallExpr(
                        "iv_add",
                        (
                            ld.CallExpr(
                                "iv_meet",
                                (ld.VarExpr("r"), ld.CallExpr("iv_le", (ld.LitExpr(5),))),
                            ),
                            ld.CallExpr("iv", (ld.LitExpr(1), ld.LitExpr(1))),
                        ),
                    ),
                    (ld.PosAtom("Loop", (ld.VarTerm("k"),), ld.VarTerm("r")),),
                ),
                ld.Rule(
                    "Safe",
                    (ld.VarExpr("k"),),
                    None,
                    (
                        ld.PosAtom("Score", (ld.VarTerm("k"),), ld.WildcardTerm()),
                        ld.NegAtom("Blk", (ld.VarTerm("k"),)),
                    ),
                ),
            ),
            widen_delay=1,
            widen_thresholds=(0, 10),
            narrow_iterations=2,
        )
        return prog, ld.eval_program_python(prog)

    def test_valid_and_corrupted_lattice_join_and_topo_order(self) -> None:
        prog, oracle = self._sample_prog_and_oracle()
        valid_dag = {
            "version": 1,
            "root": 2,
            "nodes": {
                "0": {"type": "EdbFact", "rel": "Score", "key": ["a"], "value": "10", "epoch": 1},
                "1": {"type": "EdbFact", "rel": "Score", "key": ["a"], "value": "4", "epoch": 1},
                "2": {"type": "LatticeJoin", "rel": "Score", "key": ["a"], "value": "4", "inputs": [0, 1]},
            },
        }
        kt = (("Str", "a"),)
        n, errs = ld.verify_proof_dag(valid_dag, "Score", kt, 4, prog, oracle)
        self.assertEqual((n, errs), (3, []))

        # Mutant 1: wrong LatticeJoin value (claims 5 instead of min(10, 4)=4)
        bad_join = copy.deepcopy(valid_dag)
        bad_join["nodes"]["2"]["value"] = "5"
        _, errs1 = ld.verify_proof_dag(bad_join, "Score", kt, 5, prog, oracle)
        self.assertTrue(any("LatticeJoin value mismatch" in e for e in errs1), errs1)

        # Mutant 2: ghost EdbFact not in active EDB
        bad_edb = copy.deepcopy(valid_dag)
        bad_edb["nodes"]["1"]["value"] = "3"
        bad_edb["nodes"]["2"]["value"] = "3"
        _, errs2 = ld.verify_proof_dag(bad_edb, "Score", kt, 3, prog, oracle)
        self.assertTrue(any("not in active EDB" in e for e in errs2), errs2)

        # Mutant 3: topological cycle/order violation (child >= parent)
        bad_topo = copy.deepcopy(valid_dag)
        bad_topo["nodes"]["2"]["inputs"] = [0, 2]
        _, errs3 = ld.verify_proof_dag(bad_topo, "Score", kt, 4, prog, oracle)
        self.assertTrue(any("topological order violation" in e for e in errs3), errs3)

    def test_widened_narrowed_and_negated_absence_violations_caught(self) -> None:
        prog, oracle = self._sample_prog_and_oracle()
        kt = (("Str", "i"),)
        valid_wn = {
            "version": 1,
            "root": 3,
            "nodes": {
                "0": {"type": "EdbFact", "rel": "Loop", "key": ["i"], "value": {"$interval": {"lo": "0", "hi": "0"}}, "epoch": 1},
                "1": {
                    "type": "RuleDerivation",
                    "rule_id": 0,
                    "rule_name": "r",
                    "head": {"rel": "Loop", "key": ["i"], "value": {"$interval": {"lo": "1", "hi": "1"}}},
                    "premises": [0],
                    "negations": [],
                    "aggregates": [],
                },
                "2": {
                    "type": "Widened",
                    "rel": "Loop",
                    "key": ["i"],
                    "prev_node": 0,
                    "trigger_node": 1,
                    "prev_value": {"$interval": {"lo": "0", "hi": "0"}},
                    "trigger_value": {"$interval": {"lo": "1", "hi": "1"}},
                    "joined_value": {"$interval": {"lo": "0", "hi": "1"}},
                    "widened_value": {"$interval": {"lo": "0", "hi": "10"}},
                    "upgrades_count": 2,
                    "threshold_k": 1,
                },
                "3": {
                    "type": "Narrowed",
                    "rel": "Loop",
                    "key": ["i"],
                    "prior_node": 2,
                    "rhs_node": 1,
                    "prior_value": {"$interval": {"lo": "0", "hi": "10"}},
                    "rhs_value": {"$interval": {"lo": "1", "hi": "1"}},
                    "narrowed_value": {"$interval": {"lo": "1", "hi": "1"}},
                    "step": 1,
                },
            },
        }
        _, errs_ok = ld.verify_proof_dag(
            valid_wn, "Loop", kt, ld.PyInterval.make(1, 1), prog, oracle
        )
        self.assertEqual(errs_ok, [])

        # Violate Widened extensiveness (widened == joined)
        bad_w = copy.deepcopy(valid_wn)
        bad_w["nodes"]["2"]["widened_value"] = {"$interval": {"lo": "0", "hi": "1"}}
        _, errs_w = ld.verify_proof_dag(
            bad_w, "Loop", kt, ld.PyInterval.make(1, 1), prog, oracle
        )
        self.assertTrue(any("extensiveness" in e for e in errs_w), errs_w)

        # Violate Narrowed sandwich law (narrowed strictly wider than prior)
        bad_n = copy.deepcopy(valid_wn)
        bad_n["nodes"]["3"]["narrowed_value"] = {"$interval": {"lo": "0", "hi": "12"}}
        _, errs_n = ld.verify_proof_dag(
            bad_n, "Loop", kt, ld.PyInterval.make(0, 12), prog, oracle
        )
        self.assertTrue(any("sandwich law" in e for e in errs_n), errs_n)

        # Violate NegatedAbsence (claim "x" is absent from Blk when Blk("x") exists!)
        bad_neg = {
            "version": 1,
            "root": 2,
            "nodes": {
                "0": {"type": "EdbFact", "rel": "Score", "key": ["a"], "value": "4", "epoch": 1},
                "1": {
                    "type": "NegatedAbsence",
                    "rel": "Blk",
                    "key_pattern": ["x"],
                    "stratum": 0,
                    "epoch": 1,
                    "reason": "absent_in_stratum",
                },
                "2": {
                    "type": "RuleDerivation",
                    "rule_id": 1,
                    "rule_name": "r",
                    "head": {"rel": "Safe", "key": ["a"]},
                    "premises": [0],
                    "negations": [1],
                    "aggregates": [],
                },
            },
        }
        _, errs_neg = ld.verify_proof_dag(bad_neg, "Safe", (("Str", "a"),), None, prog, oracle)
        self.assertTrue(any("absent_in_stratum" in e for e in errs_neg), errs_neg)

    def test_rule_derivation_head_agg_and_structural_forgeries_caught(self) -> None:
        prog, oracle = self._sample_prog_and_oracle()
        kt_i = (("Str", "i"),)
        valid_rd = {
            "version": 1,
            "root": 1,
            "nodes": {
                "0": {
                    "type": "EdbFact",
                    "rel": "Loop",
                    "key": ["i"],
                    "value": {"$interval": {"lo": "0", "hi": "0"}},
                    "epoch": 1,
                },
                "1": {
                    "type": "RuleDerivation",
                    "rule_id": 0,
                    "rule_name": "r",
                    "head": {
                        "rel": "Loop",
                        "key": ["i"],
                        "value": {"$interval": {"lo": "1", "hi": "1"}},
                    },
                    "premises": [0],
                    "negations": [],
                    "aggregates": [],
                },
            },
        }
        _, errs_base = ld.verify_proof_dag(
            valid_rd, "Loop", kt_i, ld.PyInterval.make(1, 1), prog, oracle
        )
        self.assertEqual(errs_base, [])

        # Forgery 1: tamper RuleDerivation head value ([1,1] -> [2,2])
        bad_head = copy.deepcopy(valid_rd)
        bad_head["nodes"]["1"]["head"]["value"] = {"$interval": {"lo": "2", "hi": "2"}}
        _, errs_h = ld.verify_proof_dag(
            bad_head, "Loop", kt_i, ld.PyInterval.make(2, 2), prog, oracle
        )
        self.assertTrue(any("head value mismatch" in e for e in errs_h), errs_h)

        # Forgery 2: out-of-range rule_id
        bad_rid = copy.deepcopy(valid_rd)
        bad_rid["nodes"]["1"]["rule_id"] = 99
        _, errs_rid = ld.verify_proof_dag(
            bad_rid, "Loop", kt_i, ld.PyInterval.make(1, 1), prog, oracle
        )
        self.assertTrue(any("rule_id out of range" in e for e in errs_rid), errs_rid)

        # Forgery 3: Widened prev_node points to a different (rel, key) tuple
        bad_w_key = {
            "version": 1,
            "root": 2,
            "nodes": {
                "0": {
                    "type": "EdbFact",
                    "rel": "Loop",
                    "key": ["other"],
                    "value": {"$interval": {"lo": "0", "hi": "0"}},
                    "epoch": 1,
                },
                "1": {
                    "type": "RuleDerivation",
                    "rule_id": 0,
                    "rule_name": "r",
                    "head": {
                        "rel": "Loop",
                        "key": ["i"],
                        "value": {"$interval": {"lo": "1", "hi": "1"}},
                    },
                    "premises": [0],
                    "negations": [],
                    "aggregates": [],
                },
                "2": {
                    "type": "Widened",
                    "rel": "Loop",
                    "key": ["i"],
                    "prev_node": 0,
                    "trigger_node": 1,
                    "prev_value": {"$interval": {"lo": "0", "hi": "0"}},
                    "trigger_value": {"$interval": {"lo": "1", "hi": "1"}},
                    "joined_value": {"$interval": {"lo": "0", "hi": "1"}},
                    "widened_value": {"$interval": {"lo": "0", "hi": "10"}},
                    "upgrades_count": 2,
                    "threshold_k": 1,
                },
            },
        }
        _, errs_wk = ld.verify_proof_dag(
            bad_w_key, "Loop", kt_i, ld.PyInterval.make(0, 10), prog, oracle
        )
        self.assertTrue(any("Widened prev_node #0 tuple" in e for e in errs_wk), errs_wk)

        # Forgery 4: AggSummary tampered matched_count & result caught by independent recomputation
        agg_prog = ld.LatticeProgramIR(
            name="agg_proof_unit",
            decls=(
                ld.Decl("Grp", (("g", "Str"),), is_output=False),
                ld.Decl("Item", (("g", "Str"), ("k", "Int"), ("v", "Int")), is_output=False),
                ld.Decl("Out", (("g", "Str"), ("s", "Int")), is_output=True),
            ),
            facts=(
                ld.Fact("Grp", ("g1",)),
                ld.Fact("Item", ("g1", 1, 10)),
                ld.Fact("Item", ("g1", 2, 15)),
            ),
            rules=(
                ld.Rule(
                    "Out",
                    (ld.VarExpr("g"), ld.VarExpr("s")),
                    None,
                    (
                        ld.PosAtom("Grp", (ld.VarTerm("g"),)),
                        ld.AggBind(
                            "s",
                            "sum",
                            "v0",
                            "Item",
                            (ld.VarTerm("g"), ld.VarTerm("k0"), ld.VarTerm("v0")),
                        ),
                    ),
                ),
            ),
        )
        agg_oracle = ld.eval_program_python(agg_prog)
        valid_agg_dag = {
            "version": 1,
            "root": 1,
            "nodes": {
                "0": {"type": "EdbFact", "rel": "Grp", "key": ["g1"], "epoch": 1},
                "1": {
                    "type": "RuleDerivation",
                    "rule_id": 0,
                    "rule_name": "r",
                    "head": {"rel": "Out", "key": ["g1", "25"]},
                    "premises": [0],
                    "negations": [],
                    "aggregates": [
                        {
                            "op": "sum",
                            "rel": "Item",
                            "group_key": ["g1"],
                            "matched_count": 2,
                            "result": "25",
                        }
                    ],
                },
            },
        }
        kt_out = (("Str", "g1"), ("Int", 25))
        _, errs_agg_ok = ld.verify_proof_dag(
            valid_agg_dag, "Out", kt_out, None, agg_prog, agg_oracle
        )
        self.assertEqual(errs_agg_ok, [])

        bad_agg_cnt = copy.deepcopy(valid_agg_dag)
        bad_agg_cnt["nodes"]["1"]["aggregates"][0]["matched_count"] = 99
        _, errs_ac = ld.verify_proof_dag(
            bad_agg_cnt, "Out", kt_out, None, agg_prog, agg_oracle
        )
        self.assertTrue(any("matched_count=99 != recomputed=2" in e for e in errs_ac), errs_ac)

        bad_agg_res = copy.deepcopy(valid_agg_dag)
        bad_agg_res["nodes"]["1"]["aggregates"][0]["result"] = "999"
        _, errs_ar = ld.verify_proof_dag(
            bad_agg_res, "Out", kt_out, None, agg_prog, agg_oracle
        )
        self.assertTrue(any("agg result=999 != recomputed=25" in e for e in errs_ar), errs_ar)

        # Forgery 5: NegatedAbsence wrong key_pattern arity & malformed JSON fail cleanly without crashing
        bad_kpat = {
            "version": 1,
            "root": 0,
            "nodes": {
                "0": {
                    "type": "NegatedAbsence",
                    "rel": "Blk",
                    "key_pattern": [],
                    "stratum": 0,
                    "epoch": 1,
                    "reason": "bottom_value",
                },
            },
        }
        _, errs_kp = ld.verify_proof_dag(bad_kpat, "Safe", (("Str", "a"),), None, prog, oracle)
        self.assertTrue(any("arity mismatch" in e for e in errs_kp), errs_kp)

        bad_json_val = {
            "version": 1,
            "root": 0,
            "nodes": {
                "0": {
                    "type": "EdbFact",
                    "rel": "Loop",
                    "key": ["i"],
                    "value": {"$interval": 12345},
                    "epoch": 1,
                },
            },
        }
        _, errs_mal = ld.verify_proof_dag(
            bad_json_val, "Loop", kt_i, ld.PyInterval.make(0, 0), prog, oracle
        )
        self.assertTrue(any("failed to decode tuple" in e for e in errs_mal), errs_mal)

    def test_int128_agg_sum_intermediate_overflow_cancel_oracle_and_proof_dag(
        self,
    ) -> None:
        prog = ld.LatticeProgramIR(
            name="int128_agg_sum_cancel",
            decls=(
                ld.Decl("Grp", (("g", "Str"),), is_output=False),
                ld.Decl("Big", (("g", "Str"), ("k", "Int"), ("v", "Int")), is_output=False),
                ld.Decl("ExactSum", (("g", "Str"), ("s", "Int")), is_output=True),
            ),
            facts=(
                ld.Fact("Grp", ("minmax4",)),
                ld.Fact("Grp", ("max_cancel",)),
                ld.Fact("Big", ("minmax4", 1, ld.INT64_MIN)),
                ld.Fact("Big", ("minmax4", 2, ld.INT64_MIN)),
                ld.Fact("Big", ("minmax4", 3, ld.INT64_MAX)),
                ld.Fact("Big", ("minmax4", 4, ld.INT64_MAX)),
                ld.Fact("Big", ("max_cancel", 1, ld.INT64_MAX)),
                ld.Fact("Big", ("max_cancel", 2, 1)),
                ld.Fact("Big", ("max_cancel", 3, -1)),
            ),
            rules=(
                ld.Rule(
                    "ExactSum",
                    (ld.VarExpr("g"), ld.VarExpr("s")),
                    None,
                    (
                        ld.PosAtom("Grp", (ld.VarTerm("g"),)),
                        ld.AggBind(
                            "s",
                            "sum",
                            "v0",
                            "Big",
                            (ld.VarTerm("g"), ld.VarTerm("k0"), ld.VarTerm("v0")),
                        ),
                    ),
                ),
            ),
        )
        oracle = ld.eval_program_python(prog)
        self.assertEqual(
            set(oracle.tables["ExactSum"].keys()),
            {
                (("Str", "minmax4"), ("Int", -2)),
                (("Str", "max_cancel"), ("Int", ld.INT64_MAX)),
            },
        )
        for grp_name, expected_cnt, expected_sum in (
            ("minmax4", 4, -2),
            ("max_cancel", 3, ld.INT64_MAX),
        ):
            dag = {
                "version": 1,
                "root": 1,
                "nodes": {
                    "0": {"type": "EdbFact", "rel": "Grp", "key": [grp_name], "epoch": 1},
                    "1": {
                        "type": "RuleDerivation",
                        "rule_id": 0,
                        "rule_name": "r",
                        "head": {"rel": "ExactSum", "key": [grp_name, str(expected_sum)]},
                        "premises": [0],
                        "negations": [],
                        "aggregates": [
                            {
                                "op": "sum",
                                "rel": "Big",
                                "group_key": [grp_name],
                                "matched_count": expected_cnt,
                                "result": str(expected_sum),
                            }
                        ],
                    },
                },
            }
            _, errs = ld.verify_proof_dag(
                dag,
                "ExactSum",
                (("Str", grp_name), ("Int", expected_sum)),
                None,
                prog,
                oracle,
            )
            self.assertEqual(errs, [], f"unexpected errors for {grp_name}: {errs}")


if __name__ == "__main__":
    unittest.main()
