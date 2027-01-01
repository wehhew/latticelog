"""Validation & drift-guard tests for `editors/vscode/` static TextMate grammar."""

from __future__ import annotations

import json
from pathlib import Path
import re
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
VSCODE_DIR = REPO_ROOT / "editors" / "vscode"
BUILTINS_MBT = REPO_ROOT / "datalog" / "builtins.mbt"


def _extract_live_builtin_names() -> list[str]:
    src = BUILTINS_MBT.read_text(encoding="utf-8")
    m = re.search(
        r"fn all_builtin_fn_names\(\)\s*->\s*Array\[String\]\s*\{(.*?)\n\}",
        src,
        re.DOTALL,
    )
    if not m:
        raise AssertionError("could not locate `all_builtin_fn_names` in datalog/builtins.mbt")
    return re.findall(r'"([a-z0-9_]+)"', m.group(1))


def _collect_regexes(node: object, out: list[str]) -> None:
    if isinstance(node, dict):
        for key in ("match", "begin", "end"):
            if key in node and isinstance(node[key], str):
                out.append(node[key])
        for v in node.values():
            _collect_regexes(v, out)
    elif isinstance(node, list):
        for item in node:
            _collect_regexes(item, out)


class TestVSCodeTextMateGrammar(unittest.TestCase):
    def test_extension_json_manifests_valid_and_paths_exist(self) -> None:
        pkg = json.loads((VSCODE_DIR / "package.json").read_text(encoding="utf-8"))
        lang_cfg = json.loads((VSCODE_DIR / "language-configuration.json").read_text(encoding="utf-8"))
        grammar = json.loads(
            (VSCODE_DIR / "syntaxes" / "latticelog.tmLanguage.json").read_text(encoding="utf-8")
        )

        self.assertEqual(pkg["license"], "Apache-2.0")
        langs = pkg["contributes"]["languages"]
        self.assertEqual(langs[0]["id"], "latticelog")
        self.assertIn(".dl", langs[0]["extensions"])
        self.assertTrue((VSCODE_DIR / langs[0]["configuration"]).is_file())

        grammars = pkg["contributes"]["grammars"]
        self.assertEqual(grammars[0]["scopeName"], "source.latticelog")
        self.assertTrue((VSCODE_DIR / grammars[0]["path"]).is_file())
        self.assertEqual(grammar["scopeName"], "source.latticelog")

        # LatticeLog has no `{}` blocks or single-quoted string literals
        brackets = {tuple(pair) for pair in lang_cfg["brackets"]}
        self.assertNotIn(("{", "}"), brackets)
        self.assertIn(("(", ")"), brackets)
        self.assertIn(("[", "]"), brackets)

    def test_all_grammar_regexes_compile(self) -> None:
        grammar = json.loads(
            (VSCODE_DIR / "syntaxes" / "latticelog.tmLanguage.json").read_text(encoding="utf-8")
        )
        patterns: list[str] = []
        _collect_regexes(grammar, patterns)
        self.assertGreaterEqual(len(patterns), 20)
        for pat in patterns:
            re.compile(pat)

    def test_builtins_match_datalog_builtins_mbt_longest_first(self) -> None:
        live = _extract_live_builtin_names()
        self.assertEqual(len(live), 51)
        grammar = json.loads(
            (VSCODE_DIR / "syntaxes" / "latticelog.tmLanguage.json").read_text(encoding="utf-8")
        )
        pat = grammar["repository"]["builtins"]["patterns"][0]["match"]
        m = re.search(r"\(\?:([a-z0-9_|]+)\)", pat)
        self.assertIsNotNone(m)
        assert m is not None
        grammar_builtins = m.group(1).split("|")
        self.assertEqual(set(grammar_builtins), set(live))
        self.assertEqual(len(grammar_builtins), len(live))
        # Longest-first prevents shorter prefixes (`iv`, `flat`, `iv_lo`) shadowing longer names
        lengths = [len(x) for x in grammar_builtins]
        self.assertEqual(lengths, sorted(lengths, reverse=True))

    def test_keywords_types_lattices_aggs_and_edge_tokens(self) -> None:
        grammar = json.loads(
            (VSCODE_DIR / "syntaxes" / "latticelog.tmLanguage.json").read_text(encoding="utf-8")
        )
        repo = grammar["repository"]

        # Aggregation ops contextual & longest-first
        agg_pat = repo["aggregations"]["patterns"][0]["match"]
        agg_m = re.search(r"\((count_distinct\|[a-z_|]+)\)", agg_pat)
        self.assertIsNotNone(agg_m)
        assert agg_m is not None
        agg_ops = agg_m.group(1).split("|")
        self.assertEqual(
            set(agg_ops), {"count", "count_distinct", "sum", "min", "max", "collect_set"}
        )
        self.assertEqual([len(x) for x in agg_ops], sorted([len(x) for x in agg_ops], reverse=True))
        self.assertIsNotNone(re.search(agg_pat, "let n = agg count_distinct(x) over A(x)."))
        self.assertIsNone(re.search(agg_pat, "let count = 1"))

        # Statement dot after integer (`1.`) must NOT match float pattern
        float_pat = repo["numbers"]["patterns"][1]["match"]
        self.assertIsNone(re.fullmatch(float_pat, "1."))
        self.assertIsNotNone(re.fullmatch(float_pat, "1.5"))
        self.assertIsNotNone(re.fullmatch(float_pat, "1e10"))
        self.assertIsNotNone(re.fullmatch(float_pat, "2.5e-3"))

        # Standalone wildcard `_` matches `_` but not `foo_bar`
        wc_pat = repo["relations-and-identifiers"]["patterns"][0]["match"]
        self.assertIsNotNone(re.search(wc_pat, "Edge(x, _)"))
        self.assertIsNone(re.search(wc_pat, "Edge(foo_bar, x_1)"))

        # All 7 ColTypes and 7 built-in lattice tokens present
        lt_blob = json.dumps(repo["lattices-and-types"])
        for tok in (
            "Int",
            "Float",
            "Bool",
            "Str",
            "Set",
            "Interval",
            "Any",
            "Min",
            "Max",
            "Flat",
            "BoolOr",
            "BoolAnd",
            "SetUnion",
        ):
            self.assertIn(tok, lt_blob)

        # Constants: IntervalEmpty before Top, true/false
        const_blob = json.dumps(repo["constants"])
        for tok in ("true", "false", "Top", "IntervalEmpty"):
            self.assertIn(tok, const_blob)

        # Rule annotations: @rule("id") matches `@` and `rule`, does not match bare `rule(` or `@other(`
        self.assertIn("annotations", repo)
        ann_pat = repo["annotations"]["patterns"][0]["match"]
        m_ok = re.search(ann_pat, '@rule("sbom.cve.reachable")')
        self.assertIsNotNone(m_ok)
        assert m_ok is not None
        self.assertEqual(m_ok.group(1), "@")
        self.assertEqual(m_ok.group(2), "rule")
        self.assertIsNone(re.search(ann_pat, 'rule("not_annotated")'))
        self.assertIsNone(re.search(ann_pat, '@other("unsupported")'))


if __name__ == "__main__":
    unittest.main()
