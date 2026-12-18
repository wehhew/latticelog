#!/usr/bin/env python3
"""External 64-bit Souffle vs `wehhew/latticelog` cross-engine differential harness.

Strictly emits BOTH `latticelog` DSL text and Souffle 2.5 `.dl` text in parallel
from an abstract Python IR (never parsing through `datalog/parser.mbt`), enforcing
all 6 Issue #24 zero-false-positive alignment rules and all Souffle 2.5 C++ semantics
guardrails:
  1. Runtime dual-threshold 64-bit Souffle probe (> 2^31 and > 2^53) + overflow-free arithmetic
  2. No `ord()` and no ordered string comparisons (`<`/`<=`/`>`/`>=`) — only `=`/`!=`
  3. Non-empty outer positive atom(s) binding group keys for every aggregate
  4. No `Float` columns in cross-engine `sum` (IR restricted to `{Int, Str}`)
  5. Strictly non-recursive stratified aggregates with outer-bound head variables;
     distinct local named variables inside aggregate bodies (no `_` projection trap);
     aggregate target variable strictly disjoint from outer group keys
  6. Guaranteed non-zero divisors for `/` and `%` by construction (literal or lower-stratum filter)

Zero external Python dependencies (Python 3 stdlib only).
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import json
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_RUNNER = REPO_ROOT / "scripts" / "run_latticelog_eval.mjs"
DEFAULT_MODULE = (
    REPO_ROOT
    / "tools"
    / "souffle_diff"
    / "_build"
    / "js"
    / "debug"
    / "build"
    / "wehhew"
    / "souffle_diff"
    / "souffle_diff.js"
)

SAFE_STR_RE = re.compile(r"^[a-zA-Z0-9_-]{0,12}$")
VALID_AGG_OPS = frozenset({"count", "count_distinct", "sum", "min", "max"})
VALID_CMP_OPS = frozenset({"==", "!=", "<", "<=", ">", ">="})
VALID_BIN_OPS = frozenset({"+", "-", "*", "/", "%"})


# =============================================================================
# Abstract IR (Engine-Independent)
# =============================================================================


@dataclass(frozen=True)
class VarTerm:
    name: str


@dataclass(frozen=True)
class WildcardTerm:
    pass


@dataclass(frozen=True)
class IntTerm:
    value: int


@dataclass(frozen=True)
class StrTerm:
    value: str


Term = VarTerm | WildcardTerm | IntTerm | StrTerm


@dataclass(frozen=True)
class VarExpr:
    name: str


@dataclass(frozen=True)
class IntExpr:
    value: int


@dataclass(frozen=True)
class StrExpr:
    value: str


@dataclass(frozen=True)
class NegExpr:
    inner: Expr


@dataclass(frozen=True)
class BinExpr:
    op: str
    left: Expr
    right: Expr


Expr = VarExpr | IntExpr | StrExpr | NegExpr | BinExpr


@dataclass(frozen=True)
class PosAtom:
    rel: str
    args: tuple[Term, ...]


@dataclass(frozen=True)
class NegAtom:
    rel: str
    args: tuple[Term, ...]


@dataclass(frozen=True)
class CmpFilter:
    op: str
    left: Expr
    right: Expr


@dataclass(frozen=True)
class LetBind:
    target: str
    expr: Expr


@dataclass(frozen=True)
class AggBind:
    target: str
    op: str
    col: str | None
    rel: str
    args: tuple[Term, ...]


BodyItem = PosAtom | NegAtom | CmpFilter | LetBind | AggBind


@dataclass(frozen=True)
class RelDecl:
    name: str
    cols: tuple[tuple[str, str], ...]
    is_output: bool = True


@dataclass(frozen=True)
class Fact:
    rel: str
    args: tuple[int | str, ...]


@dataclass(frozen=True)
class Rule:
    head_rel: str
    head_args: tuple[Expr, ...]
    body: tuple[BodyItem, ...]


@dataclass(frozen=True)
class ProgramIR:
    name: str
    decls: tuple[RelDecl, ...]
    facts: tuple[Fact, ...]
    rules: tuple[Rule, ...]

    def output_decls(self) -> list[RelDecl]:
        return [d for d in self.decls if d.is_output]


# =============================================================================
# IR Validation (Enforces All 6 Alignment Rules & Souffle 2.5 P0 Invariants)
# =============================================================================


def _expr_vars(e: Expr, out: set[str]) -> None:
    if isinstance(e, VarExpr):
        out.add(e.name)
    elif isinstance(e, NegExpr):
        _expr_vars(e.inner, out)
    elif isinstance(e, BinExpr):
        _expr_vars(e.left, out)
        _expr_vars(e.right, out)


def _expr_type(e: Expr, var_types: dict[str, str]) -> str:
    if isinstance(e, IntExpr):
        return "Int"
    if isinstance(e, StrExpr):
        return "Str"
    if isinstance(e, VarExpr):
        if e.name not in var_types:
            raise ValueError(f"unbound variable `{e.name}` in expression")
        return var_types[e.name]
    if isinstance(e, NegExpr):
        t = _expr_type(e.inner, var_types)
        if t != "Int":
            raise ValueError(f"unary `-` requires Int, got {t}")
        return "Int"
    if isinstance(e, BinExpr):
        if e.op not in VALID_BIN_OPS:
            raise ValueError(f"invalid binary op `{e.op}`")
        lt = _expr_type(e.left, var_types)
        rt = _expr_type(e.right, var_types)
        if lt != "Int" or rt != "Int":
            raise ValueError(f"arithmetic `{e.op}` requires (Int, Int), got ({lt}, {rt})")
        return "Int"
    raise ValueError(f"unknown Expr: {e!r}")


def _expr_has_arith(e: Expr) -> bool:
    return isinstance(e, (NegExpr, BinExpr))


def _compute_sccs(nodes: list[str], edges: dict[str, list[tuple[str, bool]]]) -> tuple[dict[str, int], list[list[str]]]:
    """Tarjan SCC; returns (node -> scc_id, scc_members)."""
    index = 0
    indices: dict[str, int] = {}
    lowlink: dict[str, int] = {}
    on_stack: set[str] = set()
    stack: list[str] = []
    sccs: list[list[str]] = []

    def strongconnect(v: str) -> None:
        nonlocal index
        indices[v] = index
        lowlink[v] = index
        index += 1
        stack.append(v)
        on_stack.add(v)
        for w, _ in edges.get(v, []):
            if w not in indices:
                strongconnect(w)
                lowlink[v] = min(lowlink[v], lowlink[w])
            elif w in on_stack:
                lowlink[v] = min(lowlink[v], indices[w])
        if lowlink[v] == indices[v]:
            comp: list[str] = []
            while True:
                w = stack.pop()
                on_stack.remove(w)
                comp.append(w)
                if w == v:
                    break
            sccs.append(comp)

    for n in nodes:
        if n not in indices:
            strongconnect(n)

    node_scc: dict[str, int] = {}
    for sid, comp in enumerate(sccs):
        for n in comp:
            node_scc[n] = sid
    return node_scc, sccs


def validate_ir(prog: ProgramIR) -> None:
    """Validate that `prog` obeys all 6 alignment rules and Souffle 2.5 invariants."""
    decls: dict[str, RelDecl] = {}
    for d in prog.decls:
        if d.name in decls:
            raise ValueError(f"duplicate relation `{d.name}`")
        for cname, cty in d.cols:
            if cty not in ("Int", "Str"):
                raise ValueError(f"Rule 4: unsupported col type `{cty}` in `{d.name}.{cname}`")
        decls[d.name] = d

    for f in prog.facts:
        if f.rel not in decls:
            raise ValueError(f"undeclared fact relation `{f.rel}`")
        d = decls[f.rel]
        if len(f.args) != len(d.cols):
            raise ValueError(f"fact arity mismatch for `{f.rel}`")
        for arg, (_, cty) in zip(f.args, d.cols):
            if cty == "Int":
                if not isinstance(arg, int) or isinstance(arg, bool):
                    raise ValueError(f"expected Int fact arg in `{f.rel}`")
            else:
                if not isinstance(arg, str) or not SAFE_STR_RE.match(arg):
                    raise ValueError(f"unsafe Str fact `{arg!r}` in `{f.rel}`")

    edges: dict[str, list[tuple[str, bool]]] = {n: [] for n in decls}

    for r in prog.rules:
        if r.head_rel not in decls:
            raise ValueError(f"undeclared head relation `{r.head_rel}`")
        hdecl = decls[r.head_rel]
        if len(r.head_args) != len(hdecl.cols):
            raise ValueError(f"head arity mismatch for `{r.head_rel}`")

        var_types: dict[str, str] = {}
        has_outer_pos = False
        for item in r.body:
            if isinstance(item, PosAtom):
                has_outer_pos = True
                if item.rel not in decls:
                    raise ValueError(f"undeclared PosAtom `{item.rel}`")
                ad = decls[item.rel]
                if len(item.args) != len(ad.cols):
                    raise ValueError(f"PosAtom arity mismatch for `{item.rel}`")
                edges[r.head_rel].append((item.rel, False))
                for t, (_, cty) in zip(item.args, ad.cols):
                    if isinstance(t, VarTerm):
                        if t.name in var_types and var_types[t.name] != cty:
                            raise ValueError(f"conflicting types for `{t.name}`")
                        var_types[t.name] = cty
                    elif isinstance(t, IntTerm) and cty != "Int":
                        raise ValueError("IntTerm in non-Int column")
                    elif isinstance(t, StrTerm):
                        if cty != "Str" or not SAFE_STR_RE.match(t.value):
                            raise ValueError(f"invalid StrTerm `{t.value!r}`")

        for item in r.body:
            if isinstance(item, LetBind):
                if item.target in var_types:
                    raise ValueError(f"LetBind target `{item.target}` shadows existing var")
                var_types[item.target] = _expr_type(item.expr, var_types)
            elif isinstance(item, AggBind):
                if not has_outer_pos:
                    raise ValueError("Rule 3: aggregate must have non-empty outer PosAtom(s)")
                if item.op not in VALID_AGG_OPS:
                    raise ValueError(f"unsupported AggOp `{item.op}`")
                if item.target in var_types:
                    raise ValueError(f"AggBind target `{item.target}` shadows outer var")
                if item.rel not in decls:
                    raise ValueError(f"undeclared AggBind rel `{item.rel}`")
                ad = decls[item.rel]
                if len(item.args) != len(ad.cols):
                    raise ValueError(f"AggBind arity mismatch for `{item.rel}`")
                edges[r.head_rel].append((item.rel, True))
                inner_types: dict[str, str] = {}
                for t, (_, cty) in zip(item.args, ad.cols):
                    if isinstance(t, WildcardTerm):
                        raise ValueError("P0-A1: wildcard `_` forbidden inside AggBind body")
                    if isinstance(t, VarTerm):
                        if t.name in var_types and var_types[t.name] != cty:
                            raise ValueError(f"Agg group var `{t.name}` type mismatch")
                        if t.name in inner_types and inner_types[t.name] != cty:
                            raise ValueError(f"Agg inner var `{t.name}` type mismatch")
                        inner_types[t.name] = cty
                    elif isinstance(t, IntTerm) and cty != "Int":
                        raise ValueError("IntTerm in non-Int Agg col")
                    elif isinstance(t, StrTerm):
                        if cty != "Str" or not SAFE_STR_RE.match(t.value):
                            raise ValueError("invalid StrTerm in Agg col")
                if item.op == "count":
                    if item.col is not None:
                        raise ValueError("count takes no col")
                else:
                    if item.col is None or item.col not in inner_types:
                        raise ValueError(f"agg {item.op} col `{item.col}` missing in body")
                    if item.col in var_types:
                        raise ValueError(f"P0-A2: agg target col `{item.col}` must not be outer-bound")
                    if item.op in ("sum", "min", "max") and inner_types[item.col] != "Int":
                        raise ValueError(f"Rule 2/4: agg {item.op} requires Int column")
                var_types[item.target] = "Int"

        for item in r.body:
            if isinstance(item, NegAtom):
                if item.rel not in decls:
                    raise ValueError(f"undeclared NegAtom `{item.rel}`")
                ad = decls[item.rel]
                if len(item.args) != len(ad.cols):
                    raise ValueError(f"NegAtom arity mismatch for `{item.rel}`")
                edges[r.head_rel].append((item.rel, True))
                for t, (_, cty) in zip(item.args, ad.cols):
                    if isinstance(t, VarTerm):
                        if t.name not in var_types:
                            raise ValueError(f"unbound NegAtom var `{t.name}`")
                        if var_types[t.name] != cty:
                            raise ValueError(f"NegAtom var `{t.name}` type mismatch")
            elif isinstance(item, CmpFilter):
                if item.op not in VALID_CMP_OPS:
                    raise ValueError(f"invalid CmpFilter op `{item.op}`")
                lt = _expr_type(item.left, var_types)
                rt = _expr_type(item.right, var_types)
                if lt != rt:
                    raise ValueError(f"CmpFilter type mismatch: {lt} vs {rt}")
                if lt == "Str" and item.op not in ("==", "!="):
                    raise ValueError(f"Rule 2: ordered Str comparison `{item.op}` forbidden")

        for he, (_, cty) in zip(r.head_args, hdecl.cols):
            if _expr_type(he, var_types) != cty:
                raise ValueError(f"head arg type mismatch in `{r.head_rel}`")

    node_scc, sccs = _compute_sccs(list(decls.keys()), edges)
    for u, outs in edges.items():
        for v, is_strict in outs:
            if is_strict and node_scc[u] == node_scc[v]:
                raise ValueError(f"Rule 5: stratification cycle through strict edge `{u}` -> `{v}`")

    # P0-A4: Forbid value-inventing arithmetic inside any recursive SCC
    for r in prog.rules:
        hscc = node_scc[r.head_rel]
        is_rec_scc = len(sccs[hscc]) > 1 or any(
            v == r.head_rel for v, _ in edges[r.head_rel]
        )
        if is_rec_scc:
            for item in r.body:
                if isinstance(item, LetBind) and _expr_has_arith(item.expr):
                    raise ValueError(f"P0-A4: arithmetic LetBind in recursive SCC `{r.head_rel}`")
            for he in r.head_args:
                if _expr_has_arith(he):
                    raise ValueError(f"P0-A4: arithmetic head expr in recursive SCC `{r.head_rel}`")


# =============================================================================
# Parallel Direct Dual-Text Emitters (`latticelog` DSL + Souffle 2.5 `.dl`)
# =============================================================================


def _emit_str_lit(s: str) -> str:
    return f'"{s}"'


def _emit_term(t: Term) -> str:
    if isinstance(t, VarTerm):
        return t.name
    if isinstance(t, WildcardTerm):
        return "_"
    if isinstance(t, IntTerm):
        return str(t.value)
    if isinstance(t, StrTerm):
        return _emit_str_lit(t.value)
    raise ValueError(f"unknown term {t!r}")


def _emit_expr(e: Expr) -> str:
    if isinstance(e, VarExpr):
        return e.name
    if isinstance(e, IntExpr):
        return str(e.value)
    if isinstance(e, StrExpr):
        return _emit_str_lit(e.value)
    if isinstance(e, NegExpr):
        return f"(-({_emit_expr(e.inner)}))"
    if isinstance(e, BinExpr):
        return f"({_emit_expr(e.left)} {e.op} {_emit_expr(e.right)})"
    raise ValueError(f"unknown expr {e!r}")


def emit_latticelog(prog: ProgramIR) -> str:
    """Emit valid `wehhew/latticelog` DSL directly from `ProgramIR`."""
    lines: list[str] = [f"// {prog.name}"]
    for d in prog.decls:
        cols_s = ", ".join(f"{cn}: {ct}" for cn, ct in d.cols)
        lines.append(f"rel {d.name}({cols_s}).")
    for f in prog.facts:
        args_s = ", ".join(
            str(a) if isinstance(a, int) else _emit_str_lit(a) for a in f.args
        )
        lines.append(f"{f.rel}({args_s}).")
    for r in prog.rules:
        head_s = f"{r.head_rel}({', '.join(_emit_expr(e) for e in r.head_args)})"
        body_parts: list[str] = []
        for item in r.body:
            if isinstance(item, PosAtom):
                body_parts.append(f"{item.rel}({', '.join(_emit_term(t) for t in item.args)})")
            elif isinstance(item, NegAtom):
                body_parts.append(f"not {item.rel}({', '.join(_emit_term(t) for t in item.args)})")
            elif isinstance(item, CmpFilter):
                body_parts.append(f"{_emit_expr(item.left)} {item.op} {_emit_expr(item.right)}")
            elif isinstance(item, LetBind):
                body_parts.append(f"let {item.target} = {_emit_expr(item.expr)}")
            elif isinstance(item, AggBind):
                atom_s = f"{item.rel}({', '.join(_emit_term(t) for t in item.args)})"
                if item.op == "count":
                    body_parts.append(f"let {item.target} = agg count() over {atom_s}")
                else:
                    body_parts.append(
                        f"let {item.target} = agg {item.op}({item.col}) over {atom_s}"
                    )
        lines.append(f"{head_s} :- {', '.join(body_parts)}.")
    return "\n".join(lines) + "\n"


def emit_souffle(prog: ProgramIR) -> str:
    """Emit valid Souffle 2.5 `.dl` directly from `ProgramIR` (0 shared parser code)."""
    decl_map = {d.name: d for d in prog.decls}
    type_map = {"Int": "number", "Str": "symbol"}

    lines: list[str] = [f"// {prog.name}"]
    for d in prog.decls:
        cols_s = ", ".join(f"{cn}: {type_map[ct]}" for cn, ct in d.cols)
        lines.append(f".decl {d.name}({cols_s})")
        if d.is_output:
            lines.append(
                f'.output {d.name}(IO=file, filename="{d.name}.tsv", delimiter="\\t")'
            )

    for f in prog.facts:
        args_s = ", ".join(
            str(a) if isinstance(a, int) else _emit_str_lit(a) for a in f.args
        )
        lines.append(f"{f.rel}({args_s}).")

    aux_counter = 0
    aux_lines: list[str] = []
    rule_lines: list[str] = []

    for r in prog.rules:
        outer_types: dict[str, str] = {}
        for item in r.body:
            if isinstance(item, PosAtom):
                ad = decl_map[item.rel]
                for t, (_, ct) in zip(item.args, ad.cols):
                    if isinstance(t, VarTerm):
                        outer_types[t.name] = ct
        for item in r.body:
            if isinstance(item, LetBind):
                outer_types[item.target] = _expr_type(item.expr, outer_types)
            elif isinstance(item, AggBind):
                outer_types[item.target] = "Int"

        head_s = f"{r.head_rel}({', '.join(_emit_expr(e) for e in r.head_args)})"
        body_parts: list[str] = []
        for item in r.body:
            if isinstance(item, PosAtom):
                body_parts.append(f"{item.rel}({', '.join(_emit_term(t) for t in item.args)})")
            elif isinstance(item, NegAtom):
                body_parts.append(f"!{item.rel}({', '.join(_emit_term(t) for t in item.args)})")
            elif isinstance(item, CmpFilter):
                sf_op = "=" if item.op == "==" else item.op
                body_parts.append(f"{_emit_expr(item.left)} {sf_op} {_emit_expr(item.right)}")
            elif isinstance(item, LetBind):
                body_parts.append(f"{item.target} = {_emit_expr(item.expr)}")
            elif isinstance(item, AggBind):
                atom_s = f"{item.rel}({', '.join(_emit_term(t) for t in item.args)})"
                if item.op == "count":
                    body_parts.append(f"{item.target} = count : {{ {atom_s} }}")
                elif item.op in ("sum", "min", "max"):
                    body_parts.append(f"{item.target} = {item.op} {item.col} : {{ {atom_s} }}")
                elif item.op == "count_distinct":
                    assert item.col is not None
                    ad = decl_map[item.rel]
                    group_vars: list[tuple[str, str]] = []
                    seen_g: set[str] = set()
                    col_ty = "Int"
                    for t, (_, ct) in zip(item.args, ad.cols):
                        if isinstance(t, VarTerm):
                            if t.name == item.col:
                                col_ty = ct
                            elif t.name in outer_types and t.name not in seen_g:
                                seen_g.add(t.name)
                                group_vars.append((t.name, ct))
                    aux_name = f"Aux_{aux_counter}"
                    aux_var = f"l_aux_{aux_counter}"
                    aux_counter += 1
                    aux_cols = [
                        (f"g{i}", type_map[ct]) for i, (_, ct) in enumerate(group_vars)
                    ] + [("val", type_map[col_ty])]
                    aux_lines.append(
                        f".decl {aux_name}({', '.join(f'{cn}: {ct}' for cn, ct in aux_cols)})"
                    )
                    proj_args = [gv for gv, _ in group_vars] + [item.col]
                    aux_lines.append(f"{aux_name}({', '.join(proj_args)}) :- {atom_s}.")
                    call_args = [gv for gv, _ in group_vars] + [aux_var]
                    body_parts.append(
                        f"{item.target} = count : {{ {aux_name}({', '.join(call_args)}) }}"
                    )
        rule_lines.append(f"{head_s} :- {', '.join(body_parts)}.")

    return "\n".join(lines + aux_lines + rule_lines) + "\n"


# =============================================================================
# 10 Handcrafted Deterministic Edge-Case Programs
# =============================================================================


def build_handcrafted_corpus() -> list[ProgramIR]:
    """10 deterministic edge-case programs always run before random rounds."""
    corpus: list[ProgramIR] = []

    # H01: 64-bit arithmetic (> 2^31 and > 2^53)
    corpus.append(
        ProgramIR(
            name="H01_64bit_arith",
            decls=(
                RelDecl("Base", (("k", "Str"), ("x", "Int")), is_output=False),
                RelDecl("BigOut", (("k", "Str"), ("a", "Int"), ("b", "Int"), ("c", "Int"))),
            ),
            facts=(
                Fact("Base", ("pos32", 3_000_000_000)),
                Fact("Base", ("neg32", -3_000_000_000)),
                Fact("Base", ("big53a", 9_007_199_254_740_993)),
                Fact("Base", ("big53b", -9_007_199_254_740_995)),
            ),
            rules=(
                Rule(
                    "BigOut",
                    (VarExpr("k"), VarExpr("s1"), VarExpr("s2"), VarExpr("p1")),
                    (
                        PosAtom("Base", (VarTerm("k"), VarTerm("x"))),
                        LetBind("s1", BinExpr("+", VarExpr("x"), IntExpr(1_000_000_007))),
                        LetBind("s2", BinExpr("-", IntExpr(5), VarExpr("x"))),
                        LetBind("p1", BinExpr("*", IntExpr(1_000_000_000), IntExpr(500_000_000))),
                    ),
                ),
            ),
        )
    )

    # H02: Negative integer division & modulo with lower-stratum NonZero divisor
    corpus.append(
        ProgramIR(
            name="H02_neg_div_mod",
            decls=(
                RelDecl("Num", (("a", "Int"),), is_output=False),
                RelDecl("RawDiv", (("d", "Int"),), is_output=False),
                RelDecl("NonZeroDiv", (("d", "Int"),), is_output=False),
                RelDecl("DivMod", (("a", "Int"), ("d", "Int"), ("q", "Int"), ("r", "Int"))),
            ),
            facts=(
                Fact("Num", (-7,)),
                Fact("Num", (7,)),
                Fact("Num", (0,)),
                Fact("Num", (-10_000_000_007,)),
                Fact("Num", (9_007_199_254_740_995,)),
                Fact("RawDiv", (0,)),
                Fact("RawDiv", (2,)),
                Fact("RawDiv", (-2,)),
                Fact("RawDiv", (3,)),
                Fact("RawDiv", (-3,)),
                Fact("RawDiv", (1_000_000_003,)),
            ),
            rules=(
                Rule(
                    "NonZeroDiv",
                    (VarExpr("d"),),
                    (
                        PosAtom("RawDiv", (VarTerm("d"),)),
                        CmpFilter("!=", VarExpr("d"), IntExpr(0)),
                    ),
                ),
                Rule(
                    "DivMod",
                    (VarExpr("a"), VarExpr("d"), VarExpr("q"), VarExpr("r")),
                    (
                        PosAtom("Num", (VarTerm("a"),)),
                        PosAtom("NonZeroDiv", (VarTerm("d"),)),
                        LetBind("q", BinExpr("/", VarExpr("a"), VarExpr("d"))),
                        LetBind("r", BinExpr("%", VarExpr("a"), VarExpr("d"))),
                    ),
                ),
            ),
        )
    )

    # H03: Cyclic transitive closure + Same-Generation
    corpus.append(
        ProgramIR(
            name="H03_cyclic_tc_sg",
            decls=(
                RelDecl("Edge", (("u", "Int"), ("v", "Int")), is_output=False),
                RelDecl("Reach", (("u", "Int"), ("v", "Int"))),
                RelDecl("SG", (("x", "Int"), ("y", "Int"))),
            ),
            facts=(
                Fact("Edge", (0, 1)),
                Fact("Edge", (1, 2)),
                Fact("Edge", (2, 0)),
                Fact("Edge", (0, 3)),
                Fact("Edge", (3, 4)),
                Fact("Edge", (1, 4)),
                Fact("Edge", (4, 4)),
            ),
            rules=(
                Rule("Reach", (VarExpr("u"), VarExpr("v")), (PosAtom("Edge", (VarTerm("u"), VarTerm("v"))),)),
                Rule(
                    "Reach",
                    (VarExpr("u"), VarExpr("w")),
                    (
                        PosAtom("Reach", (VarTerm("u"), VarTerm("v"))),
                        PosAtom("Edge", (VarTerm("v"), VarTerm("w"))),
                    ),
                ),
                Rule("SG", (VarExpr("x"), VarExpr("x")), (PosAtom("Edge", (VarTerm("x"), WildcardTerm())),)),
                Rule(
                    "SG",
                    (VarExpr("x"), VarExpr("y")),
                    (
                        PosAtom("Edge", (VarTerm("p"), VarTerm("x"))),
                        PosAtom("SG", (VarTerm("p"), VarTerm("q"))),
                        PosAtom("Edge", (VarTerm("q"), VarTerm("y"))),
                    ),
                ),
            ),
        )
    )

    # H04: Mutual recursion (|SCC| = 2) + stratified negation
    corpus.append(
        ProgramIR(
            name="H04_mutual_recursion_neg",
            decls=(
                RelDecl("Edge", (("u", "Int"), ("v", "Int")), is_output=False),
                RelDecl("Odd", (("u", "Int"), ("v", "Int"))),
                RelDecl("Even", (("u", "Int"), ("v", "Int"))),
                RelDecl("EvenOnly", (("u", "Int"), ("v", "Int"))),
            ),
            facts=(
                Fact("Edge", (0, 1)),
                Fact("Edge", (1, 2)),
                Fact("Edge", (2, 3)),
                Fact("Edge", (3, 0)),
                Fact("Edge", (3, 4)),
            ),
            rules=(
                Rule("Odd", (VarExpr("u"), VarExpr("v")), (PosAtom("Edge", (VarTerm("u"), VarTerm("v"))),)),
                Rule(
                    "Even",
                    (VarExpr("u"), VarExpr("w")),
                    (
                        PosAtom("Odd", (VarTerm("u"), VarTerm("v"))),
                        PosAtom("Edge", (VarTerm("v"), VarTerm("w"))),
                    ),
                ),
                Rule(
                    "Odd",
                    (VarExpr("u"), VarExpr("w")),
                    (
                        PosAtom("Even", (VarTerm("u"), VarTerm("v"))),
                        PosAtom("Edge", (VarTerm("v"), VarTerm("w"))),
                    ),
                ),
                Rule(
                    "EvenOnly",
                    (VarExpr("u"), VarExpr("v")),
                    (
                        PosAtom("Even", (VarTerm("u"), VarTerm("v"))),
                        NegAtom("Odd", (VarTerm("u"), VarTerm("v"))),
                    ),
                ),
            ),
        )
    )

    # H05: Nullary 0-arity relations (present & absent) + empty string `""`
    corpus.append(
        ProgramIR(
            name="H05_nullary_and_empty_str",
            decls=(
                RelDecl("Tag", (("s", "Str"),), is_output=True),
                RelDecl("FlagTrue", (), is_output=True),
                RelDecl("FlagFalse", (), is_output=True),
                RelDecl("DerivedFlag", (), is_output=True),
                RelDecl("NonEmptyTag", (("s", "Str"),), is_output=True),
            ),
            facts=(
                Fact("Tag", ("",)),
                Fact("Tag", ("alpha",)),
                Fact("Tag", ("z_9",)),
            ),
            rules=(
                Rule("FlagTrue", (), (PosAtom("Tag", (StrTerm(""),)),)),
                Rule("FlagFalse", (), (PosAtom("Tag", (StrTerm("missing"),)),)),
                Rule(
                    "DerivedFlag",
                    (),
                    (
                        PosAtom("FlagTrue", ()),
                        NegAtom("FlagFalse", ()),
                    ),
                ),
                Rule(
                    "NonEmptyTag",
                    (VarExpr("s"),),
                    (
                        PosAtom("Tag", (VarTerm("s"),)),
                        CmpFilter("!=", VarExpr("s"), StrExpr("")),
                    ),
                ),
            ),
        )
    )

    # H06: Stratified aggregates with empty groups, negatives, duplicates & count_distinct
    corpus.append(
        ProgramIR(
            name="H06_agg_empty_groups",
            decls=(
                RelDecl("Grp", (("g", "Str"),), is_output=False),
                RelDecl("Item", (("g", "Str"), ("k", "Int"), ("v", "Int")), is_output=False),
                RelDecl("TotStats", (("g", "Str"), ("c", "Int"), ("cd", "Int"), ("s", "Int"))),
                RelDecl("MinMax", (("g", "Str"), ("lo", "Int"), ("hi", "Int"))),
            ),
            facts=(
                Fact("Grp", ("dup",)),
                Fact("Grp", ("neg",)),
                Fact("Grp", ("empty",)),
                Fact("Item", ("dup", 1, 5)),
                Fact("Item", ("dup", 2, 5)),
                Fact("Item", ("dup", 3, 10)),
                Fact("Item", ("neg", 1, -100)),
                Fact("Item", ("neg", 2, 40)),
                Fact("Item", ("neg", 3, -100)),
            ),
            rules=(
                Rule(
                    "TotStats",
                    (VarExpr("g"), VarExpr("c"), VarExpr("cd"), VarExpr("s")),
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("c", "count", None, "Item", (VarTerm("g"), VarTerm("l0"), VarTerm("l1"))),
                        AggBind("cd", "count_distinct", "av0", "Item", (VarTerm("g"), VarTerm("l2"), VarTerm("av0"))),
                        AggBind("s", "sum", "av1", "Item", (VarTerm("g"), VarTerm("l3"), VarTerm("av1"))),
                    ),
                ),
                Rule(
                    "MinMax",
                    (VarExpr("g"), VarExpr("lo"), VarExpr("hi")),
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("lo", "min", "av2", "Item", (VarTerm("g"), VarTerm("l4"), VarTerm("av2"))),
                        AggBind("hi", "max", "av3", "Item", (VarTerm("g"), VarTerm("l5"), VarTerm("av3"))),
                    ),
                ),
            ),
        )
    )

    # H07: Aggregates over completely empty target relation
    corpus.append(
        ProgramIR(
            name="H07_agg_empty_rel",
            decls=(
                RelDecl("Grp", (("g", "Int"),), is_output=False),
                RelDecl("EmptyItem", (("g", "Int"), ("k", "Int"), ("v", "Int")), is_output=False),
                RelDecl("EmptyCntSum", (("g", "Int"), ("c", "Int"), ("cd", "Int"), ("s", "Int"))),
                RelDecl("EmptyMin", (("g", "Int"), ("m", "Int"))),
            ),
            facts=(Fact("Grp", (1,)), Fact("Grp", (2,))),
            rules=(
                Rule(
                    "EmptyCntSum",
                    (VarExpr("g"), VarExpr("c"), VarExpr("cd"), VarExpr("s")),
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("c", "count", None, "EmptyItem", (VarTerm("g"), VarTerm("l0"), VarTerm("l1"))),
                        AggBind("cd", "count_distinct", "av0", "EmptyItem", (VarTerm("g"), VarTerm("l2"), VarTerm("av0"))),
                        AggBind("s", "sum", "av1", "EmptyItem", (VarTerm("g"), VarTerm("l3"), VarTerm("av1"))),
                    ),
                ),
                Rule(
                    "EmptyMin",
                    (VarExpr("g"), VarExpr("m")),
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("m", "min", "av2", "EmptyItem", (VarTerm("g"), VarTerm("l4"), VarTerm("av2"))),
                    ),
                ),
            ),
        )
    )

    # H08: Repeated-variable `sum` multiplicity guard (P0-A1 regression test!)
    corpus.append(
        ProgramIR(
            name="H08_sum_dup_multiplicity",
            decls=(
                RelDecl("Grp", (("g", "Str"),), is_output=False),
                RelDecl("DiagItem", (("g", "Str"), ("k", "Int"), ("a", "Int"), ("b", "Int")), is_output=False),
                RelDecl("DiagSum", (("g", "Str"), ("s", "Int"), ("cd", "Int"))),
            ),
            facts=(
                Fact("Grp", ("g0",)),
                Fact("DiagItem", ("g0", 1, 5, 5)),
                Fact("DiagItem", ("g0", 2, 5, 5)),
                Fact("DiagItem", ("g0", 3, 5, 5)),
                Fact("DiagItem", ("g0", 4, 5, 6)),
            ),
            rules=(
                Rule(
                    "DiagSum",
                    (VarExpr("g"), VarExpr("s"), VarExpr("cd")),
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind(
                            "s",
                            "sum",
                            "av0",
                            "DiagItem",
                            (VarTerm("g"), VarTerm("l0"), VarTerm("av0"), VarTerm("av0")),
                        ),
                        AggBind(
                            "cd",
                            "count_distinct",
                            "av1",
                            "DiagItem",
                            (VarTerm("g"), VarTerm("l1"), VarTerm("av1"), VarTerm("av1")),
                        ),
                    ),
                ),
            ),
        )
    )

    # H09: Chained multi-stratum agg1 -> let -> agg2 + guarded division
    corpus.append(
        ProgramIR(
            name="H09_chained_agg_let_agg",
            decls=(
                RelDecl("Node", (("x", "Int"),), is_output=False),
                RelDecl("Edge", (("u", "Int"), ("v", "Int")), is_output=False),
                RelDecl("Deg", (("x", "Int"), ("d", "Int")), is_output=True),
                RelDecl("ChainOut", (("x", "Int"), ("d", "Int"), ("peers", "Int"), ("q", "Int"))),
            ),
            facts=(
                Fact("Node", (1,)),
                Fact("Node", (2,)),
                Fact("Node", (3,)),
                Fact("Node", (4,)),
                Fact("Edge", (1, 2)),
                Fact("Edge", (1, 3)),
                Fact("Edge", (2, 3)),
                Fact("Edge", (3, 1)),
            ),
            rules=(
                Rule(
                    "Deg",
                    (VarExpr("x"), VarExpr("d")),
                    (
                        PosAtom("Node", (VarTerm("x"),)),
                        AggBind("d", "count", None, "Edge", (VarTerm("x"), VarTerm("l0"))),
                    ),
                ),
                Rule(
                    "ChainOut",
                    (VarExpr("x"), VarExpr("d"), VarExpr("peers"), VarExpr("q")),
                    (
                        PosAtom("Deg", (VarTerm("x"), VarTerm("d"))),
                        LetBind("denom", BinExpr("+", VarExpr("d"), IntExpr(1))),
                        AggBind("peers", "count", None, "Deg", (VarTerm("l1"), VarTerm("d"))),
                        LetBind("q", BinExpr("/", BinExpr("*", VarExpr("peers"), IntExpr(10)), VarExpr("denom"))),
                    ),
                ),
            ),
        )
    )

    # H10: 3-way triangle join (ProbeIntersectMin/DedupCut) + Str `==`/`!=` + `not`
    corpus.append(
        ProgramIR(
            name="H10_triangle_str_eq_ne",
            decls=(
                RelDecl("SEdge", (("u", "Str"), ("v", "Str")), is_output=False),
                RelDecl("Blocked", (("u", "Str"),), is_output=False),
                RelDecl("Tri", (("x", "Str"), ("y", "Str"))),
            ),
            facts=(
                Fact("SEdge", ("a", "b")),
                Fact("SEdge", ("b", "c")),
                Fact("SEdge", ("c", "a")),
                Fact("SEdge", ("a", "c")),
                Fact("SEdge", ("b", "d")),
                Fact("SEdge", ("c", "d")),
                Fact("SEdge", ("a", "d")),
                Fact("Blocked", ("d",)),
            ),
            rules=(
                Rule(
                    "Tri",
                    (VarExpr("x"), VarExpr("y")),
                    (
                        PosAtom("SEdge", (VarTerm("x"), VarTerm("z"))),
                        PosAtom("SEdge", (VarTerm("y"), VarTerm("z"))),
                        PosAtom("SEdge", (VarTerm("x"), VarTerm("y"))),
                        CmpFilter("!=", VarExpr("x"), VarExpr("y")),
                        NegAtom("Blocked", (VarTerm("z"),)),
                    ),
                ),
            ),
        )
    )

    for p in corpus:
        validate_ir(p)
    return corpus


# =============================================================================
# Randomized Stratified Program Generator (6 Families, Zero Parser Sharing)
# =============================================================================


def _pick_str_pool(rng: random.Random, k: int) -> list[str]:
    base = ["", "a", "b", "c", "k0", "k1", "k2", "m_1", "z-9"]
    return rng.sample(base, k=min(k, len(base)))


def _gen_family_cyclic_neg(rng: random.Random, idx: int) -> ProgramIR:
    n_nodes = rng.randint(4, 7)
    edges = {
        (rng.randint(0, n_nodes - 1), rng.randint(0, n_nodes - 1))
        for _ in range(rng.randint(5, 14))
    }
    blocked = {rng.randint(0, n_nodes - 1) for _ in range(rng.randint(1, 2))}
    facts = (
        [Fact("RNode", (i,)) for i in range(n_nodes)]
        + [Fact("REdge", (u, v)) for u, v in sorted(edges)]
        + [Fact("RBlk", (b,)) for b in sorted(blocked)]
    )
    rules: list[Rule] = [
        Rule(
            "ROdd",
            (VarExpr("v0"), VarExpr("v1")),
            (
                PosAtom("REdge", (VarTerm("v0"), VarTerm("v1"))),
                NegAtom("RBlk", (VarTerm("v0"),)),
            ),
        ),
        Rule(
            "REven",
            (VarExpr("v0"), VarExpr("v2")),
            (
                PosAtom("ROdd", (VarTerm("v0"), VarTerm("v1"))),
                PosAtom("REdge", (VarTerm("v1"), VarTerm("v2"))),
            ),
        ),
        Rule(
            "ROdd",
            (VarExpr("v0"), VarExpr("v2")),
            (
                PosAtom("REven", (VarTerm("v0"), VarTerm("v1"))),
                PosAtom("REdge", (VarTerm("v1"), VarTerm("v2"))),
            ),
        ),
        Rule(
            "RReach",
            (VarExpr("v0"), VarExpr("v1")),
            (PosAtom("ROdd", (VarTerm("v0"), VarTerm("v1"))),),
        ),
        Rule(
            "RReach",
            (VarExpr("v0"), VarExpr("v1")),
            (PosAtom("REven", (VarTerm("v0"), VarTerm("v1"))),),
        ),
        Rule(
            "ROnlyEven",
            (VarExpr("v0"), VarExpr("v1")),
            (
                PosAtom("REven", (VarTerm("v0"), VarTerm("v1"))),
                NegAtom("ROdd", (VarTerm("v0"), VarTerm("v1"))),
            ),
        ),
        Rule(
            "RIsolated",
            (VarExpr("v0"),),
            (
                PosAtom("RNode", (VarTerm("v0"),)),
                NegAtom("RReach", (VarTerm("v0"), WildcardTerm())),
            ),
        ),
    ]
    return ProgramIR(
        name=f"R{idx:03d}_cyclic_mutual_neg",
        decls=(
            RelDecl("RNode", (("c0", "Int"),), is_output=False),
            RelDecl("REdge", (("c0", "Int"), ("c1", "Int")), is_output=False),
            RelDecl("RBlk", (("c0", "Int"),), is_output=False),
            RelDecl("ROdd", (("c0", "Int"), ("c1", "Int"))),
            RelDecl("REven", (("c0", "Int"), ("c1", "Int"))),
            RelDecl("RReach", (("c0", "Int"), ("c1", "Int"))),
            RelDecl("ROnlyEven", (("c0", "Int"), ("c1", "Int"))),
            RelDecl("RIsolated", (("c0", "Int"),)),
        ),
        facts=tuple(facts),
        rules=tuple(rules),
    )


def _gen_family_triangle_dedup(rng: random.Random, idx: int) -> ProgramIR:
    pool = _pick_str_pool(rng, rng.randint(4, 6))
    pairs = {
        (rng.choice(pool), rng.choice(pool)) for _ in range(rng.randint(6, 16))
    }
    deny = {rng.choice(pool) for _ in range(rng.randint(0, 2))}
    facts = [Fact("RG", (u, v)) for u, v in sorted(pairs)] + [
        Fact("RDeny", (d,)) for d in sorted(deny)
    ]
    cmp_op = rng.choice(["!=", "=="])
    rules = [
        Rule(
            "RPath2",
            (VarExpr("v0"), VarExpr("v2")),
            (
                PosAtom("RG", (VarTerm("v0"), VarTerm("v1"))),
                PosAtom("RG", (VarTerm("v1"), VarTerm("v2"))),
                NegAtom("RDeny", (VarTerm("v1"),)),
            ),
        ),
        Rule(
            "RShared",
            (VarExpr("v0"), VarExpr("v1")),
            (
                PosAtom("RG", (VarTerm("v0"), VarTerm("v2"))),
                PosAtom("RG", (VarTerm("v1"), VarTerm("v2"))),
                CmpFilter(cmp_op, VarExpr("v0"), VarExpr("v1")),
            ),
        ),
        Rule(
            "RClosed",
            (VarExpr("v0"), VarExpr("v1")),
            (
                PosAtom("RPath2", (VarTerm("v0"), VarTerm("v1"))),
                PosAtom("RShared", (VarTerm("v0"), VarTerm("v1"))),
            ),
        ),
    ]
    return ProgramIR(
        name=f"R{idx:03d}_triangle_str_dedup",
        decls=(
            RelDecl("RG", (("c0", "Str"), ("c1", "Str")), is_output=False),
            RelDecl("RDeny", (("c0", "Str"),), is_output=False),
            RelDecl("RPath2", (("c0", "Str"), ("c1", "Str"))),
            RelDecl("RShared", (("c0", "Str"), ("c1", "Str"))),
            RelDecl("RClosed", (("c0", "Str"), ("c1", "Str"))),
        ),
        facts=tuple(facts),
        rules=tuple(rules),
    )


def _gen_family_64bit_arith(rng: random.Random, idx: int) -> ProgramIR:
    small_vals = [rng.randint(-20, 20) for _ in range(4)]
    big_vals = [
        rng.choice(
            [
                3_000_000_000 + rng.randint(0, 1000),
                -3_000_000_000 - rng.randint(0, 1000),
                9_007_199_254_740_993 + rng.randint(0, 20),
                -9_007_199_254_740_993 - rng.randint(0, 20),
            ]
        )
        for _ in range(3)
    ]
    divs = [0, -7, -3, -2, 2, 3, 7, rng.randint(-15, 15)]
    facts = [Fact("RA", (i, v)) for i, v in enumerate(small_vals + big_vals)] + [
        Fact("RDivRaw", (d,)) for d in sorted(set(divs))
    ]
    k_mul = rng.choice([-1_000_000, -5, 0, 3, 1_000_000])
    k_add = rng.choice([-3_000_000_001, -13, 17, 3_000_000_001])
    thresh = rng.choice([-1_000_000_000, 0, 5, 1_000_000_000])
    cmp_op = rng.choice(["<", "<=", ">", ">="])
    rules = [
        Rule(
            "RDivNZ",
            (VarExpr("v0"),),
            (
                PosAtom("RDivRaw", (VarTerm("v0"),)),
                CmpFilter("!=", VarExpr("v0"), IntExpr(0)),
            ),
        ),
        Rule(
            "RArith",
            (VarExpr("v0"), VarExpr("v2"), VarExpr("v3"), VarExpr("v4")),
            (
                PosAtom("RA", (VarTerm("v0"), VarTerm("v1"))),
                PosAtom("RDivNZ", (VarTerm("v5"),)),
                LetBind("v2", BinExpr("/", VarExpr("v1"), VarExpr("v5"))),
                LetBind("v3", BinExpr("%", VarExpr("v1"), VarExpr("v5"))),
                LetBind("v4", BinExpr("+", BinExpr("-", VarExpr("v1"), IntExpr(k_add)), NegExpr(VarExpr("v2")))),
                CmpFilter(cmp_op, VarExpr("v4"), IntExpr(thresh)),
            ),
        ),
        Rule(
            "RSmallA",
            (VarExpr("v0"), VarExpr("v1")),
            (
                PosAtom("RA", (VarTerm("v0"), VarTerm("v1"))),
                CmpFilter(">=", VarExpr("v1"), IntExpr(-1_000_000_000)),
                CmpFilter("<=", VarExpr("v1"), IntExpr(1_000_000_000)),
            ),
        ),
        Rule(
            "RMul",
            (VarExpr("v0"), VarExpr("v2")),
            (
                PosAtom("RSmallA", (VarTerm("v0"), VarTerm("v1"))),
                LetBind("v2", BinExpr("*", VarExpr("v1"), IntExpr(k_mul))),
            ),
        ),
    ]
    return ProgramIR(
        name=f"R{idx:03d}_64bit_arith_divmod",
        decls=(
            RelDecl("RA", (("c0", "Int"), ("c1", "Int")), is_output=False),
            RelDecl("RDivRaw", (("c0", "Int"),), is_output=False),
            RelDecl("RDivNZ", (("c0", "Int"),), is_output=False),
            RelDecl("RSmallA", (("c0", "Int"), ("c1", "Int")), is_output=False),
            RelDecl("RArith", (("c0", "Int"), ("c1", "Int"), ("c2", "Int"), ("c3", "Int"))),
            RelDecl("RMul", (("c0", "Int"), ("c1", "Int"))),
        ),
        facts=tuple(facts),
        rules=tuple(rules),
    )


def _gen_family_agg_count_sum_cd(rng: random.Random, idx: int) -> ProgramIR:
    grps = _pick_str_pool(rng, rng.randint(3, 5))
    populated = grps[:-1] if len(grps) >= 2 else grps
    val_choices = [-15, -5, 0, 5, 5, 10, 3_000_000_001]
    rows: set[tuple[str, int, int]] = set()
    for k in range(rng.randint(4, 14)):
        g = rng.choice(populated)
        v = rng.choice(val_choices)
        rows.add((g, k, v))
    facts = [Fact("RGrp", (g,)) for g in sorted(set(grps))] + [
        Fact("RItem", r) for r in sorted(rows)
    ]
    rules = [
        Rule(
            "RAgg1",
            (VarExpr("v0"), VarExpr("v1"), VarExpr("v2"), VarExpr("v3")),
            (
                PosAtom("RGrp", (VarTerm("v0"),)),
                AggBind("v1", "count", None, "RItem", (VarTerm("v0"), VarTerm("l0"), VarTerm("l1"))),
                AggBind("v2", "count_distinct", "av0", "RItem", (VarTerm("v0"), VarTerm("l2"), VarTerm("av0"))),
                AggBind("v3", "sum", "av1", "RItem", (VarTerm("v0"), VarTerm("l3"), VarTerm("av1"))),
            ),
        ),
        Rule(
            "RAggNonEmpty",
            (VarExpr("v0"), VarExpr("v1")),
            (
                PosAtom("RAgg1", (VarTerm("v0"), VarTerm("v2"), VarTerm("v3"), VarTerm("v1"))),
                CmpFilter(">", VarExpr("v2"), IntExpr(0)),
            ),
        ),
    ]
    return ProgramIR(
        name=f"R{idx:03d}_agg_count_sum_cd",
        decls=(
            RelDecl("RGrp", (("c0", "Str"),), is_output=False),
            RelDecl("RItem", (("c0", "Str"), ("c1", "Int"), ("c2", "Int")), is_output=False),
            RelDecl("RAgg1", (("c0", "Str"), ("c1", "Int"), ("c2", "Int"), ("c3", "Int"))),
            RelDecl("RAggNonEmpty", (("c0", "Str"), ("c1", "Int"))),
        ),
        facts=tuple(facts),
        rules=tuple(rules),
    )


def _gen_family_chained_min_max(rng: random.Random, idx: int) -> ProgramIR:
    n_g = rng.randint(3, 5)
    vals = [-3_000_000_005, -20, -3, 0, 4, 19, 3_000_000_005]
    items: set[tuple[int, int, int]] = set()
    # Leave last group potentially empty to test empty-group skip on min/max
    for k in range(rng.randint(3, 12)):
        g = rng.randint(0, max(0, n_g - 2))
        items.add((g, k, rng.choice(vals)))
    facts = [Fact("RG", (i,)) for i in range(n_g)] + [
        Fact("RData", r) for r in sorted(items)
    ]
    rules = [
        Rule(
            "RBounds",
            (VarExpr("v0"), VarExpr("v1"), VarExpr("v2")),
            (
                PosAtom("RG", (VarTerm("v0"),)),
                AggBind("v1", "min", "av0", "RData", (VarTerm("v0"), VarTerm("l0"), VarTerm("av0"))),
                AggBind("v2", "max", "av1", "RData", (VarTerm("v0"), VarTerm("l1"), VarTerm("av1"))),
            ),
        ),
        Rule(
            "RSpan",
            (VarExpr("v0"), VarExpr("v3")),
            (
                PosAtom("RBounds", (VarTerm("v0"), VarTerm("v1"), VarTerm("v2"))),
                LetBind("v3", BinExpr("-", VarExpr("v2"), VarExpr("v1"))),
            ),
        ),
        Rule(
            "RHighSpan",
            (VarExpr("v0"), VarExpr("v1"), VarExpr("v2")),
            (
                PosAtom("RSpan", (VarTerm("v0"), VarTerm("v1"))),
                AggBind("v2", "count", None, "RSpan", (VarTerm("l2"), VarTerm("v1"))),
            ),
        ),
        Rule(
            "RMissingBounds",
            (VarExpr("v0"),),
            (
                PosAtom("RG", (VarTerm("v0"),)),
                NegAtom("RBounds", (VarTerm("v0"), WildcardTerm(), WildcardTerm())),
            ),
        ),
    ]
    return ProgramIR(
        name=f"R{idx:03d}_chained_min_max_neg",
        decls=(
            RelDecl("RG", (("c0", "Int"),), is_output=False),
            RelDecl("RData", (("c0", "Int"), ("c1", "Int"), ("c2", "Int")), is_output=False),
            RelDecl("RBounds", (("c0", "Int"), ("c1", "Int"), ("c2", "Int"))),
            RelDecl("RSpan", (("c0", "Int"), ("c1", "Int"))),
            RelDecl("RHighSpan", (("c0", "Int"), ("c1", "Int"), ("c2", "Int"))),
            RelDecl("RMissingBounds", (("c0", "Int"),)),
        ),
        facts=tuple(facts),
        rules=tuple(rules),
    )


def _gen_family_mixed_nullary(rng: random.Random, idx: int) -> ProgramIR:
    n_nodes = rng.randint(4, 6)
    edges = {
        (rng.randint(0, n_nodes - 1), rng.randint(0, n_nodes - 1))
        for _ in range(rng.randint(4, 10))
    }
    labels = [(i, rng.choice(["", "hot", "cold", "mid"])) for i in range(n_nodes)]
    facts = [Fact("RLabel", p) for p in labels] + [
        Fact("RE", e) for e in sorted(edges)
    ]
    cutoff = rng.randint(1, 3)
    rules = [
        Rule("RTC", (VarExpr("v0"), VarExpr("v1")), (PosAtom("RE", (VarTerm("v0"), VarTerm("v1"))),)),
        Rule(
            "RTC",
            (VarExpr("v0"), VarExpr("v2")),
            (
                PosAtom("RTC", (VarTerm("v0"), VarTerm("v1"))),
                PosAtom("RE", (VarTerm("v1"), VarTerm("v2"))),
            ),
        ),
        Rule(
            "RHasCycle",
            (),
            (PosAtom("RTC", (VarTerm("v0"), VarTerm("v0"))),),
        ),
        Rule(
            "RAcyclic",
            (),
            (
                PosAtom("RLabel", (WildcardTerm(), WildcardTerm())),
                NegAtom("RHasCycle", ()),
            ),
        ),
        Rule(
            "ROutDeg",
            (VarExpr("v0"), VarExpr("v1"), VarExpr("v2")),
            (
                PosAtom("RLabel", (VarTerm("v0"), VarTerm("v1"))),
                AggBind("v2", "count_distinct", "av0", "RTC", (VarTerm("v0"), VarTerm("av0"))),
            ),
        ),
        Rule(
            "RHub",
            (VarExpr("v0"), VarExpr("v1"), VarExpr("v3")),
            (
                PosAtom("ROutDeg", (VarTerm("v0"), VarTerm("v1"), VarTerm("v2"))),
                CmpFilter(">=", VarExpr("v2"), IntExpr(cutoff)),
                CmpFilter("!=", VarExpr("v1"), StrExpr("cold")),
                LetBind("v3", BinExpr("+", BinExpr("*", VarExpr("v2"), IntExpr(100)), VarExpr("v0"))),
            ),
        ),
    ]
    return ProgramIR(
        name=f"R{idx:03d}_mixed_tc_nullary_agg",
        decls=(
            RelDecl("RLabel", (("c0", "Int"), ("c1", "Str")), is_output=False),
            RelDecl("RE", (("c0", "Int"), ("c1", "Int")), is_output=False),
            RelDecl("RTC", (("c0", "Int"), ("c1", "Int"))),
            RelDecl("RHasCycle", ()),
            RelDecl("RAcyclic", ()),
            RelDecl("ROutDeg", (("c0", "Int"), ("c1", "Str"), ("c2", "Int"))),
            RelDecl("RHub", (("c0", "Int"), ("c1", "Str"), ("c2", "Int"))),
        ),
        facts=tuple(facts),
        rules=tuple(rules),
    )


_FAMILY_GENERATORS = (
    _gen_family_cyclic_neg,
    _gen_family_triangle_dedup,
    _gen_family_64bit_arith,
    _gen_family_agg_count_sum_cd,
    _gen_family_chained_min_max,
    _gen_family_mixed_nullary,
)


def generate_random_program(seed: int, idx: int) -> ProgramIR:
    rng = random.Random(seed * 1_000_003 + idx * 97 + 17)
    gen = _FAMILY_GENERATORS[idx % len(_FAMILY_GENERATORS)]
    prog = gen(rng, idx)
    validate_ir(prog)
    return prog


# =============================================================================
# TSV Parsing, Normalization & Diff Comparator
# =============================================================================


def parse_souffle_tsv(text: str, cols: tuple[tuple[str, str], ...]) -> set[tuple[int | str, ...]]:
    """Parse Souffle 2.5 tab-delimited output file using known schema arity.

    Handles:
      - 0-arity relations: empty file -> empty set; `"()\\n"` -> `{()}`
      - >= 1-arity relations: preserves empty string `""` cells (never `.strip()`s lines)
    """
    arity = len(cols)
    if text == "":
        return set()
    lines = text.splitlines()
    if arity == 0:
        if lines == ["()"]:
            return {()}
        raise ValueError(f"unexpected 0-arity Souffle output lines: {lines!r}")

    rows: set[tuple[int | str, ...]] = set()
    for line in lines:
        parts = line.split("\t")
        if len(parts) != arity:
            raise ValueError(
                f"Souffle TSV arity mismatch: expected {arity} cols, got {len(parts)} in {line!r}"
            )
        row: list[int | str] = []
        for raw, (_, cty) in zip(parts, cols):
            row.append(int(raw) if cty == "Int" else raw)
        rows.add(tuple(row))
    return rows


def normalize_latticelog_rows(
    raw_rows: list[list[Any]], cols: tuple[tuple[str, str], ...]
) -> set[tuple[int | str, ...]]:
    arity = len(cols)
    rows: set[tuple[int | str, ...]] = set()
    for r in raw_rows:
        if len(r) != arity:
            raise ValueError(
                f"latticelog row arity mismatch: expected {arity}, got {len(r)} in {r!r}"
            )
        norm: list[int | str] = []
        for cell, (_, cty) in zip(r, cols):
            if cty == "Int":
                norm.append(int(cell))
            else:
                if not isinstance(cell, str):
                    raise ValueError(f"expected Str cell, got {cell!r}")
                norm.append(cell)
        rows.add(tuple(norm))
    return rows


def compare_table_sets(
    decls: list[RelDecl],
    ll_tables: dict[str, set[tuple[int | str, ...]]],
    sf_tables: dict[str, set[tuple[int | str, ...]]],
) -> list[dict[str, Any]]:
    """Compare normalized row sets per output relation; returns list of mismatches."""
    mismatches: list[dict[str, Any]] = []
    for d in decls:
        if d.name not in ll_tables or d.name not in sf_tables:
            mismatches.append(
                {
                    "relation": d.name,
                    "reason": "missing_table",
                    "in_latticelog": d.name in ll_tables,
                    "in_souffle": d.name in sf_tables,
                }
            )
            continue
        ll_set = ll_tables[d.name]
        sf_set = sf_tables[d.name]
        if ll_set != sf_set:
            only_ll = sorted(ll_set - sf_set, key=repr)
            only_sf = sorted(sf_set - ll_set, key=repr)
            mismatches.append(
                {
                    "relation": d.name,
                    "reason": "row_mismatch",
                    "latticelog_count": len(ll_set),
                    "souffle_count": len(sf_set),
                    "only_in_latticelog": [list(x) for x in only_ll[:20]],
                    "only_in_souffle": [list(x) for x in only_sf[:20]],
                }
            )
    return mismatches


# =============================================================================
# Engine Execution Bridges (Souffle 2.5 + Batched Node `latticelog`)
# =============================================================================


def verify_souffle_64bit(souffle_bin: str) -> dict[str, Any]:
    """Run a 1-program dual-threshold runtime probe verifying 64-bit Souffle `number`."""
    probe_src = "\n".join(
        [
            ".decl P(x: number)",
            '.output P(IO=file, filename="P.tsv", delimiter="\\t")',
            "P(3000000000).",
            "P(x + 1000000000) :- P(x), x = 3000000000.",
            "P(9007199254740993).",
            "P(x + 2) :- P(x), x = 9007199254740993.",
            "",
        ]
    )
    with tempfile.TemporaryDirectory(prefix="souffle_probe_") as td:
        td_path = Path(td)
        dl_path = td_path / "probe.dl"
        dl_path.write_text(probe_src, encoding="utf-8", newline="\n")
        ver_proc = subprocess.run(
            [souffle_bin, "--version"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        proc = subprocess.run(
            [souffle_bin, "--no-preprocessor", "-w", "-j", "1", "-D", str(td_path), str(dl_path)],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"Souffle 64-bit probe failed (rc={proc.returncode}): {proc.stderr.strip()}"
            )
        tsv = (td_path / "P.tsv").read_text(encoding="utf-8")
        got = {r[0] for r in parse_souffle_tsv(tsv, (("x", "Int"),))}
        expected = {3_000_000_000, 4_000_000_000, 9_007_199_254_740_993, 9_007_199_254_740_995}
        if got != expected:
            raise RuntimeError(
                f"Souffle is NOT 64-bit number domain! expected={sorted(expected)}, got={sorted(got)}"
            )
        return {
            "version": (ver_proc.stdout or ver_proc.stderr).strip().splitlines()[0]
            if (ver_proc.stdout or ver_proc.stderr).strip()
            else "unknown",
            "probe_values": sorted(got),
        }


def run_souffle_program(
    souffle_bin: str, prog: ProgramIR, sf_src: str, timeout_s: int = 15
) -> dict[str, set[tuple[int | str, ...]]]:
    with tempfile.TemporaryDirectory(prefix="souffle_diff_") as td:
        td_path = Path(td)
        dl_path = td_path / "prog.dl"
        dl_path.write_text(sf_src, encoding="utf-8", newline="\n")
        proc = subprocess.run(
            [souffle_bin, "--no-preprocessor", "-w", "-j", "1", "-D", str(td_path), str(dl_path)],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"Souffle failed on {prog.name} (rc={proc.returncode}):\n"
                f"STDERR:\n{proc.stderr}\nSOUFFLE:\n{sf_src}"
            )
        out: dict[str, set[tuple[int | str, ...]]] = {}
        for d in prog.output_decls():
            tsv_path = td_path / f"{d.name}.tsv"
            raw = tsv_path.read_text(encoding="utf-8") if tsv_path.is_file() else ""
            out[d.name] = parse_souffle_tsv(raw, d.cols)
        return out


def run_latticelog_batch(
    node_bin: str,
    runner_path: Path,
    module_path: Path,
    requests: list[dict[str, Any]],
    timeout_s: int = 120,
) -> tuple[list[dict[str, Any]], float]:
    proc = subprocess.run(
        [node_bin, str(runner_path), "--module", str(module_path)],
        input=json.dumps(requests),
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout_s,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"Node latticelog batch runner failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    parsed = json.loads(proc.stdout)
    return parsed["results"], float(parsed.get("elapsed_ms", 0.0))


# =============================================================================
# Main Harness
# =============================================================================


def run_suite(args: argparse.Namespace) -> dict[str, Any]:
    t_start = time.perf_counter()
    programs: list[ProgramIR] = build_handcrafted_corpus()
    handcrafted_count = len(programs)
    for i in range(args.rounds):
        programs.append(generate_random_program(args.seed, i))

    ll_sources = [emit_latticelog(p) for p in programs]
    sf_sources = [emit_souffle(p) for p in programs]

    # Build batched requests for latticelog (default provenance=false + periodic provenance=true)
    ll_reqs: list[dict[str, Any]] = []
    prov_indices: list[int] = []
    for idx, (p, src) in enumerate(zip(programs, ll_sources)):
        outs = [d.name for d in p.output_decls()]
        ll_reqs.append({"program": src, "outputs": outs, "enable_provenance": False})
        if args.provenance_every > 0 and idx % args.provenance_every == 0:
            prov_indices.append(idx)

    prov_reqs = [
        {
            "program": ll_sources[idx],
            "outputs": [d.name for d in programs[idx].output_decls()],
            "enable_provenance": True,
        }
        for idx in prov_indices
    ]

    ll_raw, ll_ms = run_latticelog_batch(
        args.node, args.runner, args.module, ll_reqs + prov_reqs
    )
    ll_base_raw = ll_raw[: len(programs)]
    ll_prov_raw = ll_raw[len(programs) :]

    ll_tables_list: list[dict[str, set[tuple[int | str, ...]]]] = []
    failures: list[dict[str, Any]] = []
    total_rows_compared = 0

    for idx, (p, res) in enumerate(zip(programs, ll_base_raw)):
        if not res.get("ok"):
            failures.append(
                {
                    "index": idx,
                    "name": p.name,
                    "kind": "latticelog_error",
                    "error": res.get("error"),
                    "latticelog_src": ll_sources[idx],
                    "souffle_src": sf_sources[idx],
                }
            )
            ll_tables_list.append({})
            continue
        norm_map = {
            d.name: normalize_latticelog_rows(res["tables"][d.name], d.cols)
            for d in p.output_decls()
        }
        ll_tables_list.append(norm_map)

    # Check provenance=false vs provenance=true parity on sampled rounds
    for p_pos, idx in enumerate(prov_indices):
        res = ll_prov_raw[p_pos]
        p = programs[idx]
        if not res.get("ok"):
            failures.append(
                {
                    "index": idx,
                    "name": p.name,
                    "kind": "latticelog_provenance_error",
                    "error": res.get("error"),
                }
            )
            continue
        prov_map = {
            d.name: normalize_latticelog_rows(res["tables"][d.name], d.cols)
            for d in p.output_decls()
        }
        if idx < len(ll_tables_list) and ll_tables_list[idx]:
            diffs = compare_table_sets(p.output_decls(), ll_tables_list[idx], prov_map)
            if diffs:
                failures.append(
                    {
                        "index": idx,
                        "name": p.name,
                        "kind": "provenance_parity_mismatch",
                        "diffs": diffs,
                    }
                )

    probe_info: dict[str, Any] | None = None
    souffle_ms = 0.0

    if not args.self_test_latticelog:
        souffle_bin = shutil.which(args.souffle) or args.souffle
        probe_info = verify_souffle_64bit(souffle_bin)
        t_sf = time.perf_counter()
        with ThreadPoolExecutor(max_workers=max(1, args.workers)) as pool:
            sf_tables_list = list(
                pool.map(
                    lambda item: run_souffle_program(souffle_bin, item[0], item[1]),
                    zip(programs, sf_sources),
                )
            )
        souffle_ms = round((time.perf_counter() - t_sf) * 1000.0, 2)

        for idx, (p, ll_t, sf_t) in enumerate(zip(programs, ll_tables_list, sf_tables_list)):
            if not ll_t:
                continue
            for d in p.output_decls():
                total_rows_compared += len(sf_t[d.name])
            diffs = compare_table_sets(p.output_decls(), ll_t, sf_t)
            if diffs:
                failures.append(
                    {
                        "index": idx,
                        "name": p.name,
                        "kind": "cross_engine_mismatch",
                        "diffs": diffs,
                        "latticelog_src": ll_sources[idx],
                        "souffle_src": sf_sources[idx],
                    }
                )
    else:
        for p, ll_t in zip(programs, ll_tables_list):
            for d in p.output_decls():
                total_rows_compared += len(ll_t.get(d.name, set()))

    if failures and args.dump_fail_dir is not None:
        args.dump_fail_dir.mkdir(parents=True, exist_ok=True)
        for fail in failures[:10]:
            stem = f"{fail['index']:03d}_{fail['name']}"
            if "latticelog_src" in fail:
                (args.dump_fail_dir / f"{stem}.latticelog.dl").write_text(
                    fail["latticelog_src"], encoding="utf-8", newline="\n"
                )
            if "souffle_src" in fail:
                (args.dump_fail_dir / f"{stem}.souffle.dl").write_text(
                    fail["souffle_src"], encoding="utf-8", newline="\n"
                )
            (args.dump_fail_dir / f"{stem}.diff.json").write_text(
                json.dumps(fail, indent=2) + "\n", encoding="utf-8", newline="\n"
            )

    total_ms = round((time.perf_counter() - t_start) * 1000.0, 2)
    return {
        "mode": "latticelog_self_test" if args.self_test_latticelog else "souffle_64bit_diff",
        "seed": args.seed,
        "handcrafted_count": handcrafted_count,
        "random_rounds": args.rounds,
        "total_programs": len(programs),
        "provenance_checked": len(prov_indices),
        "total_rows_compared": total_rows_compared,
        "mismatches": len(failures),
        "souffle_probe": probe_info,
        "latticelog_ms": ll_ms,
        "souffle_ms": souffle_ms,
        "total_ms": total_ms,
        "failures": failures,
    }


def _format_summary_md(report: dict[str, Any]) -> str:
    status = "PASS" if report["mismatches"] == 0 else "FAIL"
    lines = [
        f"## 64-bit Souffle Cross-Engine Differential CI ({status})",
        "",
        "| Metric | Value |",
        "| :--- | :--- |",
        f"| Mode | `{report['mode']}` |",
        f"| Seed | `{report['seed']}` |",
        f"| Handcrafted edge corpus | `{report['handcrafted_count']}` |",
        f"| Random rounds | `{report['random_rounds']}` |",
        f"| Provenance parity checks | `{report['provenance_checked']}` |",
        f"| Total rows compared | `{report['total_rows_compared']}` |",
        f"| Mismatches | **`{report['mismatches']}`** |",
        f"| `latticelog` batch time | `{report['latticelog_ms']} ms` |",
        f"| Souffle 2.5 time | `{report['souffle_ms']} ms` |",
    ]
    if report["souffle_probe"]:
        lines.append(
            f"| Souffle 64-bit probe | `{report['souffle_probe']['version']}` -> `{report['souffle_probe']['probe_values']}` |"
        )
    return "\n".join(lines) + "\n"


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description="64-bit Souffle vs latticelog differential tester.")
    ap.add_argument("--rounds", type=int, default=100, help="Number of random programs to run.")
    ap.add_argument("--seed", type=int, default=20261218, help="Deterministic PRNG seed.")
    ap.add_argument("--souffle", default="souffle", help="Path to 64-bit souffle binary.")
    ap.add_argument("--node", default="node", help="Path to Node.js binary.")
    ap.add_argument("--runner", type=Path, default=DEFAULT_RUNNER, help="Path to run_latticelog_eval.mjs.")
    ap.add_argument("--module", type=Path, default=DEFAULT_MODULE, help="Path to compiled souffle_diff.js.")
    ap.add_argument("--workers", type=int, default=min(4, os.cpu_count() or 2), help="Parallel Souffle workers.")
    ap.add_argument(
        "--provenance-every",
        type=int,
        default=5,
        help="Check enable_provenance=true parity every K programs (0 disables).",
    )
    ap.add_argument(
        "--self-test-latticelog",
        action="store_true",
        help="Run dual emission + IR validation + latticelog evaluation without requiring souffle binary.",
    )
    ap.add_argument("--dump-fail-dir", type=Path, default=None, help="Directory to dump failing pairs.")
    ap.add_argument("--json-out", type=Path, default=None, help="Write full JSON report to this path.")
    ap.add_argument("--summary-out", type=Path, default=None, help="Append Markdown summary to this path.")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    report = run_suite(args)

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8", newline="\n")

    summary_path = args.summary_out
    if summary_path is None and os.environ.get("GITHUB_STEP_SUMMARY"):
        summary_path = Path(os.environ["GITHUB_STEP_SUMMARY"])
    if summary_path is not None:
        with summary_path.open("a", encoding="utf-8", newline="\n") as fh:
            fh.write(_format_summary_md(report))

    tag = "PASS" if report["mismatches"] == 0 else "FAIL"
    print(
        f"[{tag}] {report['mode']} seed={report['seed']} "
        f"programs={report['total_programs']} ({report['handcrafted_count']} handcrafted + {report['random_rounds']} random) "
        f"rows={report['total_rows_compared']} prov_checked={report['provenance_checked']} "
        f"mismatches={report['mismatches']} "
        f"ll={report['latticelog_ms']}ms sf={report['souffle_ms']}ms total={report['total_ms']}ms"
    )
    if report["souffle_probe"]:
        print(
            f"  64-bit Souffle probe verified: {report['souffle_probe']['version']} "
            f"values={report['souffle_probe']['probe_values']}"
        )

    if report["failures"]:
        for fail in report["failures"][:5]:
            print(f"  FAILURE [{fail['index']}] {fail['name']}: {fail['kind']}", file=sys.stderr)
            if "error" in fail:
                print(f"    error: {fail['error']}", file=sys.stderr)
            if "diffs" in fail:
                print(f"    diffs: {json.dumps(fail['diffs'])}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
