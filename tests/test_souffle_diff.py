"""Unit tests for `scripts/souffle_diff.py` (offline, zero Souffle binary required)."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import scripts.souffle_diff as sd  # noqa: E402


class TestSouffleDiffIRAndEmitters(unittest.TestCase):
    def test_handcrafted_corpus_validates_and_emits_both_dialects(self) -> None:
        corpus = sd.build_handcrafted_corpus()
        self.assertEqual(len(corpus), 10)
        for prog in corpus:
            sd.validate_ir(prog)
            ll = sd.emit_latticelog(prog)
            sf = sd.emit_souffle(prog)
            self.assertIn("rel ", ll)
            self.assertIn(".decl ", sf)
            self.assertIn(".output ", sf)
            self.assertNotIn("ord(", sf)

    def test_random_generator_100_rounds_validate_and_cover_all_families(self) -> None:
        names = set()
        for i in range(100):
            prog = sd.generate_random_program(20261218, i)
            sd.validate_ir(prog)
            names.add(prog.name.split("_", 1)[1])
            ll = sd.emit_latticelog(prog)
            sf = sd.emit_souffle(prog)
            self.assertTrue(len(ll) > 20 and len(sf) > 20)
        self.assertEqual(len(names), 6)

    def test_count_distinct_emits_aux_helper_in_souffle(self) -> None:
        h06 = [p for p in sd.build_handcrafted_corpus() if p.name == "H06_agg_empty_groups"][0]
        ll = sd.emit_latticelog(h06)
        sf = sd.emit_souffle(h06)
        self.assertIn("agg count_distinct(av0) over Item", ll)
        self.assertIn(".decl Aux_0(", sf)
        self.assertIn("Aux_0(g, av0) :- Item(g, l2, av0).", sf)
        self.assertIn("cd = count : { Aux_0(g, l_aux_0) }", sf)
        self.assertNotIn(".output Aux_0", sf)

    def test_ir_rejects_wildcard_inside_aggregate(self) -> None:
        bad = sd.ProgramIR(
            name="bad_wc",
            decls=(
                sd.RelDecl("G", (("g", "Int"),)),
                sd.RelDecl("I", (("g", "Int"), ("k", "Int"), ("v", "Int"))),
                sd.RelDecl("O", (("g", "Int"), ("s", "Int"))),
            ),
            facts=(),
            rules=(
                sd.Rule(
                    "O",
                    (sd.VarExpr("g"), sd.VarExpr("s")),
                    (
                        sd.PosAtom("G", (sd.VarTerm("g"),)),
                        sd.AggBind(
                            "s",
                            "sum",
                            "v",
                            "I",
                            (sd.VarTerm("g"), sd.WildcardTerm(), sd.VarTerm("v")),
                        ),
                    ),
                ),
            ),
        )
        with self.assertRaisesRegex(ValueError, "P0-A1"):
            sd.validate_ir(bad)

    def test_ir_rejects_outer_bound_agg_target_var(self) -> None:
        bad = sd.ProgramIR(
            name="bad_target",
            decls=(
                sd.RelDecl("G", (("x", "Int"),)),
                sd.RelDecl("E", (("x", "Int"), ("y", "Int"))),
                sd.RelDecl("O", (("x", "Int"), ("s", "Int"))),
            ),
            facts=(),
            rules=(
                sd.Rule(
                    "O",
                    (sd.VarExpr("x"), sd.VarExpr("s")),
                    (
                        sd.PosAtom("G", (sd.VarTerm("x"),)),
                        sd.AggBind("s", "sum", "x", "E", (sd.VarTerm("x"), sd.VarTerm("l0"))),
                    ),
                ),
            ),
        )
        with self.assertRaisesRegex(ValueError, "P0-A2"):
            sd.validate_ir(bad)

    def test_ir_rejects_ordered_string_comparison_and_float_col(self) -> None:
        bad_str = sd.ProgramIR(
            name="bad_str_cmp",
            decls=(sd.RelDecl("A", (("s", "Str"),)), sd.RelDecl("B", (("s", "Str"),))),
            facts=(),
            rules=(
                sd.Rule(
                    "B",
                    (sd.VarExpr("s"),),
                    (
                        sd.PosAtom("A", (sd.VarTerm("s"),)),
                        sd.CmpFilter("<", sd.VarExpr("s"), sd.StrExpr("m")),
                    ),
                ),
            ),
        )
        with self.assertRaisesRegex(ValueError, "Rule 2"):
            sd.validate_ir(bad_str)

        bad_flt = sd.ProgramIR(
            name="bad_flt",
            decls=(sd.RelDecl("F", (("x", "Float"),)),),
            facts=(),
            rules=(),
        )
        with self.assertRaisesRegex(ValueError, "Rule 4"):
            sd.validate_ir(bad_flt)

    def test_ir_rejects_recursive_arithmetic_and_neg_cycle(self) -> None:
        bad_rec_arith = sd.ProgramIR(
            name="bad_rec",
            decls=(sd.RelDecl("R", (("x", "Int"),)),),
            facts=(sd.Fact("R", (1,)),),
            rules=(
                sd.Rule(
                    "R",
                    (sd.BinExpr("+", sd.VarExpr("x"), sd.IntExpr(1)),),
                    (sd.PosAtom("R", (sd.VarTerm("x"),)),),
                ),
            ),
        )
        with self.assertRaisesRegex(ValueError, "P0-A4"):
            sd.validate_ir(bad_rec_arith)

        bad_neg_cycle = sd.ProgramIR(
            name="bad_neg_cycle",
            decls=(sd.RelDecl("A", (("x", "Int"),)), sd.RelDecl("B", (("x", "Int"),))),
            facts=(),
            rules=(
                sd.Rule(
                    "A",
                    (sd.VarExpr("x"),),
                    (sd.PosAtom("B", (sd.VarTerm("x"),)), sd.NegAtom("A", (sd.VarTerm("x"),))),
                ),
            ),
        )
        with self.assertRaisesRegex(ValueError, "Rule 5"):
            sd.validate_ir(bad_neg_cycle)


class TestSouffleTSVAndComparator(unittest.TestCase):
    def test_parse_souffle_tsv_nullary_empty_str_and_64bit(self) -> None:
        self.assertEqual(sd.parse_souffle_tsv("", ()), set())
        self.assertEqual(sd.parse_souffle_tsv("()\n", ()), {()})
        with self.assertRaises(ValueError):
            sd.parse_souffle_tsv("bad\n", ())

        # Single empty string row preserved (splitlines without .strip())
        self.assertEqual(sd.parse_souffle_tsv("\n", (("s", "Str"),)), {("",)})
        self.assertEqual(
            sd.parse_souffle_tsv("\t9007199254740995\na\t-3000000000\n", (("s", "Str"), ("n", "Int"))),
            {("", 9_007_199_254_740_995), ("a", -3_000_000_000)},
        )

    def test_compare_table_sets_catches_wrong_missing_extra_rows_and_missing_table(self) -> None:
        decls = [sd.RelDecl("Out", (("k", "Str"), ("v", "Int")))]
        base = {"Out": {("a", 1), ("b", 2)}}

        # Exact match
        self.assertEqual(sd.compare_table_sets(decls, base, {"Out": {("a", 1), ("b", 2)}}), [])

        # Wrong row
        wrong = sd.compare_table_sets(decls, base, {"Out": {("a", 1), ("b", 999)}})
        self.assertEqual(len(wrong), 1)
        self.assertEqual(wrong[0]["reason"], "row_mismatch")
        self.assertEqual(wrong[0]["only_in_latticelog"], [["b", 2]])
        self.assertEqual(wrong[0]["only_in_souffle"], [["b", 999]])

        # Missing row in Souffle (extra in latticelog)
        missing = sd.compare_table_sets(decls, base, {"Out": {("a", 1)}})
        self.assertEqual(len(missing), 1)
        self.assertEqual(missing[0]["only_in_latticelog"], [["b", 2]])
        self.assertEqual(missing[0]["only_in_souffle"], [])

        # Extra row in Souffle (missing in latticelog)
        extra = sd.compare_table_sets(decls, base, {"Out": {("a", 1), ("b", 2), ("c", 3)}})
        self.assertEqual(len(extra), 1)
        self.assertEqual(extra[0]["only_in_latticelog"], [])
        self.assertEqual(extra[0]["only_in_souffle"], [["c", 3]])

        # Missing table
        no_tbl = sd.compare_table_sets(decls, base, {})
        self.assertEqual(len(no_tbl), 1)
        self.assertEqual(no_tbl[0]["reason"], "missing_table")


if __name__ == "__main__":
    unittest.main()
