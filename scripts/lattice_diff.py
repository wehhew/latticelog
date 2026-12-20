#!/usr/bin/env python3
"""Zero-shared pure-Python arbitrary-precision Lattice heterogeneous oracle &
independent JSON Proof DAG mathematical verifier for `wehhew/latticelog`.

Key properties:
- Zero shared code with MoonBit (`datalog/`, `datalog/lattice/`, `parser.mbt`).
- Pure Python 3 stdlib only (no third-party deps, no Souffle required, runs on all OSes).
- Exact arbitrary-precision `Interval` arithmetic in Z U {-inf, +inf} followed by
  outward saturation back to [-2^63, 2^63 - 1] (with `0 * +-inf = 0` and `Empty`
  absorption), independently verifying `datalog/arith.mbt`'s UInt64 overflow guards.
- Full support for `Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`,
  `BoolAnd`, `Flat<Int>` (including `flat_mul(Top, 0) == 0`), `SetUnion`,
  `Interval` with `widen_thresholds` & `narrow_iterations`, all 6 aggregations
  (`count`, `count_distinct`, `sum`, `min`, `max`, `collect_set`), stratified `not`,
  and Kleene 3VL `Skip`.
- Independent JSON Proof DAG mathematical verifier checking topological order
  (`0 <= child < parent`), `EdbFact` membership, `LatticeJoin` recomputed merge,
  `Widened` extensiveness, `Narrowed` sandwich law (`rhs <= narrowed <= prior`),
  and `NegatedAbsence` 3-state consistency.
"""

from __future__ import annotations

import argparse
import bisect
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import random
import subprocess
import sys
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

INT64_MIN = -(1 << 63)
INT64_MAX = (1 << 63) - 1


# =============================================================================
# 1. Pure-Python Semantic Value Domain & Exact Arbitrary-Precision Arithmetic
# =============================================================================


class _TopType:
    __slots__ = ()

    def __repr__(self) -> str:
        return "Top"


class _SkipType:
    __slots__ = ()

    def __repr__(self) -> str:
        return "Skip"


class _ExtInf:
    __slots__ = ("sign",)

    def __init__(self, sign: int) -> None:
        self.sign = sign  # -1 for -inf, +1 for +inf

    def __repr__(self) -> str:
        return "-inf" if self.sign < 0 else "+inf"


TOP = _TopType()
SKIP = _SkipType()
NEG_INF = _ExtInf(-1)
POS_INF = _ExtInf(1)

ExtVal = int | _ExtInf


@dataclass(frozen=True)
class PyInterval:
    """Closed integer interval over [-2^63, 2^63 - 1] U {-inf, +inf}, or Empty."""

    empty: bool
    lo: int | None  # None denotes -inf when not empty
    hi: int | None  # None denotes +inf when not empty

    @staticmethod
    def make(lo: int | None, hi: int | None) -> "PyInterval":
        if lo is not None and hi is not None and lo > hi:
            return IV_EMPTY
        return PyInterval(False, lo, hi)

    def format_lossless(self) -> str:
        if self.empty:
            return "IntervalEmpty"
        ls = "-inf" if self.lo is None else str(self.lo)
        hs = "+inf" if self.hi is None else str(self.hi)
        return f"[{ls}, {hs}]"


IV_EMPTY = PyInterval(True, None, None)
IV_TOP = PyInterval(False, None, None)


@dataclass(frozen=True)
class PySet:
    """Canonical typed set of semantic values (avoids Python int/bool hash collision)."""

    items: frozenset[tuple[str, Any]]

    @staticmethod
    def of(values: list[Any] | set[Any] | tuple[Any, ...]) -> "PySet":
        return PySet(frozenset(_tag_val(v) for v in values))


def canon_float(d: float) -> float:
    if not math.isfinite(d):
        raise ValueError(f"non-finite float: {d!r}")
    return 0.0 if d == 0.0 else float(d)


def _tag_val(v: Any) -> tuple[str, Any]:
    if isinstance(v, bool):
        return ("Bool", v)
    if isinstance(v, int):
        return ("Int", v)
    if isinstance(v, float):
        return ("Float", canon_float(v))
    if isinstance(v, str):
        return ("Str", v)
    if isinstance(v, PySet):
        return ("Set", v)
    if isinstance(v, PyInterval):
        return ("Interval", v)
    if v is TOP:
        return ("Top", None)
    raise TypeError(f"unsupported value: {v!r}")


def _untag_val(tv: tuple[str, Any]) -> Any:
    tag, payload = tv
    if tag == "Top":
        return TOP
    return payload


def semantic_sort_key(v: Any) -> tuple[Any, ...]:
    """Matches `latticelog`'s canonical semantic ordering across all value types."""
    if isinstance(v, bool):
        return (3, 1 if v else 0)
    if isinstance(v, int):
        return (1, v)
    if isinstance(v, float):
        return (2, canon_float(v))
    if isinstance(v, str):
        return (4, v)
    if isinstance(v, PySet):
        ordered = tuple(sorted((semantic_sort_key(_untag_val(x)) for x in v.items)))
        return (5, ordered)
    if isinstance(v, PyInterval):
        if v.empty:
            return (6,)
        lo_k = (0, 0) if v.lo is None else (1, v.lo)
        hi_k = (1, 0) if v.hi is None else (0, v.hi)
        return (7, lo_k, hi_k)
    if v is TOP:
        return (8,)
    raise TypeError(f"cannot order value: {v!r}")


# --- Exact arbitrary-precision arithmetic in Z U {-inf, +inf} ---


def _ext_cmp(a: ExtVal, b: ExtVal) -> int:
    if a is b:
        return 0
    if a is NEG_INF or b is POS_INF:
        return -1
    if a is POS_INF or b is NEG_INF:
        return 1
    assert isinstance(a, int) and isinstance(b, int)
    return -1 if a < b else (1 if a > b else 0)


def _ext_min(xs: list[ExtVal]) -> ExtVal:
    best = xs[0]
    for x in xs[1:]:
        if _ext_cmp(x, best) < 0:
            best = x
    return best


def _ext_max(xs: list[ExtVal]) -> ExtVal:
    best = xs[0]
    for x in xs[1:]:
        if _ext_cmp(x, best) > 0:
            best = x
    return best


def ext_add(a: ExtVal, b: ExtVal) -> ExtVal:
    if a is NEG_INF or b is NEG_INF:
        if a is POS_INF or b is POS_INF:
            raise ValueError("undefined -inf + +inf")
        return NEG_INF
    if a is POS_INF or b is POS_INF:
        return POS_INF
    assert isinstance(a, int) and isinstance(b, int)
    return a + b


def ext_sub(a: ExtVal, b: ExtVal) -> ExtVal:
    if b is NEG_INF:
        return ext_add(a, POS_INF)
    if b is POS_INF:
        return ext_add(a, NEG_INF)
    assert isinstance(b, int)
    return ext_add(a, -b)


def ext_mul(a: ExtVal, b: ExtVal) -> ExtVal:
    """Exact multiplication in Z U {-inf, +inf} with `0 * +-inf = 0`."""
    if (isinstance(a, int) and a == 0) or (isinstance(b, int) and b == 0):
        return 0
    if isinstance(a, int) and isinstance(b, int):
        return a * b
    sa = a.sign if isinstance(a, _ExtInf) else (-1 if a < 0 else 1)
    sb = b.sign if isinstance(b, _ExtInf) else (-1 if b < 0 else 1)
    return POS_INF if sa * sb > 0 else NEG_INF


def saturate_lo(x: ExtVal) -> int | None:
    """Outward Galois projection of a lower bound onto [-2^63, 2^63 - 1] U {-inf}."""
    if x is NEG_INF:
        return None
    if x is POS_INF:
        return INT64_MAX
    assert isinstance(x, int)
    if x < INT64_MIN:
        return None
    if x > INT64_MAX:
        return INT64_MAX
    return x


def saturate_hi(x: ExtVal) -> int | None:
    """Outward Galois projection of an upper bound onto [-2^63, 2^63 - 1] U {+inf}."""
    if x is POS_INF:
        return None
    if x is NEG_INF:
        return INT64_MIN
    assert isinstance(x, int)
    if x > INT64_MAX:
        return None
    if x < INT64_MIN:
        return INT64_MIN
    return x


def iv_add(a: PyInterval, b: PyInterval) -> PyInterval:
    if a.empty or b.empty:
        return IV_EMPTY
    lo = ext_add(NEG_INF if a.lo is None else a.lo, NEG_INF if b.lo is None else b.lo)
    hi = ext_add(POS_INF if a.hi is None else a.hi, POS_INF if b.hi is None else b.hi)
    return PyInterval.make(saturate_lo(lo), saturate_hi(hi))


def iv_sub(a: PyInterval, b: PyInterval) -> PyInterval:
    if a.empty or b.empty:
        return IV_EMPTY
    lo = ext_sub(NEG_INF if a.lo is None else a.lo, POS_INF if b.hi is None else b.hi)
    hi = ext_sub(POS_INF if a.hi is None else a.hi, NEG_INF if b.lo is None else b.lo)
    return PyInterval.make(saturate_lo(lo), saturate_hi(hi))


def iv_mul(a: PyInterval, b: PyInterval) -> PyInterval:
    if a.empty or b.empty:
        return IV_EMPTY
    a0: ExtVal = NEG_INF if a.lo is None else a.lo
    a1: ExtVal = POS_INF if a.hi is None else a.hi
    b0: ExtVal = NEG_INF if b.lo is None else b.lo
    b1: ExtVal = POS_INF if b.hi is None else b.hi
    prods = [ext_mul(a0, b0), ext_mul(a0, b1), ext_mul(a1, b0), ext_mul(a1, b1)]
    return PyInterval.make(saturate_lo(_ext_min(prods)), saturate_hi(_ext_max(prods)))


def iv_join(a: PyInterval, b: PyInterval) -> PyInterval:
    if a.empty:
        return b
    if b.empty:
        return a
    lo = None if (a.lo is None or b.lo is None) else min(a.lo, b.lo)
    hi = None if (a.hi is None or b.hi is None) else max(a.hi, b.hi)
    return PyInterval.make(lo, hi)


def iv_meet(a: PyInterval, b: PyInterval) -> PyInterval:
    if a.empty or b.empty:
        return IV_EMPTY
    if a.lo is None:
        lo = b.lo
    elif b.lo is None:
        lo = a.lo
    else:
        lo = max(a.lo, b.lo)
    if a.hi is None:
        hi = b.hi
    elif b.hi is None:
        hi = a.hi
    else:
        hi = min(a.hi, b.hi)
    return PyInterval.make(lo, hi)


def iv_leq(a: PyInterval, b: PyInterval) -> bool:
    if a.empty or b == IV_TOP:
        return True
    if b.empty:
        return False
    if b.lo is not None and (a.lo is None or a.lo < b.lo):
        return False
    if b.hi is not None and (a.hi is None or a.hi > b.hi):
        return False
    return True


def iv_widen_thresholds(
    a: PyInterval, b: PyInterval, sorted_thresholds: tuple[int, ...]
) -> PyInterval:
    if a == b or b.empty:
        return a
    if a.empty:
        return b
    if a.lo is None or b.lo is None:
        lo: int | None = None
    elif b.lo < a.lo:
        if not sorted_thresholds:
            lo = None
        else:
            # Largest t in sorted_thresholds with t <= b.lo
            idx = bisect.bisect_right(sorted_thresholds, b.lo) - 1
            lo = sorted_thresholds[idx] if idx >= 0 else None
    else:
        lo = a.lo

    if a.hi is None or b.hi is None:
        hi: int | None = None
    elif b.hi > a.hi:
        if not sorted_thresholds:
            hi = None
        else:
            # Smallest t in sorted_thresholds with t >= b.hi
            idx = bisect.bisect_left(sorted_thresholds, b.hi)
            hi = sorted_thresholds[idx] if idx < len(sorted_thresholds) else None
    else:
        hi = a.hi

    return PyInterval.make(lo, hi)


def iv_narrow(old: PyInterval, rhs: PyInterval) -> PyInterval:
    if old == rhs:
        return old
    if old.empty or rhs.empty:
        return IV_EMPTY
    return iv_meet(old, rhs)


# --- Checked 64-bit scalar arithmetic (truncating toward zero like MoonBit/Wasm/C) ---


def check_i64(x: int) -> int:
    if x < INT64_MIN or x > INT64_MAX:
        raise OverflowError(f"Int64 overflow: {x}")
    return x


def i64_div_trunc(a: int, b: int) -> int:
    if b == 0:
        raise ZeroDivisionError("Int64 division by zero")
    if a == INT64_MIN and b == -1:
        raise OverflowError("Int64 division overflow: MIN_VALUE / -1")
    q = abs(a) // abs(b)
    return -q if (a < 0) != (b < 0) else q


def i64_mod_trunc(a: int, b: int) -> int:
    if b == 0:
        raise ZeroDivisionError("Int64 modulo by zero")
    if a == INT64_MIN and b == -1:
        raise OverflowError("Int64 modulo overflow: MIN_VALUE % -1")
    return a - i64_div_trunc(a, b) * b


def parse_int64_ascii(s: str) -> int | _SkipType:
    if not s:
        return SKIP
    i = 0
    if s[0] in ("+", "-"):
        i = 1
    if i >= len(s) or not all("0" <= ch <= "9" for ch in s[i:]):
        return SKIP
    v = int(s)
    if v < INT64_MIN or v > INT64_MAX:
        return SKIP
    return v


# --- Generic Lattice Algebra ---


def lattice_join(kind: str, a: Any, b: Any) -> Any:
    if _tag_val(a) == _tag_val(b):
        return a
    if kind == "Min<Int>":
        return a if a < b else b
    if kind == "Max<Int>":
        return a if a > b else b
    if kind == "Min<Float>":
        return canon_float(a if a < b else b)
    if kind == "Max<Float>":
        return canon_float(a if a > b else b)
    if kind == "BoolOr":
        return bool(a or b)
    if kind == "BoolAnd":
        return bool(a and b)
    if kind == "Flat<Int>":
        return TOP
    if kind == "SetUnion":
        assert isinstance(a, PySet) and isinstance(b, PySet)
        return PySet(a.items | b.items)
    if kind == "Interval":
        assert isinstance(a, PyInterval) and isinstance(b, PyInterval)
        return iv_join(a, b)
    raise ValueError(f"unsupported lattice kind: {kind}")


def lattice_leq(kind: str, a: Any, b: Any) -> bool:
    if _tag_val(a) == _tag_val(b):
        return True
    if kind == "Interval":
        assert isinstance(a, PyInterval) and isinstance(b, PyInterval)
        return iv_leq(a, b)
    if kind == "SetUnion":
        assert isinstance(a, PySet) and isinstance(b, PySet)
        return a.items <= b.items
    return _tag_val(lattice_join(kind, a, b)) == _tag_val(b)


def lattice_widen(
    kind: str, old: Any, joined: Any, sorted_thresholds: tuple[int, ...]
) -> Any:
    if kind == "Interval":
        assert isinstance(old, PyInterval) and isinstance(joined, PyInterval)
        return iv_widen_thresholds(old, joined, sorted_thresholds)
    return joined


def lattice_narrow(kind: str, old: Any, rhs: Any) -> Any:
    if kind == "Interval":
        assert isinstance(old, PyInterval) and isinstance(rhs, PyInterval)
        return iv_narrow(old, rhs)
    return old


def lattice_col_type(kind: str) -> str:
    if kind in ("Min<Int>", "Max<Int>", "Flat<Int>"):
        return "Int"
    if kind in ("Min<Float>", "Max<Float>"):
        return "Float"
    if kind in ("BoolOr", "BoolAnd"):
        return "Bool"
    if kind == "SetUnion":
        return "Set"
    if kind == "Interval":
        return "Interval"
    raise ValueError(f"unknown lattice kind: {kind}")


# =============================================================================
# 2. Abstract IR & Direct `latticelog` DSL Emitter
# =============================================================================


@dataclass(frozen=True)
class VarTerm:
    name: str


@dataclass(frozen=True)
class WildcardTerm:
    pass


@dataclass(frozen=True)
class LitTerm:
    value: Any


Term = VarTerm | WildcardTerm | LitTerm


@dataclass(frozen=True)
class VarExpr:
    name: str


@dataclass(frozen=True)
class LitExpr:
    value: Any


@dataclass(frozen=True)
class SetLitExpr:
    elems: tuple["Expr", ...]


@dataclass(frozen=True)
class UnaryExpr:
    op: str  # "-" | "!"
    inner: "Expr"


@dataclass(frozen=True)
class BinExpr:
    op: str  # "+" | "-" | "*" | "/" | "%" | "==" | "!=" | "<" | "<=" | ">" | ">=" | "&&" | "||" | "in" | "not in"
    left: "Expr"
    right: "Expr"


@dataclass(frozen=True)
class CallExpr:
    name: str
    args: tuple["Expr", ...]


Expr = VarExpr | LitExpr | SetLitExpr | UnaryExpr | BinExpr | CallExpr


@dataclass(frozen=True)
class PosAtom:
    rel: str
    keys: tuple[Term, ...]
    val: Term | None = None


@dataclass(frozen=True)
class NegAtom:
    rel: str
    keys: tuple[Term, ...]
    val: Term | None = None


@dataclass(frozen=True)
class Filter:
    expr: Expr


@dataclass(frozen=True)
class LetBind:
    target: str
    expr: Expr


@dataclass(frozen=True)
class AggBind:
    target: str
    op: str  # count | count_distinct | sum | min | max | collect_set
    col: str | None
    rel: str
    keys: tuple[Term, ...]
    val: Term | None = None


BodyItem = PosAtom | NegAtom | Filter | LetBind | AggBind


@dataclass(frozen=True)
class Decl:
    name: str
    key_cols: tuple[tuple[str, str], ...]
    lat_col: tuple[str, str] | None = None  # (col_name, lattice_kind)
    is_output: bool = True
    set_elem_type: str = "Int"  # "Int" | "Str" for lossless normalization


@dataclass(frozen=True)
class Fact:
    rel: str
    keys: tuple[Any, ...]
    val: Any | None = None


@dataclass(frozen=True)
class Rule:
    head_rel: str
    head_keys: tuple[Expr, ...]
    head_val: Expr | None
    body: tuple[BodyItem, ...]


@dataclass(frozen=True)
class LatticeProgramIR:
    name: str
    decls: tuple[Decl, ...]
    facts: tuple[Fact, ...]
    rules: tuple[Rule, ...]
    widen_delay: int = 3
    widen_thresholds: tuple[int, ...] = ()
    narrow_iterations: int = 0
    explain_rels: tuple[str, ...] = ()

    def output_decls(self) -> list[Decl]:
        return [d for d in self.decls if d.is_output]


def _fmt_float_dsl(d: float) -> str:
    c = canon_float(d)
    s = repr(c)
    if "." not in s and "e" not in s and "E" not in s:
        s += ".0"
    return s


def _fmt_str_dsl(s: str) -> str:
    esc = s.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{esc}"'


def _emit_lit_dsl(v: Any) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return _fmt_float_dsl(v)
    if isinstance(v, str):
        return _fmt_str_dsl(v)
    if v is TOP:
        return "Top"
    if isinstance(v, PyInterval):
        if v.empty:
            return "IntervalEmpty"
        if v.lo is None and v.hi is None:
            return "iv_top()"
        if v.lo is None:
            return f"iv_le({v.hi})"
        if v.hi is None:
            return f"iv_ge({v.lo})"
        return f"iv({v.lo}, {v.hi})"
    if isinstance(v, PySet):
        elems = sorted((_untag_val(x) for x in v.items), key=semantic_sort_key)
        return "set[" + ", ".join(_emit_lit_dsl(e) for e in elems) + "]"
    raise TypeError(f"cannot emit literal: {v!r}")


def _emit_term_dsl(t: Term) -> str:
    if isinstance(t, VarTerm):
        return t.name
    if isinstance(t, WildcardTerm):
        return "_"
    if isinstance(t, LitTerm):
        return _emit_lit_dsl(t.value)
    raise TypeError(f"unknown term: {t!r}")


def _emit_expr_dsl(e: Expr) -> str:
    if isinstance(e, VarExpr):
        return e.name
    if isinstance(e, LitExpr):
        return _emit_lit_dsl(e.value)
    if isinstance(e, SetLitExpr):
        return "set[" + ", ".join(_emit_expr_dsl(x) for x in e.elems) + "]"
    if isinstance(e, UnaryExpr):
        return f"({e.op}({_emit_expr_dsl(e.inner)}))"
    if isinstance(e, BinExpr):
        return f"({_emit_expr_dsl(e.left)} {e.op} {_emit_expr_dsl(e.right)})"
    if isinstance(e, CallExpr):
        args = ", ".join(_emit_expr_dsl(a) for a in e.args)
        return f"{e.name}({args})"
    raise TypeError(f"unknown expr: {e!r}")


def _emit_atom_parts(rel: str, keys: tuple[str, ...], val: str | None) -> str:
    ks = ", ".join(keys)
    if val is None:
        return f"{rel}({ks})"
    if ks:
        return f"{rel}({ks}; {val})"
    return f"{rel}(; {val})"


def emit_latticelog(prog: LatticeProgramIR) -> str:
    lines: list[str] = []
    for d in prog.decls:
        kcols = ", ".join(f"{cn}: {ct}" for cn, ct in d.key_cols)
        if d.lat_col is None:
            lines.append(f"rel {d.name}({kcols}).")
        else:
            vn, lk = d.lat_col
            if kcols:
                lines.append(f"lat {d.name}({kcols}; {vn}: {lk}).")
            else:
                lines.append(f"lat {d.name}(; {vn}: {lk}).")
    for f in prog.facts:
        ks = tuple(_emit_lit_dsl(k) for k in f.keys)
        vs = None if f.val is None else _emit_lit_dsl(f.val)
        lines.append(_emit_atom_parts(f.rel, ks, vs) + ".")
    for r in prog.rules:
        hks = tuple(_emit_expr_dsl(k) for k in r.head_keys)
        hv = None if r.head_val is None else _emit_expr_dsl(r.head_val)
        head_s = _emit_atom_parts(r.head_rel, hks, hv)
        bparts: list[str] = []
        for b in r.body:
            if isinstance(b, PosAtom):
                bparts.append(
                    _emit_atom_parts(
                        b.rel,
                        tuple(_emit_term_dsl(t) for t in b.keys),
                        None if b.val is None else _emit_term_dsl(b.val),
                    )
                )
            elif isinstance(b, NegAtom):
                bparts.append(
                    "not "
                    + _emit_atom_parts(
                        b.rel,
                        tuple(_emit_term_dsl(t) for t in b.keys),
                        None if b.val is None else _emit_term_dsl(b.val),
                    )
                )
            elif isinstance(b, Filter):
                bparts.append(_emit_expr_dsl(b.expr))
            elif isinstance(b, LetBind):
                bparts.append(f"let {b.target} = {_emit_expr_dsl(b.expr)}")
            elif isinstance(b, AggBind):
                arg_s = "" if b.col is None else b.col
                atom_s = _emit_atom_parts(
                    b.rel,
                    tuple(_emit_term_dsl(t) for t in b.keys),
                    None if b.val is None else _emit_term_dsl(b.val),
                )
                bparts.append(f"let {b.target} = agg {b.op}({arg_s}) over {atom_s}")
            else:
                raise TypeError(f"unknown body item: {b!r}")
        lines.append(f"{head_s} :- " + ", ".join(bparts) + ".")
    return "\n".join(lines) + "\n"


# =============================================================================
# 3. Pure-Python Textbook Stratified Fixpoint Evaluator (Zero Shared Logic)
# =============================================================================


def _compute_strata(prog: LatticeProgramIR) -> list[tuple[list[str], bool]]:
    """Tarjan SCC decomposition in topological order (dependency -> dependent)."""
    rel_names = [d.name for d in prog.decls]
    deps: dict[str, set[str]] = {n: set() for n in rel_names}
    strict_deps: dict[str, set[str]] = {n: set() for n in rel_names}

    for r in prog.rules:
        for b in r.body:
            if isinstance(b, PosAtom):
                deps[r.head_rel].add(b.rel)
            elif isinstance(b, (NegAtom, AggBind)):
                deps[r.head_rel].add(b.rel)
                strict_deps[r.head_rel].add(b.rel)

    idx = 0
    indices: dict[str, int] = {}
    lowlink: dict[str, int] = {}
    on_stack: set[str] = set()
    stack: list[str] = []
    sccs: list[list[str]] = []

    def strongconnect(v: str) -> None:
        nonlocal idx
        indices[v] = idx
        lowlink[v] = idx
        idx += 1
        stack.append(v)
        on_stack.add(v)
        for w in sorted(deps[v]):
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

    for n in rel_names:
        if n not in indices:
            strongconnect(n)

    # Note: Tarjan on `head -> body` yields dependencies FIRST!
    out: list[tuple[list[str], bool]] = []
    for comp in sccs:
        comp_set = set(comp)
        for u in comp:
            for w in strict_deps[u]:
                if w in comp_set:
                    raise ValueError(f"unstratifiable cycle involving {u} -> {w}")
        is_rec = len(comp) > 1 or any(u in deps[u] for u in comp)
        out.append((comp, is_rec))
    return out


def _eval_call(name: str, args: list[Any]) -> Any:
    if name == "iv":
        return PyInterval.make(args[0], args[1])
    if name == "iv_point":
        return PyInterval.make(args[0], args[0])
    if name == "iv_empty":
        return IV_EMPTY
    if name == "iv_top":
        return IV_TOP
    if name == "iv_le":
        return PyInterval.make(None, args[0])
    if name == "iv_ge":
        return PyInterval.make(args[0], None)
    if name == "iv_lt":
        return IV_EMPTY if args[0] == INT64_MIN else PyInterval.make(None, args[0] - 1)
    if name == "iv_gt":
        return IV_EMPTY if args[0] == INT64_MAX else PyInterval.make(args[0] + 1, None)
    if name == "iv_add":
        return iv_add(args[0], args[1])
    if name == "iv_sub":
        return iv_sub(args[0], args[1])
    if name == "iv_mul":
        return iv_mul(args[0], args[1])
    if name == "iv_join":
        return iv_join(args[0], args[1])
    if name == "iv_meet":
        return iv_meet(args[0], args[1])
    if name == "iv_is_empty":
        return bool(args[0].empty)
    if name == "iv_not_empty":
        return not bool(args[0].empty)
    if name == "iv_is_bounded":
        iv = args[0]
        return (not iv.empty) and (iv.lo is not None) and (iv.hi is not None)
    if name == "iv_lo":
        iv = args[0]
        return SKIP if (iv.empty or iv.lo is None) else iv.lo
    if name == "iv_hi":
        iv = args[0]
        return SKIP if (iv.empty or iv.hi is None) else iv.hi
    if name == "iv_lo_le":
        iv, k = args[0], args[1]
        if iv.empty:
            return False
        return True if iv.lo is None else (iv.lo <= k)
    if name == "iv_hi_ge":
        iv, k = args[0], args[1]
        if iv.empty:
            return False
        return True if iv.hi is None else (iv.hi >= k)
    if name == "iv_contains":
        iv, x = args[0], args[1]
        if iv.empty:
            return False
        lo_ok = True if iv.lo is None else (x >= iv.lo)
        hi_ok = True if iv.hi is None else (x <= iv.hi)
        return lo_ok and hi_ok
    if name == "union":
        return PySet(args[0].items | args[1].items)
    if name == "intersect":
        return PySet(args[0].items & args[1].items)
    if name == "diff":
        return PySet(args[0].items - args[1].items)
    if name == "is_subset":
        return args[0].items <= args[1].items
    if name == "size":
        return len(args[0].items)
    if name == "is_top":
        return args[0] is TOP
    if name == "flat":
        return args[0]
    if name == "flat_unwrap":
        return SKIP if args[0] is TOP else args[0]
    if name in ("flat_add", "flat_sub", "flat_mul"):
        a, b = args[0], args[1]
        if name == "flat_mul" and (a is TOP or b is TOP):
            other = b if a is TOP else a
            if isinstance(other, int) and not isinstance(other, bool) and other == 0:
                return 0
            if isinstance(other, float) and other == 0.0:
                return 0.0
            return TOP
        if a is TOP or b is TOP:
            return TOP
        if isinstance(a, int) and not isinstance(a, bool):
            if name == "flat_add":
                return check_i64(a + b)
            if name == "flat_sub":
                return check_i64(a - b)
            return check_i64(a * b)
        if name == "flat_add":
            return canon_float(a + b)
        if name == "flat_sub":
            return canon_float(a - b)
        return canon_float(a * b)
    if name == "parse_int":
        return parse_int64_ascii(args[0])
    if name == "abs":
        v = args[0]
        if isinstance(v, int) and not isinstance(v, bool):
            return check_i64(-v if v < 0 else v)
        return canon_float(-v if v < 0.0 else v)
    if name == "min_val":
        a, b = args[0], args[1]
        return a if a < b else b
    if name == "max_val":
        a, b = args[0], args[1]
        return a if a > b else b
    if name == "to_float":
        return canon_float(float(args[0]))
    if name == "str_len":
        return len(args[0])
    if name == "str_concat":
        return args[0] + args[1]
    raise ValueError(f"unsupported builtin `{name}` in Python oracle")


def eval_expr_py(expr: Expr, env: dict[str, Any]) -> Any:
    if isinstance(expr, VarExpr):
        return env[expr.name]
    if isinstance(expr, LitExpr):
        return expr.value
    if isinstance(expr, SetLitExpr):
        vals: list[Any] = []
        for el in expr.elems:
            v = eval_expr_py(el, env)
            if v is SKIP:
                return SKIP
            vals.append(v)
        return PySet.of(vals)
    if isinstance(expr, UnaryExpr):
        v = eval_expr_py(expr.inner, env)
        if v is SKIP:
            return SKIP
        if expr.op == "!":
            return not bool(v)
        if expr.op == "-":
            if isinstance(v, int) and not isinstance(v, bool):
                return check_i64(-v)
            return canon_float(-v)
        raise ValueError(f"unknown unary op {expr.op}")
    if isinstance(expr, BinExpr):
        # Kleene 3VL short-circuit for && and ||
        if expr.op == "&&":
            lv = eval_expr_py(expr.left, env)
            if lv is False:
                return False
            rv = eval_expr_py(expr.right, env)
            if rv is False:
                return False
            if lv is SKIP or rv is SKIP:
                return SKIP
            return True
        if expr.op == "||":
            lv = eval_expr_py(expr.left, env)
            if lv is True:
                return True
            rv = eval_expr_py(expr.right, env)
            if rv is True:
                return True
            if lv is SKIP or rv is SKIP:
                return SKIP
            return False
        lv = eval_expr_py(expr.left, env)
        if lv is SKIP:
            return SKIP
        rv = eval_expr_py(expr.right, env)
        if rv is SKIP:
            return SKIP
        if expr.op == "==":
            return _tag_val(lv) == _tag_val(rv)
        if expr.op == "!=":
            return _tag_val(lv) != _tag_val(rv)
        if expr.op == "<":
            return lv < rv
        if expr.op == "<=":
            return lv <= rv
        if expr.op == ">":
            return lv > rv
        if expr.op == ">=":
            return lv >= rv
        if expr.op == "in":
            assert isinstance(rv, PySet)
            return _tag_val(lv) in rv.items
        if expr.op == "not in":
            assert isinstance(rv, PySet)
            return _tag_val(lv) not in rv.items
        if expr.op == "+":
            if isinstance(lv, int) and not isinstance(lv, bool):
                return check_i64(lv + rv)
            return canon_float(lv + rv)
        if expr.op == "-":
            if isinstance(lv, int) and not isinstance(lv, bool):
                return check_i64(lv - rv)
            return canon_float(lv - rv)
        if expr.op == "*":
            if isinstance(lv, int) and not isinstance(lv, bool):
                return check_i64(lv * rv)
            return canon_float(lv * rv)
        if expr.op == "/":
            if isinstance(lv, int) and not isinstance(lv, bool):
                return i64_div_trunc(lv, rv)
            if rv == 0.0:
                raise ZeroDivisionError("Float division by zero")
            return canon_float(lv / rv)
        if expr.op == "%":
            return i64_mod_trunc(lv, rv)
        raise ValueError(f"unknown binary op {expr.op}")
    if isinstance(expr, CallExpr):
        evaled: list[Any] = []
        for a in expr.args:
            v = eval_expr_py(a, env)
            if v is SKIP:
                return SKIP
            evaled.append(v)
        return _eval_call(expr.name, evaled)
    raise TypeError(f"unknown expr: {expr!r}")


def _match_terms(
    terms: tuple[Term, ...], values: tuple[Any, ...], env: dict[str, Any]
) -> dict[str, Any] | None:
    nxt = dict(env)
    for t, v in zip(terms, values):
        if isinstance(t, WildcardTerm):
            continue
        if isinstance(t, LitTerm):
            if _tag_val(t.value) != _tag_val(v):
                return None
        elif isinstance(t, VarTerm):
            if t.name in nxt:
                if _tag_val(nxt[t.name]) != _tag_val(v):
                    return None
            else:
                nxt[t.name] = v
    return nxt


def _eval_agg_for_env(
    item: AggBind,
    env: dict[str, Any],
    tables: dict[str, dict[tuple[Any, ...], Any]],
    decls: dict[str, Decl],
) -> tuple[int, Any, str, list[tuple[Any, str]]]:
    """Independently compute `(matched_count, result, result_type, group_key_typed)` for one `AggBind`."""
    tbl = tables[item.rel]
    d = decls[item.rel]
    terms = item.keys + (() if item.val is None else (item.val,))
    col_types = [ct for _, ct in d.key_cols] + (
        [] if d.lat_col is None else [_decl_val_ty(d) or lattice_col_type(d.lat_col[1])]
    )
    agg_col_idx: int | None = None
    if item.col is not None:
        for ci, t in enumerate(terms):
            if isinstance(t, VarTerm) and t.name == item.col:
                agg_col_idx = ci
                break

    group_key_typed: list[tuple[Any, str]] = []
    seen_g: set[str] = set()
    for ci, t in enumerate(terms):
        if isinstance(t, VarTerm) and t.name in env and t.name not in seen_g:
            seen_g.add(t.name)
            group_key_typed.append((env[t.name], col_types[ci]))

    matched_rows: list[tuple[tuple[Any, ...], Any]] = []
    for k_tagged, v in tbl.items():
        k_vals = tuple(_untag_val(x) for x in k_tagged)
        row_vals = k_vals if d.lat_col is None else k_vals + (v,)
        m = _match_terms(terms, row_vals, env)
        if m is not None:
            col_val = None if item.col is None else m[item.col]
            matched_rows.append((k_vals, col_val))

    matched_count = len(matched_rows)
    if item.op in ("count", "count_distinct"):
        res_ty = "Int"
    elif item.op == "collect_set":
        assert agg_col_idx is not None
        res_ty = f"Set<{col_types[agg_col_idx]}>"
    else:
        assert agg_col_idx is not None
        res_ty = col_types[agg_col_idx]

    if not matched_rows:
        if item.op in ("count", "count_distinct"):
            agg_res: Any = 0
        elif item.op == "collect_set":
            agg_res = PySet(frozenset())
        elif item.op in ("min", "max"):
            agg_res = SKIP
        elif item.op == "sum":
            assert agg_col_idx is not None
            agg_res = 0.0 if col_types[agg_col_idx] == "Float" else 0
        else:
            raise ValueError(f"unknown agg op {item.op}")
    else:
        if item.op == "count":
            agg_res = matched_count
        elif item.op == "count_distinct":
            agg_res = len({_tag_val(cv) for _, cv in matched_rows})
        elif item.op == "collect_set":
            agg_res = PySet.of([cv for _, cv in matched_rows])
        elif item.op == "sum":
            assert agg_col_idx is not None
            if col_types[agg_col_idx] == "Float":
                matched_rows.sort(
                    key=lambda kv: tuple(semantic_sort_key(x) for x in kv[0])
                )
                acc_f = 0.0
                for _, cv in matched_rows:
                    acc_f = canon_float(acc_f + cv)
                agg_res = acc_f
            else:
                # Matches engine `Int128Acc`: exact order-independent accumulation,
                # range-checked against Int64 only on the final total.
                agg_res = check_i64(sum(cv for _, cv in matched_rows))
        elif item.op == "min":
            assert agg_col_idx is not None
            raw_min = min(cv for _, cv in matched_rows)
            agg_res = canon_float(raw_min) if col_types[agg_col_idx] == "Float" else raw_min
        elif item.op == "max":
            assert agg_col_idx is not None
            raw_max = max(cv for _, cv in matched_rows)
            agg_res = canon_float(raw_max) if col_types[agg_col_idx] == "Float" else raw_max
        else:
            raise ValueError(f"unknown agg op {item.op}")

    return matched_count, agg_res, res_ty, group_key_typed


def _eval_rule_body(
    body: tuple[BodyItem, ...],
    tables: dict[str, dict[tuple[Any, ...], Any]],
    decls: dict[str, Decl],
) -> list[dict[str, Any]]:
    """Naive textbook relational evaluation of a rule body."""
    envs: list[dict[str, Any]] = [{}]
    for item in body:
        next_envs: list[dict[str, Any]] = []
        if isinstance(item, PosAtom):
            tbl = tables[item.rel]
            d = decls[item.rel]
            terms = item.keys + (() if item.val is None else (item.val,))
            for env in envs:
                for k_tagged, v in tbl.items():
                    k_vals = tuple(_untag_val(x) for x in k_tagged)
                    row_vals = k_vals if d.lat_col is None else k_vals + (v,)
                    merged = _match_terms(terms, row_vals, env)
                    if merged is not None:
                        next_envs.append(merged)
        elif isinstance(item, NegAtom):
            tbl = tables[item.rel]
            d = decls[item.rel]
            terms = item.keys + (() if item.val is None else (item.val,))
            for env in envs:
                matched_any = False
                for k_tagged, v in tbl.items():
                    k_vals = tuple(_untag_val(x) for x in k_tagged)
                    row_vals = k_vals if d.lat_col is None else k_vals + (v,)
                    if _match_terms(terms, row_vals, env) is not None:
                        matched_any = True
                        break
                if not matched_any:
                    next_envs.append(env)
        elif isinstance(item, Filter):
            for env in envs:
                res = eval_expr_py(item.expr, env)
                if res is True:
                    next_envs.append(env)
        elif isinstance(item, LetBind):
            for env in envs:
                res = eval_expr_py(item.expr, env)
                if res is SKIP:
                    continue
                if item.target in env:
                    if _tag_val(env[item.target]) == _tag_val(res):
                        next_envs.append(env)
                else:
                    nxt = dict(env)
                    nxt[item.target] = res
                    next_envs.append(nxt)
        elif isinstance(item, AggBind):
            for env in envs:
                _, agg_res, _, _ = _eval_agg_for_env(item, env, tables, decls)
                if agg_res is SKIP:
                    continue
                if item.target in env:
                    if _tag_val(env[item.target]) == _tag_val(agg_res):
                        next_envs.append(env)
                else:
                    nxt = dict(env)
                    nxt[item.target] = agg_res
                    next_envs.append(nxt)
        else:
            raise TypeError(f"unknown body item: {item!r}")
        envs = next_envs
        if not envs:
            break
    return envs


@dataclass
class OracleResult:
    tables: dict[str, dict[tuple[tuple[str, Any], ...], Any]]
    active_edb: set[tuple[str, tuple[tuple[str, Any], ...], tuple[str, Any] | None]]
    widening_applied: int
    narrowing_applied: int


def eval_program_python(prog: LatticeProgramIR, max_rounds: int = 2000) -> OracleResult:
    """Evaluate `prog` using pure-Python naive round-by-round synchronous T_P."""
    decls = {d.name: d for d in prog.decls}
    tables: dict[str, dict[tuple[tuple[str, Any], ...], Any]] = {
        d.name: {} for d in prog.decls
    }
    upgrades: dict[str, dict[tuple[tuple[str, Any], ...], int]] = {
        d.name: {} for d in prog.decls
    }
    sorted_thresholds = tuple(sorted(set(prog.widen_thresholds)))

    # Record individual EDB facts and seed EDB tables
    active_edb: set[
        tuple[str, tuple[tuple[str, Any], ...], tuple[str, Any] | None]
    ] = set()
    edb_by_rel: dict[str, list[tuple[tuple[tuple[str, Any], ...], Any]]] = {
        d.name: [] for d in prog.decls
    }
    for f in prog.facts:
        d = decls[f.rel]
        kt = tuple(_tag_val(k) for k in f.keys)
        if d.lat_col is None:
            active_edb.add((f.rel, kt, None))
            tables[f.rel][kt] = None
            edb_by_rel[f.rel].append((kt, None))
        else:
            lk = d.lat_col[1]
            v = f.val
            active_edb.add((f.rel, kt, _tag_val(v)))
            edb_by_rel[f.rel].append((kt, v))
            if kt in tables[f.rel]:
                tables[f.rel][kt] = lattice_join(lk, tables[f.rel][kt], v)
            else:
                tables[f.rel][kt] = v
                upgrades[f.rel][kt] = 0

    rules_by_rel: dict[str, list[Rule]] = {d.name: [] for d in prog.decls}
    for r in prog.rules:
        rules_by_rel[r.head_rel].append(r)

    total_widening = 0
    total_narrowing = 0

    for comp, is_rec in _compute_strata(prog):
        stratum_rules: list[Rule] = []
        for rname in comp:
            stratum_rules.extend(rules_by_rel[rname])
        if not stratum_rules:
            continue

        stratum_widened = 0
        rounds = 0
        while True:
            rounds += 1
            if rounds > max_rounds:
                raise RuntimeError(
                    f"Python oracle exceeded {max_rounds} rounds in {prog.name} stratum {comp}"
                )
            staged: dict[str, dict[tuple[tuple[str, Any], ...], Any]] = {
                rname: {} for rname in comp
            }
            for rule in stratum_rules:
                d = decls[rule.head_rel]
                envs = _eval_rule_body(rule.body, tables, decls)
                st = staged[rule.head_rel]
                for env in envs:
                    h_keys: list[Any] = []
                    skipped = False
                    for ke in rule.head_keys:
                        kv = eval_expr_py(ke, env)
                        if kv is SKIP:
                            skipped = True
                            break
                        h_keys.append(kv)
                    if skipped:
                        continue
                    kt = tuple(_tag_val(k) for k in h_keys)
                    if d.lat_col is None:
                        st[kt] = None
                    else:
                        assert rule.head_val is not None
                        hv = eval_expr_py(rule.head_val, env)
                        if hv is SKIP:
                            continue
                        lk = d.lat_col[1]
                        if kt in st:
                            st[kt] = lattice_join(lk, st[kt], hv)
                        else:
                            st[kt] = hv

            changed = False
            for rname in comp:
                d = decls[rname]
                tbl = tables[rname]
                up = upgrades[rname]
                for kt, cand in staged[rname].items():
                    if d.lat_col is None:
                        if kt not in tbl:
                            tbl[kt] = None
                            changed = True
                    else:
                        lk = d.lat_col[1]
                        if kt not in tbl:
                            tbl[kt] = cand
                            up[kt] = 0
                            changed = True
                        else:
                            old_v = tbl[kt]
                            joined = lattice_join(lk, old_v, cand)
                            if _tag_val(joined) != _tag_val(old_v):
                                if lk == "Interval":
                                    old_up = up.get(kt, 0)
                                    next_up = (
                                        old_up + 1
                                        if old_up <= prog.widen_delay
                                        else old_up
                                    )
                                    up[kt] = next_up
                                else:
                                    next_up = 0
                                if (
                                    is_rec
                                    and lk == "Interval"
                                    and next_up > prog.widen_delay
                                ):
                                    final_v = lattice_widen(
                                        lk, old_v, joined, sorted_thresholds
                                    )
                                else:
                                    final_v = joined
                                if _tag_val(final_v) != _tag_val(joined):
                                    total_widening += 1
                                    stratum_widened += 1
                                tbl[kt] = final_v
                                changed = True
            if not changed or not is_rec:
                break

        # Bounded descending narrowing phase (strictly gated on stratum_widened > 0)
        if is_rec and prog.narrow_iterations > 0 and stratum_widened > 0:
            narrow_rels = [
                rn for rn in comp if decls[rn].lat_col is not None and decls[rn].lat_col[1] == "Interval"
            ]
            if narrow_rels:
                for _step in range(prog.narrow_iterations):
                    rhs: dict[str, dict[tuple[tuple[str, Any], ...], Any]] = {
                        rn: {} for rn in narrow_rels
                    }
                    # Seed rhs from EDB
                    for rn in narrow_rels:
                        lk = decls[rn].lat_col[1]  # type: ignore[index]
                        for kt, v in edb_by_rel[rn]:
                            if kt in rhs[rn]:
                                rhs[rn][kt] = lattice_join(lk, rhs[rn][kt], v)
                            else:
                                rhs[rn][kt] = v
                    # Evaluate full T_P for rules targeting narrowable relations
                    for rule in stratum_rules:
                        if rule.head_rel not in rhs:
                            continue
                        d = decls[rule.head_rel]
                        lk = d.lat_col[1]  # type: ignore[index]
                        st = rhs[rule.head_rel]
                        for env in _eval_rule_body(rule.body, tables, decls):
                            h_keys = []
                            skipped = False
                            for ke in rule.head_keys:
                                kv = eval_expr_py(ke, env)
                                if kv is SKIP:
                                    skipped = True
                                    break
                                h_keys.append(kv)
                            if skipped:
                                continue
                            assert rule.head_val is not None
                            hv = eval_expr_py(rule.head_val, env)
                            if hv is SKIP:
                                continue
                            kt = tuple(_tag_val(k) for k in h_keys)
                            if kt in st:
                                st[kt] = lattice_join(lk, st[kt], hv)
                            else:
                                st[kt] = hv
                    # Commit descending narrowing step
                    narrow_changed = False
                    for rn in narrow_rels:
                        lk = decls[rn].lat_col[1]  # type: ignore[index]
                        tbl = tables[rn]
                        for kt, rhs_v in rhs[rn].items():
                            if kt not in tbl:
                                continue
                            old_v = tbl[kt]
                            if _tag_val(old_v) == _tag_val(rhs_v) or not lattice_leq(
                                lk, rhs_v, old_v
                            ):
                                continue
                            nv = lattice_narrow(lk, old_v, rhs_v)
                            if _tag_val(nv) != _tag_val(old_v):
                                tbl[kt] = nv
                                total_narrowing += 1
                                narrow_changed = True
                    if not narrow_changed:
                        break

    return OracleResult(
        tables=tables,
        active_edb=active_edb,
        widening_applied=total_widening,
        narrowing_applied=total_narrowing,
    )


# =============================================================================
# 4. Normalization & Lossless Table Comparator
# =============================================================================


def _decode_eval_cell(raw: Any, col_ty: str, set_elem_type: str = "Int") -> Any:
    if col_ty == "Int":
        return int(raw)
    if col_ty == "Float":
        return canon_float(float(raw))
    if col_ty == "Bool":
        return bool(raw)
    if col_ty == "Str":
        return str(raw)
    if col_ty == "Flat<Int>":
        return TOP if raw == "Top" else int(raw)
    if col_ty == "Set":
        assert isinstance(raw, list)
        return PySet.of([_decode_eval_cell(x, set_elem_type) for x in raw])
    if col_ty == "Interval":
        if raw == "IntervalEmpty":
            return IV_EMPTY
        assert isinstance(raw, str) and raw.startswith("[") and raw.endswith("]")
        lo_s, hi_s = raw[1:-1].split(", ")
        lo = None if lo_s == "-inf" else int(lo_s)
        hi = None if hi_s == "+inf" else int(hi_s)
        return PyInterval.make(lo, hi)
    raise ValueError(f"unsupported col type: {col_ty}")


def decode_latticelog_table(
    decl: Decl, rows_json: list[list[Any]]
) -> dict[tuple[tuple[str, Any], ...], Any]:
    out: dict[tuple[tuple[str, Any], ...], Any] = {}
    klen = len(decl.key_cols)
    val_ty = None
    if decl.lat_col is not None:
        lk = decl.lat_col[1]
        val_ty = "Flat<Int>" if lk == "Flat<Int>" else lattice_col_type(lk)
    for row in rows_json:
        kt = tuple(
            _tag_val(_decode_eval_cell(row[i], decl.key_cols[i][1], decl.set_elem_type))
            for i in range(klen)
        )
        if val_ty is None:
            out[kt] = None
        else:
            out[kt] = _decode_eval_cell(row[klen], val_ty, decl.set_elem_type)
    return out


def compare_tables(
    decls: list[Decl],
    ll_tables: dict[str, dict[tuple[tuple[str, Any], ...], Any]],
    py_tables: dict[str, dict[tuple[tuple[str, Any], ...], Any]],
) -> list[dict[str, Any]]:
    diffs: list[dict[str, Any]] = []
    for d in decls:
        lt = ll_tables.get(d.name, {})
        pt = py_tables.get(d.name, {})
        lkeys = set(lt.keys())
        pkeys = set(pt.keys())
        missing = sorted(pkeys - lkeys, key=repr)
        extra = sorted(lkeys - pkeys, key=repr)
        val_diffs: list[dict[str, str]] = []
        for k in sorted(lkeys & pkeys, key=repr):
            if d.lat_col is not None and _tag_val(lt[k]) != _tag_val(pt[k]):
                val_diffs.append(
                    {"key": repr(k), "latticelog": repr(lt[k]), "python": repr(pt[k])}
                )
        if missing or extra or val_diffs:
            diffs.append(
                {
                    "rel": d.name,
                    "missing_in_latticelog": [repr(k) for k in missing[:5]],
                    "extra_in_latticelog": [repr(k) for k in extra[:5]],
                    "value_mismatches": val_diffs[:5],
                }
            )
    return diffs


# =============================================================================
# 5. Pure-Python Independent JSON Proof DAG Mathematical Verifier
# =============================================================================


def _encode_explain_key_cell(v: Any) -> Any:
    if isinstance(v, bool):
        return v
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return canon_float(v)
    if isinstance(v, str):
        return v
    raise TypeError(f"unsupported explain key cell: {v!r}")


def decode_proof_value(j: Any, ty: str, set_elem_type: str = "Int") -> Any:
    """Decode `explain_json` encoded value (AsString Int64, $interval, $top, Set)."""
    if ty.startswith("Set<") and ty.endswith(">"):
        inner_ty = ty[4:-1]
        if not isinstance(j, list):
            raise ValueError(f"expected JSON array for {ty}, got {j!r}")
        return PySet.of([decode_proof_value(x, inner_ty, set_elem_type) for x in j])
    if ty == "Int":
        if isinstance(j, bool) or not isinstance(j, (int, str)):
            raise ValueError(f"expected Int string/number, got {j!r}")
        return int(j)
    if ty == "Float":
        if isinstance(j, bool) or not isinstance(j, (int, float)):
            raise ValueError(f"expected Float number, got {j!r}")
        return canon_float(float(j))
    if ty == "Bool":
        if not isinstance(j, bool):
            raise ValueError(f"expected Bool, got {j!r}")
        return j
    if ty == "Str":
        if not isinstance(j, str):
            raise ValueError(f"expected Str, got {j!r}")
        return j
    if ty == "Flat<Int>":
        if isinstance(j, dict) and j.get("$top") is True and len(j) == 1:
            return TOP
        if isinstance(j, bool) or not isinstance(j, (int, str)):
            raise ValueError(f"expected Flat<Int> value or {{$top: true}}, got {j!r}")
        return int(j)
    if ty == "Set":
        if not isinstance(j, list):
            raise ValueError(f"expected JSON array for Set, got {j!r}")
        return PySet.of([decode_proof_value(x, set_elem_type) for x in j])
    if ty == "Interval":
        if not isinstance(j, dict) or "$interval" not in j:
            raise ValueError(f"expected $interval object, got {j!r}")
        iv = j["$interval"]
        if iv == "empty":
            return IV_EMPTY
        if not isinstance(iv, dict):
            raise ValueError(f"expected $interval bounds object, got {iv!r}")
        lo_raw = iv.get("lo")
        hi_raw = iv.get("hi")
        lo = None if lo_raw is None else decode_proof_value(lo_raw, "Int")
        hi = None if hi_raw is None else decode_proof_value(hi_raw, "Int")
        return PyInterval.make(lo, hi)
    raise ValueError(f"unsupported proof value type: {ty}")


def _decl_val_ty(decl: Decl) -> str | None:
    if decl.lat_col is None:
        return None
    lk = decl.lat_col[1]
    return "Flat<Int>" if lk == "Flat<Int>" else lattice_col_type(lk)


def _decode_proof_key(decl: Decl, key_json: list[Any]) -> tuple[tuple[str, Any], ...]:
    if len(key_json) != len(decl.key_cols):
        raise ValueError(
            f"key arity mismatch for {decl.name}: expected {len(decl.key_cols)}, got {len(key_json)}"
        )
    return tuple(
        _tag_val(decode_proof_value(key_json[i], decl.key_cols[i][1], decl.set_elem_type))
        for i in range(len(decl.key_cols))
    )


def verify_proof_dag(
    dag: Any,
    expected_rel: str,
    expected_key: tuple[tuple[str, Any], ...],
    expected_val: Any,
    prog: LatticeProgramIR,
    oracle: OracleResult,
    type_counts: dict[str, int] | None = None,
    neg_reason_counts: dict[str, int] | None = None,
) -> tuple[int, list[str]]:
    """Mathematically verify an exported Proof DAG JSON in pure Python.

    Verifies:
    - Contiguous node IDs `0 .. n-1`, root identity, and strict topological order (`0 <= child < parent`).
    - `EdbFact` membership in `oracle.active_edb`.
    - `RuleDerivation` full rule-body back-calculation: `rule_id` bounds, premise unification,
      non-narrowed premise monotonicity (`premise <= final`), `NegAtom` witness alignment,
      `Filter` / `LetBind` re-evaluation, `AggBind` independent recomputation (`op`, `rel`,
      `group_key`, `matched_count`, `result`), and exact head re-derivation (`head_keys`, `head_val`).
    - `LatticeJoin` `(rel, key)` identity and recomputed join value.
    - `Widened` `(rel, key)` identity, `join(prev, trigger) == joined`, strict extensiveness,
      and exact threshold widening recomputation.
    - `Narrowed` `(rel, key)` identity, sandwich law (`rhs <= narrowed < prior`), and exact
      narrowing recomputation.
    - `NegatedAbsence` arity, schema validity, and 3-state consistency (`absent_in_stratum`,
      `bottom_value`, `value_mismatch`).

    Returns `(nodes_verified, errors)`.
    """
    errs: list[str] = []
    if not isinstance(dag, dict):
        return 0, [f"Proof DAG is not a JSON object: {type(dag).__name__}"]
    if dag.get("version") != 1:
        errs.append(f"Proof DAG version != 1: {dag.get('version')!r}")
    root_id = dag.get("root")
    nodes = dag.get("nodes")
    if not isinstance(root_id, int) or isinstance(root_id, bool):
        return 0, errs + [f"Invalid root id: {root_id!r}"]
    if not isinstance(nodes, dict):
        return 0, errs + ["Missing `nodes` object in Proof DAG"]

    n_nodes = len(nodes)
    expected_ids = {str(i) for i in range(n_nodes)}
    if set(nodes.keys()) != expected_ids:
        errs.append(
            f"Non-contiguous Proof DAG node keys: got {sorted(nodes.keys())[:10]}"
        )
    if root_id < 0 or root_id >= n_nodes or str(root_id) not in nodes:
        return 0, errs + [f"Root id {root_id} out of range (n={n_nodes})"]

    decls = {d.name: d for d in prog.decls}
    sorted_thresholds = tuple(sorted(set(prog.widen_thresholds)))

    # Mark nodes lying underneath any `Narrowed` node (historical widened premises
    # legitimately exceed final narrowed table values because narrowing contracts them).
    under_narrowed: set[int] = set()
    nstack: list[int] = []
    for nid in range(n_nodes):
        raw = nodes.get(str(nid))
        if isinstance(raw, dict) and raw.get("type") == "Narrowed":
            for fld in ("prior_node", "rhs_node"):
                cid = raw.get(fld)
                if isinstance(cid, int) and not isinstance(cid, bool):
                    nstack.append(cid)
    while nstack:
        cur = nstack.pop()
        if cur in under_narrowed:
            continue
        under_narrowed.add(cur)
        craw = nodes.get(str(cur))
        if not isinstance(craw, dict):
            continue
        for list_fld in ("premises", "inputs"):
            xs = craw.get(list_fld)
            if isinstance(xs, list):
                for cid in xs:
                    if isinstance(cid, int) and not isinstance(cid, bool):
                        nstack.append(cid)
        for fld in ("prev_node", "trigger_node", "prior_node", "rhs_node"):
            cid = craw.get(fld)
            if isinstance(cid, int) and not isinstance(cid, bool):
                nstack.append(cid)

    # Pre-decode (rel, key_tuple, val_or_None) for every value-bearing node
    node_info: dict[int, tuple[str, tuple[tuple[str, Any], ...], Any]] = {}
    for nid in range(n_nodes):
        raw = nodes.get(str(nid))
        if not isinstance(raw, dict):
            errs.append(f"Missing or non-object node #{nid}")
            continue
        ntype = raw.get("type")
        if ntype == "NegatedAbsence":
            continue
        if ntype == "RuleDerivation":
            head = raw.get("head")
            if not isinstance(head, dict):
                errs.append(f"Node #{nid} RuleDerivation missing head object")
                continue
            rname = head.get("rel")
            kraw = head.get("key")
            vraw = head.get("value")
            has_vraw = "value" in head
        elif ntype == "Widened":
            rname = raw.get("rel")
            kraw = raw.get("key")
            vraw = raw.get("widened_value")
            has_vraw = "widened_value" in raw
        elif ntype == "Narrowed":
            rname = raw.get("rel")
            kraw = raw.get("key")
            vraw = raw.get("narrowed_value")
            has_vraw = "narrowed_value" in raw
        elif ntype in ("EdbFact", "LatticeJoin"):
            rname = raw.get("rel")
            kraw = raw.get("key")
            vraw = raw.get("value")
            has_vraw = "value" in raw
        else:
            errs.append(f"Node #{nid} has unknown type `{ntype!r}`")
            continue

        if not isinstance(rname, str) or rname not in decls or not isinstance(kraw, list):
            errs.append(f"Node #{nid} has unknown rel `{rname!r}` or invalid key")
            continue
        d = decls[rname]
        vty = _decl_val_ty(d)
        if vty is None and has_vraw and vraw is not None:
            errs.append(f"Node #{nid} non-lattice rel `{rname}` unexpectedly carries value")
            continue
        if vty is not None and not has_vraw:
            errs.append(f"Node #{nid} lattice rel `{rname}` missing value")
            continue
        try:
            kt = _decode_proof_key(d, kraw)
            val = None if vty is None else decode_proof_value(vraw, vty, d.set_elem_type)
        except (ValueError, TypeError) as exc:
            errs.append(f"Node #{nid} failed to decode tuple for `{rname}`: {exc}")
            continue
        node_info[nid] = (rname, kt, val)

    # 1. Root identity check
    if root_id not in node_info:
        errs.append(f"Root node #{root_id} has no decoded tuple")
    else:
        rr, rk, rv = node_info[root_id]
        exp_v_tag = None if expected_val is None else _tag_val(expected_val)
        got_v_tag = None if rv is None else _tag_val(rv)
        if rr != expected_rel or rk != expected_key or got_v_tag != exp_v_tag:
            errs.append(
                f"Root mismatch: expected=({expected_rel}, {expected_key}, {expected_val!r}) "
                f"got=({rr}, {rk}, {rv!r})"
            )

    def check_child(parent_id: int, child_id: Any, role: str) -> int | None:
        if not isinstance(child_id, int) or isinstance(child_id, bool):
            errs.append(f"Node #{parent_id} {role} is not int: {child_id!r}")
            return None
        if child_id < 0 or child_id >= parent_id or str(child_id) not in nodes:
            errs.append(
                f"DAG topological order violation: parent=#{parent_id} -> {role}=#{child_id}"
            )
            return None
        return child_id

    # 2. Node-by-node mathematical verification
    for nid in range(n_nodes):
        raw = nodes.get(str(nid))
        if not isinstance(raw, dict):
            continue
        ntype = raw.get("type")
        if isinstance(ntype, str) and type_counts is not None:
            type_counts[ntype] = type_counts.get(ntype, 0) + 1

        if ntype == "EdbFact":
            if nid in node_info:
                rname, kt, val = node_info[nid]
                vtag = None if val is None else _tag_val(val)
                if (rname, kt, vtag) not in oracle.active_edb:
                    errs.append(
                        f"Node #{nid} EdbFact ({rname}, {kt}, {val!r}) not in active EDB"
                    )

        elif ntype == "RuleDerivation":
            raw_premises = raw.get("premises")
            raw_negations = raw.get("negations")
            raw_aggs = raw.get("aggregates")
            if not isinstance(raw_premises, list):
                errs.append(f"Node #{nid} RuleDerivation missing premises list")
                raw_premises = []
            if not isinstance(raw_negations, list):
                errs.append(f"Node #{nid} RuleDerivation missing negations list")
                raw_negations = []
            if not isinstance(raw_aggs, list):
                errs.append(f"Node #{nid} RuleDerivation missing aggregates list")
                raw_aggs = []

            valid_premises: list[int] = []
            for p in raw_premises:
                cid = check_child(nid, p, "premise")
                if cid is not None:
                    valid_premises.append(cid)
            valid_negations: list[int] = []
            for n in raw_negations:
                cid = check_child(nid, n, "negation")
                if cid is not None:
                    valid_negations.append(cid)

            rule_id = raw.get("rule_id")
            if (
                not isinstance(rule_id, int)
                or isinstance(rule_id, bool)
                or rule_id < 0
                or rule_id >= len(prog.rules)
            ):
                errs.append(
                    f"Node #{nid} RuleDerivation rule_id out of range: {rule_id!r} (rules={len(prog.rules)})"
                )
                continue

            if nid not in node_info:
                continue

            rule = prog.rules[rule_id]
            head_rel, head_key, head_val = node_info[nid]
            if head_rel != rule.head_rel:
                errs.append(
                    f"Node #{nid} RuleDerivation head rel `{head_rel}` != rule[{rule_id}].head_rel `{rule.head_rel}`"
                )
                continue

            exp_pos = [b for b in rule.body if isinstance(b, PosAtom)]
            exp_neg = [b for b in rule.body if isinstance(b, NegAtom)]
            exp_agg = [b for b in rule.body if isinstance(b, AggBind)]

            shape_ok = True
            if len(raw_premises) != len(exp_pos):
                errs.append(
                    f"Node #{nid} RuleDerivation premise count {len(raw_premises)} != rule[{rule_id}] PosAtom count {len(exp_pos)}"
                )
                shape_ok = False
            if len(raw_negations) != len(exp_neg):
                errs.append(
                    f"Node #{nid} RuleDerivation negation count {len(raw_negations)} != rule[{rule_id}] NegAtom count {len(exp_neg)}"
                )
                shape_ok = False
            if len(raw_aggs) != len(exp_agg):
                errs.append(
                    f"Node #{nid} RuleDerivation aggregate count {len(raw_aggs)} != rule[{rule_id}] AggBind count {len(exp_agg)}"
                )
                shape_ok = False
            if (
                not shape_ok
                or len(valid_premises) != len(raw_premises)
                or len(valid_negations) != len(raw_negations)
            ):
                continue

            # Independently back-calculate rule body -> head from premise & witness nodes
            env: dict[str, Any] = {}
            pos_i = 0
            neg_i = 0
            agg_i = 0
            body_ok = True
            for item in rule.body:
                if isinstance(item, PosAtom):
                    pid = valid_premises[pos_i]
                    pos_i += 1
                    if pid not in node_info:
                        errs.append(
                            f"Node #{nid} RuleDerivation premise #{pid} missing decoded tuple"
                        )
                        body_ok = False
                        break
                    prel, pkey, pval = node_info[pid]
                    if prel != item.rel:
                        errs.append(
                            f"Node #{nid} RuleDerivation premise #{pid} rel `{prel}` != PosAtom rel `{item.rel}`"
                        )
                        body_ok = False
                        break
                    pd = decls[prel]
                    pk_vals = tuple(_untag_val(x) for x in pkey)
                    prow_vals = pk_vals if pd.lat_col is None else pk_vals + (pval,)
                    pterms = item.keys + (() if item.val is None else (item.val,))
                    merged = _match_terms(pterms, prow_vals, env)
                    if merged is None:
                        errs.append(
                            f"Node #{nid} RuleDerivation premise #{pid} ({prel}, {prow_vals!r}) "
                            f"fails to unify with PosAtom under env={env!r}"
                        )
                        body_ok = False
                        break
                    env = merged
                    # Stale-premise soundness check for non-narrowed derivations
                    if nid not in under_narrowed:
                        ptbl = oracle.tables[prel]
                        if pkey not in ptbl:
                            errs.append(
                                f"Node #{nid} RuleDerivation non-narrowed premise #{pid} "
                                f"({prel}, {pkey}) absent from final table"
                            )
                            body_ok = False
                            break
                        if pd.lat_col is not None and not lattice_leq(
                            pd.lat_col[1], pval, ptbl[pkey]
                        ):
                            errs.append(
                                f"Node #{nid} RuleDerivation premise #{pid} value {pval!r} "
                                f"exceeds final table value {ptbl[pkey]!r} in `{prel}`"
                            )
                            body_ok = False
                            break

                elif isinstance(item, NegAtom):
                    neg_id = valid_negations[neg_i]
                    neg_i += 1
                    nraw = nodes.get(str(neg_id))
                    if not isinstance(nraw, dict) or nraw.get("type") != "NegatedAbsence":
                        errs.append(
                            f"Node #{nid} RuleDerivation negation #{neg_id} is not NegatedAbsence"
                        )
                        body_ok = False
                        break
                    if nraw.get("rel") != item.rel:
                        errs.append(
                            f"Node #{nid} RuleDerivation negation #{neg_id} rel `{nraw.get('rel')!r}` != `{item.rel}`"
                        )
                        body_ok = False
                        break
                    nd = decls[item.rel]
                    nkpat = nraw.get("key_pattern")
                    if not isinstance(nkpat, list) or len(nkpat) != len(nd.key_cols):
                        errs.append(
                            f"Node #{nid} RuleDerivation negation #{neg_id} key_pattern arity mismatch"
                        )
                        body_ok = False
                        break
                    for ci, kt_term in enumerate(item.keys):
                        pat_cell = nkpat[ci]
                        if isinstance(kt_term, WildcardTerm):
                            if pat_cell != "_":
                                errs.append(
                                    f"Node #{nid} RuleDerivation negation #{neg_id} col {ci} expected `_`, got {pat_cell!r}"
                                )
                                body_ok = False
                                break
                        else:
                            exp_c = env[kt_term.name] if isinstance(kt_term, VarTerm) else kt_term.value
                            if pat_cell == "_":
                                errs.append(
                                    f"Node #{nid} RuleDerivation negation #{neg_id} col {ci} unexpectedly wildcarded"
                                )
                                body_ok = False
                                break
                            try:
                                got_c = decode_proof_value(
                                    pat_cell, nd.key_cols[ci][1], nd.set_elem_type
                                )
                            except (ValueError, TypeError) as exc:
                                errs.append(
                                    f"Node #{nid} RuleDerivation negation #{neg_id} col {ci} decode error: {exc}"
                                )
                                body_ok = False
                                break
                            if _tag_val(got_c) != _tag_val(exp_c):
                                errs.append(
                                    f"Node #{nid} RuleDerivation negation #{neg_id} col {ci} "
                                    f"key_pattern={got_c!r} != bound={exp_c!r}"
                                )
                                body_ok = False
                                break
                    if not body_ok:
                        break
                    # Check val_pattern alignment for lattice negations
                    if item.val is None or isinstance(item.val, WildcardTerm):
                        if "val_pattern" in nraw and nraw.get("val_pattern") is not None:
                            errs.append(
                                f"Node #{nid} RuleDerivation negation #{neg_id} unexpectedly carries val_pattern"
                            )
                            body_ok = False
                            break
                    else:
                        nvty = _decl_val_ty(nd)
                        assert nvty is not None
                        exp_nv = env[item.val.name] if isinstance(item.val, VarTerm) else item.val.value
                        if "val_pattern" not in nraw:
                            errs.append(
                                f"Node #{nid} RuleDerivation negation #{neg_id} missing val_pattern"
                            )
                            body_ok = False
                            break
                        try:
                            got_nv = decode_proof_value(
                                nraw.get("val_pattern"), nvty, nd.set_elem_type
                            )
                        except (ValueError, TypeError) as exc:
                            errs.append(
                                f"Node #{nid} RuleDerivation negation #{neg_id} val_pattern decode error: {exc}"
                            )
                            body_ok = False
                            break
                        if _tag_val(got_nv) != _tag_val(exp_nv):
                            errs.append(
                                f"Node #{nid} RuleDerivation negation #{neg_id} val_pattern={got_nv!r} != {exp_nv!r}"
                            )
                            body_ok = False
                            break
                    # Independently confirm negation holds in final table
                    nterms = item.keys + (() if item.val is None else (item.val,))
                    for nk_tagged, nv in oracle.tables[item.rel].items():
                        nk_vals = tuple(_untag_val(x) for x in nk_tagged)
                        nrow_vals = nk_vals if nd.lat_col is None else nk_vals + (nv,)
                        if _match_terms(nterms, nrow_vals, env) is not None:
                            errs.append(
                                f"Node #{nid} RuleDerivation negated atom `{item.rel}` contradicted by row {nrow_vals!r}"
                            )
                            body_ok = False
                            break
                    if not body_ok:
                        break

                elif isinstance(item, Filter):
                    try:
                        fres = eval_expr_py(item.expr, env)
                    except Exception as exc:
                        errs.append(
                            f"Node #{nid} RuleDerivation filter evaluation error: {exc}"
                        )
                        body_ok = False
                        break
                    if fres is not True:
                        errs.append(
                            f"Node #{nid} RuleDerivation filter did not evaluate to True (got {fres!r})"
                        )
                        body_ok = False
                        break

                elif isinstance(item, LetBind):
                    try:
                        lres = eval_expr_py(item.expr, env)
                    except Exception as exc:
                        errs.append(
                            f"Node #{nid} RuleDerivation let `{item.target}` evaluation error: {exc}"
                        )
                        body_ok = False
                        break
                    if lres is SKIP:
                        errs.append(
                            f"Node #{nid} RuleDerivation let `{item.target}` evaluated to Skip"
                        )
                        body_ok = False
                        break
                    if item.target in env:
                        if _tag_val(env[item.target]) != _tag_val(lres):
                            errs.append(
                                f"Node #{nid} RuleDerivation let `{item.target}`={lres!r} != existing {env[item.target]!r}"
                            )
                            body_ok = False
                            break
                    else:
                        env = dict(env)
                        env[item.target] = lres

                elif isinstance(item, AggBind):
                    agg = raw_aggs[agg_i]
                    agg_i += 1
                    if not isinstance(agg, dict):
                        errs.append(f"Node #{nid} malformed aggregate summary")
                        body_ok = False
                        break
                    aop = agg.get("op")
                    arel = agg.get("rel")
                    mc = agg.get("matched_count")
                    gk = agg.get("group_key")
                    if aop != item.op or arel != item.rel:
                        errs.append(
                            f"Node #{nid} RuleDerivation agg summary ({aop!r}, {arel!r}) != ({item.op!r}, {item.rel!r})"
                        )
                        body_ok = False
                        break
                    if (
                        not isinstance(mc, int)
                        or isinstance(mc, bool)
                        or mc < 0
                        or not isinstance(gk, list)
                    ):
                        errs.append(f"Node #{nid} invalid aggregate summary: {agg!r}")
                        body_ok = False
                        break
                    try:
                        recomp_cnt, recomp_res, res_ty, exp_gk = _eval_agg_for_env(
                            item, env, oracle.tables, decls
                        )
                    except Exception as exc:
                        errs.append(
                            f"Node #{nid} RuleDerivation agg recomputation error: {exc}"
                        )
                        body_ok = False
                        break
                    if recomp_res is SKIP:
                        errs.append(
                            f"Node #{nid} RuleDerivation agg `{item.op}` over `{item.rel}` evaluated to Skip"
                        )
                        body_ok = False
                        break
                    if mc != recomp_cnt:
                        errs.append(
                            f"Node #{nid} RuleDerivation agg matched_count={mc} != recomputed={recomp_cnt}"
                        )
                        body_ok = False
                        break
                    if len(gk) != len(exp_gk):
                        errs.append(
                            f"Node #{nid} RuleDerivation agg group_key len={len(gk)} != expected={len(exp_gk)}"
                        )
                        body_ok = False
                        break
                    ad = decls[item.rel]
                    for gi, (g_raw, (exp_gv, g_ty)) in enumerate(zip(gk, exp_gk)):
                        try:
                            got_gv = decode_proof_value(g_raw, g_ty, ad.set_elem_type)
                        except (ValueError, TypeError) as exc:
                            errs.append(
                                f"Node #{nid} RuleDerivation agg group_key[{gi}] decode error: {exc}"
                            )
                            body_ok = False
                            break
                        if _tag_val(got_gv) != _tag_val(exp_gv):
                            errs.append(
                                f"Node #{nid} RuleDerivation agg group_key[{gi}]={got_gv!r} != {exp_gv!r}"
                            )
                            body_ok = False
                            break
                    if not body_ok:
                        break
                    if "result" not in agg:
                        errs.append(f"Node #{nid} RuleDerivation agg summary missing `result`")
                        body_ok = False
                        break
                    try:
                        got_ares = decode_proof_value(
                            agg.get("result"), res_ty, ad.set_elem_type
                        )
                    except (ValueError, TypeError) as exc:
                        errs.append(
                            f"Node #{nid} RuleDerivation agg result decode error: {exc}"
                        )
                        body_ok = False
                        break
                    if _tag_val(got_ares) != _tag_val(recomp_res):
                        errs.append(
                            f"Node #{nid} RuleDerivation agg result={got_ares!r} != recomputed={recomp_res!r}"
                        )
                        body_ok = False
                        break
                    if item.target in env:
                        if _tag_val(env[item.target]) != _tag_val(recomp_res):
                            errs.append(
                                f"Node #{nid} RuleDerivation agg target `{item.target}`={recomp_res!r} != existing {env[item.target]!r}"
                            )
                            body_ok = False
                            break
                    else:
                        env = dict(env)
                        env[item.target] = recomp_res

            if body_ok:
                # Re-derive head keys and head lattice value and assert exact match
                recomp_keys: list[tuple[str, Any]] = []
                head_ok = True
                for ke in rule.head_keys:
                    try:
                        kv = eval_expr_py(ke, env)
                    except Exception as exc:
                        errs.append(
                            f"Node #{nid} RuleDerivation head key evaluation error: {exc}"
                        )
                        head_ok = False
                        break
                    if kv is SKIP:
                        errs.append(
                            f"Node #{nid} RuleDerivation head key evaluated to Skip"
                        )
                        head_ok = False
                        break
                    recomp_keys.append(_tag_val(kv))
                if head_ok:
                    if tuple(recomp_keys) != head_key:
                        errs.append(
                            f"Node #{nid} RuleDerivation head key mismatch: "
                            f"recomputed={tuple(recomp_keys)!r} != claimed={head_key!r}"
                        )
                    if rule.head_val is not None:
                        try:
                            recomp_val = eval_expr_py(rule.head_val, env)
                        except Exception as exc:
                            errs.append(
                                f"Node #{nid} RuleDerivation head value evaluation error: {exc}"
                            )
                        else:
                            if recomp_val is SKIP:
                                errs.append(
                                    f"Node #{nid} RuleDerivation head value evaluated to Skip"
                                )
                            elif head_val is None or _tag_val(recomp_val) != _tag_val(head_val):
                                errs.append(
                                    f"Node #{nid} RuleDerivation head value mismatch: "
                                    f"recomputed={recomp_val!r} != claimed={head_val!r}"
                                )
                    elif head_val is not None:
                        errs.append(
                            f"Node #{nid} RuleDerivation unexpected head value {head_val!r} on rel `{head_rel}`"
                        )

        elif ntype == "LatticeJoin":
            ins = raw.get("inputs")
            if not isinstance(ins, list) or len(ins) < 2:
                errs.append(f"Node #{nid} LatticeJoin requires >= 2 inputs, got {ins!r}")
                continue
            valid_ins: list[int] = []
            for inp in ins:
                cid = check_child(nid, inp, "join_input")
                if cid is not None:
                    valid_ins.append(cid)
            if nid in node_info and len(valid_ins) == len(ins):
                rname, kt, claimed_val = node_info[nid]
                d = decls[rname]
                if d.lat_col is None:
                    errs.append(f"Node #{nid} LatticeJoin on non-lattice rel `{rname}`")
                    continue
                lk = d.lat_col[1]
                child_vals: list[Any] = []
                for cid in valid_ins:
                    if cid not in node_info:
                        errs.append(f"Node #{nid} LatticeJoin child #{cid} missing tuple")
                        break
                    cr, ck, cv = node_info[cid]
                    if cr != rname or ck != kt:
                        errs.append(
                            f"Node #{nid} LatticeJoin child #{cid} tuple ({cr}, {ck}) != ({rname}, {kt})"
                        )
                    child_vals.append(cv)
                if len(child_vals) == len(valid_ins):
                    recomputed = child_vals[0]
                    for cv in child_vals[1:]:
                        recomputed = lattice_join(lk, recomputed, cv)
                    if _tag_val(recomputed) != _tag_val(claimed_val):
                        errs.append(
                            f"Node #{nid} LatticeJoin value mismatch: recomputed={recomputed!r} "
                            f"!= claimed={claimed_val!r} from {child_vals!r}"
                        )

        elif ntype == "Widened":
            pn = check_child(nid, raw.get("prev_node"), "prev_node")
            tn = check_child(nid, raw.get("trigger_node"), "trigger_node")
            if nid not in node_info:
                continue
            rname, kt, wv = node_info[nid]
            d = decls[rname]
            if d.lat_col is None:
                errs.append(f"Node #{nid} Widened on non-lattice rel `{rname}`")
                continue
            lk = d.lat_col[1]
            vty = _decl_val_ty(d)
            assert vty is not None
            try:
                pv = decode_proof_value(raw.get("prev_value"), vty, d.set_elem_type)
                tv = decode_proof_value(raw.get("trigger_value"), vty, d.set_elem_type)
                jv = decode_proof_value(raw.get("joined_value"), vty, d.set_elem_type)
            except (ValueError, TypeError) as exc:
                errs.append(f"Node #{nid} Widened value decode error: {exc}")
                continue
            if pn is not None:
                if pn not in node_info:
                    errs.append(f"Node #{nid} Widened prev_node #{pn} missing tuple")
                else:
                    pr, pk, pnv = node_info[pn]
                    if pr != rname or pk != kt:
                        errs.append(
                            f"Node #{nid} Widened prev_node #{pn} tuple ({pr}, {pk}) != ({rname}, {kt})"
                        )
                    if _tag_val(pnv) != _tag_val(pv):
                        errs.append(f"Node #{nid} Widened prev_node value != prev_value")
            if tn is not None:
                if tn not in node_info:
                    errs.append(f"Node #{nid} Widened trigger_node #{tn} missing tuple")
                else:
                    tr, tk, tnv = node_info[tn]
                    if tr != rname or tk != kt:
                        errs.append(
                            f"Node #{nid} Widened trigger_node #{tn} tuple ({tr}, {tk}) != ({rname}, {kt})"
                        )
                    if _tag_val(tnv) != _tag_val(tv):
                        errs.append(f"Node #{nid} Widened trigger_node value != trigger_value")
            rejoined = lattice_join(lk, pv, tv)
            if _tag_val(rejoined) != _tag_val(jv):
                errs.append(
                    f"Node #{nid} Widened join(prev, trigger)={rejoined!r} != joined_value={jv!r}"
                )
            if not lattice_leq(lk, pv, jv) or not lattice_leq(lk, jv, wv) or _tag_val(jv) == _tag_val(wv):
                errs.append(
                    f"Node #{nid} Widened violates strict extensiveness: prev={pv!r}, joined={jv!r}, widened={wv!r}"
                )
            expected_w = lattice_widen(lk, pv, jv, sorted_thresholds)
            if _tag_val(expected_w) != _tag_val(wv):
                errs.append(
                    f"Node #{nid} Widened value {wv!r} != threshold widen {expected_w!r}"
                )

        elif ntype == "Narrowed":
            pn = check_child(nid, raw.get("prior_node"), "prior_node")
            rn = check_child(nid, raw.get("rhs_node"), "rhs_node")
            if nid not in node_info:
                continue
            rname, kt, nv = node_info[nid]
            d = decls[rname]
            if d.lat_col is None:
                errs.append(f"Node #{nid} Narrowed on non-lattice rel `{rname}`")
                continue
            lk = d.lat_col[1]
            vty = _decl_val_ty(d)
            assert vty is not None
            try:
                pv = decode_proof_value(raw.get("prior_value"), vty, d.set_elem_type)
                rv = decode_proof_value(raw.get("rhs_value"), vty, d.set_elem_type)
            except (ValueError, TypeError) as exc:
                errs.append(f"Node #{nid} Narrowed value decode error: {exc}")
                continue
            if pn is not None:
                if pn not in node_info:
                    errs.append(f"Node #{nid} Narrowed prior_node #{pn} missing tuple")
                else:
                    pr, pk, pnv = node_info[pn]
                    if pr != rname or pk != kt:
                        errs.append(
                            f"Node #{nid} Narrowed prior_node #{pn} tuple ({pr}, {pk}) != ({rname}, {kt})"
                        )
                    if _tag_val(pnv) != _tag_val(pv):
                        errs.append(f"Node #{nid} Narrowed prior_node value != prior_value")
            if rn is not None:
                if rn not in node_info:
                    errs.append(f"Node #{nid} Narrowed rhs_node #{rn} missing tuple")
                else:
                    rr2, rk2, rnv = node_info[rn]
                    if rr2 != rname or rk2 != kt:
                        errs.append(
                            f"Node #{nid} Narrowed rhs_node #{rn} tuple ({rr2}, {rk2}) != ({rname}, {kt})"
                        )
                    if _tag_val(rnv) != _tag_val(rv):
                        errs.append(f"Node #{nid} Narrowed rhs_node value != rhs_value")
            # Sandwich law: rhs <= narrowed <= prior AND strict tightening narrowed != prior
            if (
                not lattice_leq(lk, rv, nv)
                or not lattice_leq(lk, nv, pv)
                or _tag_val(nv) == _tag_val(pv)
            ):
                errs.append(
                    f"Node #{nid} Narrowed violates sandwich law rhs <= narrowed < prior: "
                    f"rhs={rv!r}, narrowed={nv!r}, prior={pv!r}"
                )
            expected_n = lattice_narrow(lk, pv, rv)
            if _tag_val(expected_n) != _tag_val(nv):
                errs.append(
                    f"Node #{nid} Narrowed value {nv!r} != narrow(prior, rhs)={expected_n!r}"
                )

        elif ntype == "NegatedAbsence":
            nrel = raw.get("rel")
            kpat = raw.get("key_pattern")
            reason = raw.get("reason")
            if (
                not isinstance(nrel, str)
                or nrel not in decls
                or not isinstance(kpat, list)
                or not isinstance(reason, str)
            ):
                errs.append(f"Node #{nid} malformed NegatedAbsence: {raw!r}")
                continue
            d = decls[nrel]
            if len(kpat) != len(d.key_cols):
                errs.append(
                    f"Node #{nid} NegatedAbsence key_pattern arity mismatch for `{nrel}`: "
                    f"expected {len(d.key_cols)}, got {len(kpat)}"
                )
                continue
            if neg_reason_counts is not None:
                neg_reason_counts[reason] = neg_reason_counts.get(reason, 0) + 1
            tbl = oracle.tables[nrel]

            decoded_pat: list[tuple[str, Any] | None] = []
            pat_ok = True
            for i, pat in enumerate(kpat):
                if pat == "_":
                    decoded_pat.append(None)
                else:
                    try:
                        decoded_pat.append(
                            _tag_val(
                                decode_proof_value(pat, d.key_cols[i][1], d.set_elem_type)
                            )
                        )
                    except (ValueError, TypeError) as exc:
                        errs.append(
                            f"Node #{nid} NegatedAbsence key_pattern[{i}] decode error: {exc}"
                        )
                        pat_ok = False
                        break
            if not pat_ok:
                continue

            def matches_pat(kt: tuple[tuple[str, Any], ...]) -> bool:
                for i, dp in enumerate(decoded_pat):
                    if dp is not None and kt[i] != dp:
                        return False
                return True

            if reason == "absent_in_stratum":
                if any(matches_pat(kt) for kt in tbl):
                    errs.append(
                        f"Node #{nid} NegatedAbsence(absent_in_stratum) contradicted: matching tuple exists in {nrel}"
                    )
            elif reason == "bottom_value":
                if d.lat_col is None:
                    errs.append(
                        f"Node #{nid} NegatedAbsence(bottom_value) invalid on non-lattice rel `{nrel}`"
                    )
                elif any(matches_pat(kt) for kt in tbl):
                    errs.append(
                        f"Node #{nid} NegatedAbsence(bottom_value) contradicted: key exists in {nrel}"
                    )
            elif reason == "value_mismatch":
                vty = _decl_val_ty(d)
                if vty is None:
                    errs.append(
                        f"Node #{nid} NegatedAbsence(value_mismatch) invalid on non-lattice rel `{nrel}`"
                    )
                elif any(dp is None for dp in decoded_pat):
                    errs.append(
                        f"Node #{nid} NegatedAbsence(value_mismatch) cannot use wildcard key_pattern"
                    )
                else:
                    try:
                        exp_v = decode_proof_value(raw.get("expected"), vty, d.set_elem_type)
                        act_v = decode_proof_value(raw.get("actual"), vty, d.set_elem_type)
                    except (ValueError, TypeError) as exc:
                        errs.append(
                            f"Node #{nid} NegatedAbsence(value_mismatch) value decode error: {exc}"
                        )
                        continue
                    if "val_pattern" in raw and raw.get("val_pattern") is not None:
                        try:
                            vp_v = decode_proof_value(
                                raw.get("val_pattern"), vty, d.set_elem_type
                            )
                        except (ValueError, TypeError) as exc:
                            errs.append(
                                f"Node #{nid} NegatedAbsence(value_mismatch) val_pattern decode error: {exc}"
                            )
                            continue
                        if _tag_val(vp_v) != _tag_val(exp_v):
                            errs.append(
                                f"Node #{nid} NegatedAbsence(value_mismatch) val_pattern={vp_v!r} != expected={exp_v!r}"
                            )
                    kt = tuple(dp for dp in decoded_pat if dp is not None)
                    if kt not in tbl:
                        errs.append(
                            f"Node #{nid} NegatedAbsence(value_mismatch) key missing in final table {nrel}"
                        )
                    else:
                        final_v = tbl[kt]
                        if _tag_val(final_v) != _tag_val(act_v):
                            errs.append(
                                f"Node #{nid} NegatedAbsence(value_mismatch) actual={act_v!r} != final={final_v!r}"
                            )
                        if _tag_val(final_v) == _tag_val(exp_v):
                            errs.append(
                                f"Node #{nid} NegatedAbsence(value_mismatch) expected==actual ({exp_v!r})"
                            )
            else:
                errs.append(f"Node #{nid} unknown NegatedAbsence reason `{reason}`")

    return n_nodes, errs


# =============================================================================
# 6. 25 Handcrafted 64-bit Extreme Edge Cases
# =============================================================================


def _iv_edge_prog(
    name: str,
    facts_a: list[tuple[str, PyInterval]],
    facts_b: list[tuple[str, PyInterval]],
    op: str,
) -> LatticeProgramIR:
    return LatticeProgramIR(
        name=name,
        decls=(
            Decl("A", (("k", "Str"),), ("v", "Interval"), is_output=False),
            Decl("B", (("k", "Str"),), ("v", "Interval"), is_output=False),
            Decl("Out", (("k", "Str"),), ("v", "Interval"), is_output=True),
        ),
        facts=tuple(Fact("A", (k,), v) for k, v in facts_a)
        + tuple(Fact("B", (k,), v) for k, v in facts_b),
        rules=(
            Rule(
                "Out",
                (VarExpr("k"),),
                CallExpr(op, (VarExpr("a"), VarExpr("b"))),
                (
                    PosAtom("A", (VarTerm("k"),), VarTerm("a")),
                    PosAtom("B", (VarTerm("k"),), VarTerm("b")),
                ),
            ),
        ),
        explain_rels=("Out",),
    )


def build_handcrafted_corpus() -> list[LatticeProgramIR]:
    """25 extreme 64-bit, lattice, widening/narrowing, agg, Kleene 3VL & proof cases."""
    cases: list[LatticeProgramIR] = []

    # E01: INT64_MIN * -1 outward saturation -> [INT64_MAX, +inf]
    cases.append(
        _iv_edge_prog(
            "E01_iv_mul_min_neg1",
            [("k", PyInterval.make(INT64_MIN, INT64_MIN))],
            [("k", PyInterval.make(-1, -1))],
            "iv_mul",
        )
    )
    # E02: INT64_MIN * 2 outward saturation -> [-inf, INT64_MIN]
    cases.append(
        _iv_edge_prog(
            "E02_iv_mul_min_two",
            [("k", PyInterval.make(INT64_MIN, INT64_MIN))],
            [("k", PyInterval.make(2, 2))],
            "iv_mul",
        )
    )
    # E03: INT64_MAX * 2 outward saturation -> [INT64_MAX, +inf]
    cases.append(
        _iv_edge_prog(
            "E03_iv_mul_max_two",
            [("k", PyInterval.make(INT64_MAX, INT64_MAX))],
            [("k", PyInterval.make(2, 2))],
            "iv_mul",
        )
    )
    # E04: [INT64_MIN, INT64_MAX] * [-1, 1] -> [-inf, +inf]
    cases.append(
        _iv_edge_prog(
            "E04_iv_mul_full_signed",
            [("k", PyInterval.make(INT64_MIN, INT64_MAX))],
            [("k", PyInterval.make(-1, 1))],
            "iv_mul",
        )
    )
    # E05: 0 * +-inf == 0 absorption (all sign combinations)
    cases.append(
        _iv_edge_prog(
            "E05_iv_mul_zero_inf",
            [
                ("z_top", PyInterval.make(0, 0)),
                ("top_z", IV_TOP),
                ("z_neg", PyInterval.make(0, 0)),
                ("pos_z", PyInterval.make(5, None)),
                ("neg_inf_mul_neg", PyInterval.make(None, -2)),
            ],
            [
                ("z_top", IV_TOP),
                ("top_z", PyInterval.make(0, 0)),
                ("z_neg", PyInterval.make(None, -1)),
                ("pos_z", PyInterval.make(0, 0)),
                ("neg_inf_mul_neg", PyInterval.make(None, -3)),
            ],
            "iv_mul",
        )
    )
    # E06: iv_add 64-bit overflow boundaries (both positive & negative outward saturation)
    cases.append(
        _iv_edge_prog(
            "E06_iv_add_64bit_sat",
            [
                ("max_p1", PyInterval.make(INT64_MAX, INT64_MAX)),
                ("min_m1", PyInterval.make(INT64_MIN, INT64_MIN)),
                ("max_min", PyInterval.make(INT64_MAX, INT64_MAX)),
                ("half_pos", PyInterval.make((1 << 62), (1 << 62))),
            ],
            [
                ("max_p1", PyInterval.make(1, 1)),
                ("min_m1", PyInterval.make(-1, -1)),
                ("max_min", PyInterval.make(INT64_MIN, INT64_MIN)),
                ("half_pos", PyInterval.make((1 << 62), (1 << 62))),
            ],
            "iv_add",
        )
    )
    # E07: iv_sub 64-bit overflow boundaries (0 - INT64_MIN, MIN - 1, MAX - (-1))
    cases.append(
        _iv_edge_prog(
            "E07_iv_sub_64bit_sat",
            [
                ("zero_minus_min", PyInterval.make(0, 0)),
                ("min_minus_1", PyInterval.make(INT64_MIN, INT64_MIN)),
                ("max_minus_neg1", PyInterval.make(INT64_MAX, INT64_MAX)),
                ("min_minus_max", PyInterval.make(INT64_MIN, INT64_MIN)),
            ],
            [
                ("zero_minus_min", PyInterval.make(INT64_MIN, INT64_MIN)),
                ("min_minus_1", PyInterval.make(1, 1)),
                ("max_minus_neg1", PyInterval.make(-1, -1)),
                ("min_minus_max", PyInterval.make(INT64_MAX, INT64_MAX)),
            ],
            "iv_sub",
        )
    )
    # E08: IntervalEmpty absorption across add/sub/mul/meet and identity for join
    cases.append(
        LatticeProgramIR(
            name="E08_iv_empty_absorption",
            decls=(
                Decl("A", (("k", "Str"),), ("v", "Interval"), is_output=False),
                Decl("Res", (("k", "Str"),), ("v", "Interval"), is_output=True),
            ),
            facts=(
                Fact("A", ("x",), PyInterval.make(10, 20)),
                Fact("A", ("e",), IV_EMPTY),
            ),
            rules=(
                Rule(
                    "Res",
                    (LitExpr("add_e"),),
                    CallExpr("iv_add", (VarExpr("v"), LitExpr(IV_EMPTY))),
                    (PosAtom("A", (LitTerm("x"),), VarTerm("v")),),
                ),
                Rule(
                    "Res",
                    (LitExpr("sub_e"),),
                    CallExpr("iv_sub", (LitExpr(IV_EMPTY), VarExpr("v"))),
                    (PosAtom("A", (LitTerm("x"),), VarTerm("v")),),
                ),
                Rule(
                    "Res",
                    (LitExpr("mul_e"),),
                    CallExpr("iv_mul", (VarExpr("v"), LitExpr(IV_EMPTY))),
                    (PosAtom("A", (LitTerm("x"),), VarTerm("v")),),
                ),
                Rule(
                    "Res",
                    (LitExpr("meet_disjoint"),),
                    CallExpr("iv_meet", (VarExpr("v"), CallExpr("iv", (LitExpr(25), LitExpr(30))))),
                    (PosAtom("A", (LitTerm("x"),), VarTerm("v")),),
                ),
                Rule(
                    "Res",
                    (LitExpr("join_e"),),
                    CallExpr("iv_join", (VarExpr("v"), LitExpr(IV_EMPTY))),
                    (PosAtom("A", (LitTerm("x"),), VarTerm("v")),),
                ),
            ),
            explain_rels=("Res",),
        )
    )
    # E09: Exact sqrt(2^63) boundary (3037000499^2 fits, 3037000500^2 overflows)
    cases.append(
        _iv_edge_prog(
            "E09_iv_mul_sqrt_2_63_boundary",
            [
                ("fits", PyInterval.make(-3037000499, 3037000499)),
                ("ovf", PyInterval.make(3037000500, 3037000500)),
                ("neg_ovf", PyInterval.make(-3037000500, -3037000500)),
                ("mix_ovf", PyInterval.make(-3037000500, 3037000499)),
            ],
            [
                ("fits", PyInterval.make(-3037000499, 3037000499)),
                ("ovf", PyInterval.make(3037000500, 3037000500)),
                ("neg_ovf", PyInterval.make(3037000500, 3037000500)),
                ("mix_ovf", PyInterval.make(3037000500, 3037000500)),
            ],
            "iv_mul",
        )
    )
    # E10: Exact 2^62 * (-2) == INT64_MIN (no spurious overflow!) vs 2^62 * 2 -> [MAX, +inf]
    cases.append(
        _iv_edge_prog(
            "E10_iv_mul_exact_min_boundary",
            [
                ("exact_min", PyInterval.make(1 << 62, 1 << 62)),
                ("ovf_max", PyInterval.make(1 << 62, 1 << 62)),
                ("exact_neg_min", PyInterval.make(-(1 << 62), -(1 << 62))),
            ],
            [
                ("exact_min", PyInterval.make(-2, -2)),
                ("ovf_max", PyInterval.make(2, 2)),
                ("exact_neg_min", PyInterval.make(2, 2)),
            ],
            "iv_mul",
        )
    )
    # E11: iv_lt(INT64_MIN), iv_gt(INT64_MAX), iv_lo/iv_hi Kleene Skip
    cases.append(
        LatticeProgramIR(
            name="E11_iv_bounds_skip_and_extremes",
            decls=(
                Decl("Seed", (("k", "Str"),), ("v", "Interval"), is_output=False),
                Decl("Bounds", (("k", "Str"), ("lo", "Int"), ("hi", "Int")), is_output=True),
                Decl("Ex", (("k", "Str"),), ("v", "Interval"), is_output=True),
            ),
            facts=(
                Fact("Seed", ("bounded",), PyInterval.make(INT64_MIN, INT64_MAX)),
                Fact("Seed", ("top",), IV_TOP),
                Fact("Seed", ("empty",), IV_EMPTY),
                Fact("Seed", ("half",), PyInterval.make(None, 42)),
            ),
            rules=(
                Rule(
                    "Bounds",
                    (VarExpr("k"), VarExpr("lo"), VarExpr("hi")),
                    None,
                    (
                        PosAtom("Seed", (VarTerm("k"),), VarTerm("v")),
                        LetBind("lo", CallExpr("iv_lo", (VarExpr("v"),))),
                        LetBind("hi", CallExpr("iv_hi", (VarExpr("v"),))),
                    ),
                ),
                Rule(
                    "Ex",
                    (LitExpr("lt_min"),),
                    CallExpr("iv_lt", (LitExpr(INT64_MIN),)),
                    (PosAtom("Seed", (LitTerm("bounded"),), WildcardTerm()),),
                ),
                Rule(
                    "Ex",
                    (LitExpr("gt_max"),),
                    CallExpr("iv_gt", (LitExpr(INT64_MAX),)),
                    (PosAtom("Seed", (LitTerm("bounded"),), WildcardTerm()),),
                ),
                Rule(
                    "Ex",
                    (LitExpr("lt_max"),),
                    CallExpr("iv_lt", (LitExpr(INT64_MAX),)),
                    (PosAtom("Seed", (LitTerm("bounded"),), WildcardTerm()),),
                ),
                Rule(
                    "Ex",
                    (LitExpr("gt_min"),),
                    CallExpr("iv_gt", (LitExpr(INT64_MIN),)),
                    (PosAtom("Seed", (LitTerm("bounded"),), WildcardTerm()),),
                ),
            ),
            explain_rels=("Bounds", "Ex"),
        )
    )
    # E12: Multi-table mutually recursive Interval threshold widening + narrowing + Proof DAG!
    cases.append(
        LatticeProgramIR(
            name="E12_mutual_rec_widen_thresholds_narrow",
            decls=(
                Decl("Even", (("k", "Str"),), ("r", "Interval"), is_output=True),
                Decl("Odd", (("k", "Str"),), ("r", "Interval"), is_output=True),
            ),
            facts=(Fact("Even", ("i",), PyInterval.make(0, 0)),),
            rules=(
                Rule(
                    "Odd",
                    (VarExpr("k"),),
                    CallExpr(
                        "iv_add",
                        (
                            CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_le", (LitExpr(19),)))),
                            CallExpr("iv", (LitExpr(1), LitExpr(1))),
                        ),
                    ),
                    (PosAtom("Even", (VarTerm("k"),), VarTerm("r")),),
                ),
                Rule(
                    "Even",
                    (VarExpr("k"),),
                    CallExpr(
                        "iv_add",
                        (
                            CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_le", (LitExpr(19),)))),
                            CallExpr("iv", (LitExpr(1), LitExpr(1))),
                        ),
                    ),
                    (PosAtom("Odd", (VarTerm("k"),), VarTerm("r")),),
                ),
            ),
            widen_delay=2,
            widen_thresholds=(-100, 0, 10, 50, 100),
            narrow_iterations=4,
            explain_rels=("Even", "Odd"),
        )
    )
    # E13: Descending negative loop with negative 64-bit thresholds + narrowing
    cases.append(
        LatticeProgramIR(
            name="E13_negative_widen_thresholds_narrow",
            decls=(Decl("Down", (("k", "Int"),), ("r", "Interval"), is_output=True),),
            facts=(Fact("Down", (1,), PyInterval.make(0, 0)),),
            rules=(
                Rule(
                    "Down",
                    (VarExpr("k"),),
                    CallExpr(
                        "iv_sub",
                        (
                            CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_ge", (LitExpr(-24),)))),
                            CallExpr("iv", (LitExpr(1), LitExpr(1))),
                        ),
                    ),
                    (PosAtom("Down", (VarTerm("k"),), VarTerm("r")),),
                ),
            ),
            widen_delay=1,
            widen_thresholds=(INT64_MIN, -1000, -50, -10, 0),
            narrow_iterations=3,
            explain_rels=("Down",),
        )
    )
    # E14: widen_delay=0 immediate widening + narrowing contraction
    cases.append(
        LatticeProgramIR(
            name="E14_widen_delay_zero_narrow",
            decls=(Decl("Loop", (("k", "Str"),), ("r", "Interval"), is_output=True),),
            facts=(Fact("Loop", ("x",), PyInterval.make(0, 0)),),
            rules=(
                Rule(
                    "Loop",
                    (VarExpr("k"),),
                    CallExpr(
                        "iv_add",
                        (
                            CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_le", (LitExpr(7),)))),
                            CallExpr("iv", (LitExpr(1), LitExpr(1))),
                        ),
                    ),
                    (PosAtom("Loop", (VarTerm("k"),), VarTerm("r")),),
                ),
            ),
            widen_delay=0,
            widen_thresholds=(),
            narrow_iterations=3,
            explain_rels=("Loop",),
        )
    )
    # E15: Min<Int> cyclic SSSP with >2^53 weights + LatticeJoin proof verification
    big_base = 9_007_199_254_740_993
    cases.append(
        LatticeProgramIR(
            name="E15_min_int_64bit_sssp",
            decls=(
                Decl("Edge", (("u", "Str"), ("v", "Str"), ("w", "Int")), is_output=False),
                Decl("Dist", (("n", "Str"),), ("d", "Min<Int>"), is_output=True),
            ),
            facts=(
                Fact("Edge", ("a", "b", 10)),
                Fact("Edge", ("b", "c", 5)),
                Fact("Edge", ("a", "c", 100)),
                Fact("Edge", ("c", "a", 1)),
                Fact("Edge", ("c", "d", 7)),
                Fact("Dist", ("a",), big_base),
                Fact("Dist", ("c",), big_base + 50),
            ),
            rules=(
                Rule(
                    "Dist",
                    (VarExpr("v"),),
                    BinExpr("+", VarExpr("d"), VarExpr("w")),
                    (
                        PosAtom("Dist", (VarTerm("u"),), VarTerm("d")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"), VarTerm("w"))),
                    ),
                ),
            ),
            explain_rels=("Dist",),
        )
    )
    # E16: Max<Int> DAG longest path with large negative 64-bit values
    cases.append(
        LatticeProgramIR(
            name="E16_max_int_64bit_dag",
            decls=(
                Decl("Edge", (("u", "Int"), ("v", "Int"), ("w", "Int")), is_output=False),
                Decl("Best", (("n", "Int"),), ("s", "Max<Int>"), is_output=True),
            ),
            facts=(
                Fact("Edge", (0, 1, 5000000000)),
                Fact("Edge", (0, 2, 1000000000)),
                Fact("Edge", (1, 3, 2000000000)),
                Fact("Edge", (2, 3, 8000000000)),
                Fact("Best", (0,), -9_007_199_254_740_995),
            ),
            rules=(
                Rule(
                    "Best",
                    (VarExpr("v"),),
                    BinExpr("+", VarExpr("s"), VarExpr("w")),
                    (
                        PosAtom("Best", (VarTerm("u"),), VarTerm("s")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"), VarTerm("w"))),
                    ),
                ),
            ),
            explain_rels=("Best",),
        )
    )
    # E17: Min<Float> and Max<Float> with -0.0 canonicalization
    cases.append(
        LatticeProgramIR(
            name="E17_min_max_float_neg_zero",
            decls=(
                Decl("Obs", (("k", "Str"), ("x", "Float")), is_output=False),
                Decl("LoF", (("k", "Str"),), ("v", "Min<Float>"), is_output=True),
                Decl("HiF", (("k", "Str"),), ("v", "Max<Float>"), is_output=True),
            ),
            facts=(
                Fact("Obs", ("a", -0.0)),
                Fact("Obs", ("a", 2.5)),
                Fact("Obs", ("a", -1.25)),
                Fact("Obs", ("b", -0.0)),
                Fact("Obs", ("b", 0.0)),
            ),
            rules=(
                Rule("LoF", (VarExpr("k"),), VarExpr("x"), (PosAtom("Obs", (VarTerm("k"), VarTerm("x"))),)),
                Rule("HiF", (VarExpr("k"),), VarExpr("x"), (PosAtom("Obs", (VarTerm("k"), VarTerm("x"))),)),
            ),
            explain_rels=("LoF", "HiF"),
        )
    )
    # E18: BoolOr and BoolAnd recursive propagation + stratified not
    cases.append(
        LatticeProgramIR(
            name="E18_bool_or_and_recursive",
            decls=(
                Decl("Edge", (("u", "Int"), ("v", "Int")), is_output=False),
                Decl("AnyHot", (("n", "Int"),), ("b", "BoolOr"), is_output=True),
                Decl("AllOk", (("n", "Int"),), ("b", "BoolAnd"), is_output=True),
                Decl("ColdOk", (("n", "Int"),), is_output=True),
            ),
            facts=(
                Fact("Edge", (0, 1)),
                Fact("Edge", (1, 2)),
                Fact("Edge", (2, 0)),
                Fact("AnyHot", (0,), False),
                Fact("AnyHot", (1,), True),
                Fact("AnyHot", (3,), False),
                Fact("AllOk", (0,), True),
                Fact("AllOk", (1,), True),
                Fact("AllOk", (2,), False),
                Fact("AllOk", (3,), True),
            ),
            rules=(
                Rule(
                    "AnyHot",
                    (VarExpr("v"),),
                    VarExpr("b"),
                    (
                        PosAtom("AnyHot", (VarTerm("u"),), VarTerm("b")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"))),
                    ),
                ),
                Rule(
                    "AllOk",
                    (VarExpr("v"),),
                    VarExpr("b"),
                    (
                        PosAtom("AllOk", (VarTerm("u"),), VarTerm("b")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"))),
                    ),
                ),
                Rule(
                    "ColdOk",
                    (VarExpr("n"),),
                    None,
                    (
                        PosAtom("AllOk", (VarTerm("n"),), LitTerm(True)),
                        NegAtom("AnyHot", (VarTerm("n"),), LitTerm(True)),
                    ),
                ),
            ),
            explain_rels=("AnyHot", "AllOk", "ColdOk"),
        )
    )
    # E19: Flat<Int> constant propagation including flat_mul(Top, 0) == 0 & flat_unwrap Skip
    cases.append(
        LatticeProgramIR(
            name="E19_flat_int_mul_zero_absorb",
            decls=(
                Decl("Env", (("k", "Str"),), ("v", "Flat<Int>"), is_output=True),
                Decl("MulZ", (("k", "Str"),), ("v", "Flat<Int>"), is_output=True),
                Decl("Add5", (("k", "Str"),), ("v", "Flat<Int>"), is_output=True),
                Decl("Exact", (("k", "Str"), ("n", "Int")), is_output=True),
            ),
            facts=(
                Fact("Env", ("conflict",), 10),
                Fact("Env", ("conflict",), 20),
                Fact("Env", ("const",), 7),
                Fact("Env", ("const",), 7),
            ),
            rules=(
                Rule(
                    "MulZ",
                    (VarExpr("k"),),
                    CallExpr("flat_mul", (VarExpr("v"), LitExpr(0))),
                    (PosAtom("Env", (VarTerm("k"),), VarTerm("v")),),
                ),
                Rule(
                    "MulZ",
                    (LitExpr("rev_zero"),),
                    CallExpr("flat_mul", (LitExpr(0), VarExpr("v"))),
                    (PosAtom("Env", (LitTerm("conflict"),), VarTerm("v")),),
                ),
                Rule(
                    "Add5",
                    (VarExpr("k"),),
                    CallExpr("flat_add", (VarExpr("v"), LitExpr(5))),
                    (PosAtom("Env", (VarTerm("k"),), VarTerm("v")),),
                ),
                Rule(
                    "Exact",
                    (VarExpr("k"), VarExpr("n")),
                    None,
                    (
                        PosAtom("Env", (VarTerm("k"),), VarTerm("v")),
                        LetBind("n", CallExpr("flat_unwrap", (VarExpr("v"),))),
                    ),
                ),
            ),
            explain_rels=("Env", "MulZ", "Add5", "Exact"),
        )
    )
    # E20: SetUnion recursive propagation + union/intersect/diff/is_subset/size + in/not in
    cases.append(
        LatticeProgramIR(
            name="E20_setunion_ops_and_predicates",
            decls=(
                Decl("Edge", (("u", "Str"), ("v", "Str")), is_output=False),
                Decl("Tags", (("n", "Str"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
                Decl("Summary", (("n", "Str"), ("sz", "Int"), ("sub", "Bool")), is_output=True),
                Decl("Filtered", (("n", "Str"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
            ),
            facts=(
                Fact("Edge", ("a", "b")),
                Fact("Edge", ("b", "c")),
                Fact("Edge", ("c", "a")),
                Fact("Tags", ("a",), PySet.of([1, 2])),
                Fact("Tags", ("b",), PySet.of([2, 3])),
                Fact("Tags", ("d",), PySet.of([10])),
            ),
            rules=(
                Rule(
                    "Tags",
                    (VarExpr("v"),),
                    VarExpr("s"),
                    (
                        PosAtom("Tags", (VarTerm("u"),), VarTerm("s")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"))),
                    ),
                ),
                Rule(
                    "Summary",
                    (VarExpr("n"), CallExpr("size", (VarExpr("s"),)), CallExpr("is_subset", (LitExpr(PySet.of([1, 2])), VarExpr("s")))),
                    None,
                    (PosAtom("Tags", (VarTerm("n"),), VarTerm("s")),),
                ),
                Rule(
                    "Filtered",
                    (VarExpr("n"),),
                    CallExpr(
                        "union",
                        (
                            CallExpr("diff", (VarExpr("s"), LitExpr(PySet.of([2])))),
                            CallExpr("intersect", (VarExpr("s"), LitExpr(PySet.of([3, 10])))),
                        ),
                    ),
                    (
                        PosAtom("Tags", (VarTerm("n"),), VarTerm("s")),
                        Filter(BinExpr("not in", LitExpr(99), VarExpr("s"))),
                    ),
                ),
            ),
            explain_rels=("Tags", "Summary", "Filtered"),
        )
    )
    # E21: All 6 aggregations over non-empty AND empty groups
    cases.append(
        LatticeProgramIR(
            name="E21_all6_aggs_empty_groups",
            decls=(
                Decl("Grp", (("g", "Str"),), is_output=False),
                Decl("Item", (("g", "Str"), ("id", "Int"), ("v", "Int")), is_output=False),
                Decl("Stats", (("g", "Str"), ("c", "Int"), ("cd", "Int"), ("s", "Int")), is_output=True),
                Decl("Collected", (("g", "Str"),), ("bag", "SetUnion"), is_output=True, set_elem_type="Int"),
                Decl("MinMax", (("g", "Str"), ("lo", "Int"), ("hi", "Int")), is_output=True),
            ),
            facts=(
                Fact("Grp", ("g1",)),
                Fact("Grp", ("g128_cancel",)),
                Fact("Grp", ("g_max_cancel",)),
                Fact("Grp", ("empty",)),
                Fact("Item", ("g1", 1, 10)),
                Fact("Item", ("g1", 2, 10)),
                Fact("Item", ("g1", 3, -5)),
                Fact("Item", ("g1", 4, 20)),
                Fact("Item", ("g128_cancel", 1, INT64_MIN)),
                Fact("Item", ("g128_cancel", 2, INT64_MIN)),
                Fact("Item", ("g128_cancel", 3, INT64_MAX)),
                Fact("Item", ("g128_cancel", 4, INT64_MAX)),
                Fact("Item", ("g_max_cancel", 1, INT64_MAX)),
                Fact("Item", ("g_max_cancel", 2, 1)),
                Fact("Item", ("g_max_cancel", 3, -1)),
            ),
            rules=(
                Rule(
                    "Stats",
                    (VarExpr("g"), VarExpr("c"), VarExpr("cd"), VarExpr("s")),
                    None,
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("c", "count", None, "Item", (VarTerm("g"), VarTerm("i0"), VarTerm("v0"))),
                        AggBind("cd", "count_distinct", "v1", "Item", (VarTerm("g"), VarTerm("i1"), VarTerm("v1"))),
                        AggBind("s", "sum", "v2", "Item", (VarTerm("g"), VarTerm("i2"), VarTerm("v2"))),
                    ),
                ),
                Rule(
                    "Collected",
                    (VarExpr("g"),),
                    VarExpr("bag"),
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("bag", "collect_set", "v3", "Item", (VarTerm("g"), VarTerm("i3"), VarTerm("v3"))),
                    ),
                ),
                Rule(
                    "MinMax",
                    (VarExpr("g"), VarExpr("lo"), VarExpr("hi")),
                    None,
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("lo", "min", "v4", "Item", (VarTerm("g"), VarTerm("i4"), VarTerm("v4"))),
                        AggBind("hi", "max", "v5", "Item", (VarTerm("g"), VarTerm("i5"), VarTerm("v5"))),
                    ),
                ),
            ),
            explain_rels=("Stats", "Collected", "MinMax"),
        )
    )
    # E22: Stratified `not` triggering ALL 3 NegatedAbsence reasons (absent_in_stratum, bottom_value, value_mismatch)
    cases.append(
        LatticeProgramIR(
            name="E22_negated_absence_all3_reasons",
            decls=(
                Decl("Cand", (("k", "Str"),), is_output=False),
                Decl("Blk", (("k", "Str"),), is_output=False),
                Decl("Score", (("k", "Str"),), ("v", "Min<Int>"), is_output=False),
                Decl("NotBlk", (("k", "Str"),), is_output=True),
                Decl("NoScore", (("k", "Str"),), is_output=True),
                Decl("NotZero", (("k", "Str"),), is_output=True),
            ),
            facts=(
                Fact("Cand", ("a",)),
                Fact("Cand", ("b",)),
                Fact("Cand", ("c",)),
                Fact("Blk", ("a",)),
                Fact("Score", ("a",), 0),
                Fact("Score", ("b",), 5),
            ),
            rules=(
                Rule(
                    "NotBlk",
                    (VarExpr("k"),),
                    None,
                    (PosAtom("Cand", (VarTerm("k"),)), NegAtom("Blk", (VarTerm("k"),))),
                ),
                Rule(
                    "NoScore",
                    (VarExpr("k"),),
                    None,
                    (PosAtom("Cand", (VarTerm("k"),)), NegAtom("Score", (VarTerm("k"),), WildcardTerm())),
                ),
                Rule(
                    "NotZero",
                    (VarExpr("k"),),
                    None,
                    (PosAtom("Cand", (VarTerm("k"),)), NegAtom("Score", (VarTerm("k"),), LitTerm(0))),
                ),
            ),
            explain_rels=("NotBlk", "NoScore", "NotZero"),
        )
    )
    # E23: Kleene 3VL Skip truth table (Skip || true == true, Skip && false == false, !Skip == Skip)
    cases.append(
        LatticeProgramIR(
            name="E23_kleene_3vl_skip_truth_table",
            decls=(
                Decl("Row", (("k", "Str"), ("s", "Str"), ("flag", "Bool")), is_output=False),
                Decl("OrPass", (("k", "Str"),), is_output=True),
                Decl("AndPass", (("k", "Str"),), is_output=True),
                Decl("NotPass", (("k", "Str"),), is_output=True),
            ),
            facts=(
                Fact("Row", ("ok_t", "10", True)),
                Fact("Row", ("ok_f", "10", False)),
                Fact("Row", ("bad_t", "nope", True)),
                Fact("Row", ("bad_f", "nope", False)),
            ),
            rules=(
                Rule(
                    "OrPass",
                    (VarExpr("k"),),
                    None,
                    (
                        PosAtom("Row", (VarTerm("k"), VarTerm("s"), VarTerm("flag"))),
                        Filter(
                            BinExpr(
                                "||",
                                BinExpr(">", CallExpr("parse_int", (VarExpr("s"),)), LitExpr(5)),
                                VarExpr("flag"),
                            )
                        ),
                    ),
                ),
                Rule(
                    "AndPass",
                    (VarExpr("k"),),
                    None,
                    (
                        PosAtom("Row", (VarTerm("k"), VarTerm("s"), VarTerm("flag"))),
                        Filter(
                            UnaryExpr(
                                "!",
                                BinExpr(
                                    "&&",
                                    BinExpr(">", CallExpr("parse_int", (VarExpr("s"),)), LitExpr(5)),
                                    VarExpr("flag"),
                                ),
                            )
                        ),
                    ),
                ),
                Rule(
                    "NotPass",
                    (VarExpr("k"),),
                    None,
                    (
                        PosAtom("Row", (VarTerm("k"), VarTerm("s"), VarTerm("flag"))),
                        Filter(
                            UnaryExpr(
                                "!",
                                BinExpr("<", CallExpr("parse_int", (VarExpr("s"),)), LitExpr(0)),
                            )
                        ),
                    ),
                ),
            ),
            explain_rels=("OrPass", "AndPass", "NotPass"),
        )
    )
    # E24: Float agg sum canonical PK ordering ([1e16, -1e16, 1.0] -> 1.0) + empty Float sum -> 0.0
    cases.append(
        LatticeProgramIR(
            name="E24_float_agg_pk_order_and_empty",
            decls=(
                Decl("Grp", (("g", "Str"),), is_output=False),
                Decl("FItem", (("g", "Str"), ("k", "Str"), ("v", "Float")), is_output=False),
                Decl("FSum", (("g", "Str"), ("tot", "Float")), is_output=True),
                Decl("FMin", (("g", "Str"), ("lo", "Float")), is_output=True),
            ),
            facts=(
                Fact("Grp", ("g1",)),
                Fact("Grp", ("g_empty",)),
                Fact("FItem", ("g1", "c", 1.0)),
                Fact("FItem", ("g1", "b", -1e16)),
                Fact("FItem", ("g1", "a", 1e16)),
            ),
            rules=(
                Rule(
                    "FSum",
                    (VarExpr("g"), VarExpr("tot")),
                    None,
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("tot", "sum", "v0", "FItem", (VarTerm("g"), VarTerm("k0"), VarTerm("v0"))),
                    ),
                ),
                Rule(
                    "FMin",
                    (VarExpr("g"), VarExpr("lo")),
                    None,
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("lo", "min", "v1", "FItem", (VarTerm("g"), VarTerm("k1"), VarTerm("v1"))),
                    ),
                ),
            ),
            explain_rels=("FSum", "FMin"),
        )
    )
    # E25: Full multi-stratum combined pipeline (Interval widen+narrow -> agg + not -> SetUnion + Flat + Min)
    cases.append(
        LatticeProgramIR(
            name="E25_multi_stratum_combined_pipeline",
            decls=(
                Decl("Seed", (("k", "Int"),), ("r", "Interval"), is_output=False),
                Decl("Loop", (("k", "Int"),), ("r", "Interval"), is_output=True),
                Decl("Bounded", (("k", "Int"), ("hi", "Int")), is_output=True),
                Decl("Summary", (("k", "Int"),), ("v", "Flat<Int>"), is_output=True),
                Decl("Tags", (("k", "Int"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
            ),
            facts=(
                Fact("Seed", (1,), PyInterval.make(0, 0)),
                Fact("Seed", (2,), PyInterval.make(5, 5)),
                Fact("Seed", (3,), IV_TOP),
            ),
            rules=(
                Rule("Loop", (VarExpr("k"),), VarExpr("r"), (PosAtom("Seed", (VarTerm("k"),), VarTerm("r")),)),
                Rule(
                    "Loop",
                    (VarExpr("k"),),
                    CallExpr(
                        "iv_add",
                        (
                            CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_le", (LitExpr(12),)))),
                            CallExpr("iv", (LitExpr(1), LitExpr(1))),
                        ),
                    ),
                    (PosAtom("Loop", (VarTerm("k"),), VarTerm("r")),),
                ),
                Rule(
                    "Bounded",
                    (VarExpr("k"), VarExpr("hi")),
                    None,
                    (
                        PosAtom("Loop", (VarTerm("k"),), VarTerm("r")),
                        LetBind("hi", CallExpr("iv_hi", (VarExpr("r"),))),
                    ),
                ),
                Rule(
                    "Summary",
                    (VarExpr("k"),),
                    CallExpr("flat_mul", (VarExpr("hi"), LitExpr(2))),
                    (PosAtom("Bounded", (VarTerm("k"), VarTerm("hi"))),),
                ),
                Rule(
                    "Tags",
                    (VarExpr("k"),),
                    SetLitExpr((VarExpr("k"), VarExpr("hi"))),
                    (PosAtom("Bounded", (VarTerm("k"), VarTerm("hi"))),),
                ),
                Rule(
                    "Tags",
                    (LitExpr(99),),
                    SetLitExpr((VarExpr("k"),)),
                    (
                        PosAtom("Seed", (VarTerm("k"),), WildcardTerm()),
                        NegAtom("Bounded", (VarTerm("k"), WildcardTerm())),
                    ),
                ),
            ),
            widen_delay=2,
            widen_thresholds=(0, 8, 16, 64),
            narrow_iterations=4,
            explain_rels=("Loop", "Bounded", "Summary", "Tags"),
        )
    )

    assert len(cases) == 25, f"expected 25 handcrafted cases, got {len(cases)}"
    return cases


# =============================================================================
# 7. Deterministic Multi-Family Random Lattice Program Generator (300+ rounds)
# =============================================================================

_EXTREME_I64_POOL = (
    INT64_MIN,
    INT64_MIN + 1,
    -(1 << 62),
    -3037000500,
    -3037000499,
    -9_007_199_254_740_993,
    -1000,
    -2,
    -1,
    0,
    1,
    2,
    1000,
    9_007_199_254_740_993,
    3037000499,
    3037000500,
    (1 << 62),
    INT64_MAX - 1,
    INT64_MAX,
)


def _rand_interval_64(rng: random.Random) -> PyInterval:
    kind = rng.randrange(10)
    if kind == 0:
        return IV_EMPTY
    if kind == 1:
        return IV_TOP
    if kind == 2:
        return PyInterval.make(None, rng.choice(_EXTREME_I64_POOL))
    if kind == 3:
        return PyInterval.make(rng.choice(_EXTREME_I64_POOL), None)
    a = rng.choice(_EXTREME_I64_POOL)
    b = rng.choice(_EXTREME_I64_POOL)
    if a > b:
        a, b = b, a
    return PyInterval.make(a, b)


def generate_random_program(seed: int, round_idx: int) -> LatticeProgramIR:
    rng = random.Random((seed * 1_000_003) ^ (round_idx * 9176 + 0x517CC1B7))
    family = round_idx % 8

    if family == 0:
        # Family 0: 64-bit Interval arithmetic (add/sub/mul/join/meet) & saturation
        n_keys = rng.randint(4, 8)
        facts: list[Fact] = []
        for k in range(n_keys):
            for _ in range(rng.randint(1, 2)):
                facts.append(Fact("A", (k,), _rand_interval_64(rng)))
                facts.append(Fact("B", (k,), _rand_interval_64(rng)))
        op1 = rng.choice(("iv_add", "iv_sub", "iv_mul"))
        op2 = rng.choice(("iv_mul", "iv_meet", "iv_join", "iv_sub"))
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_iv64_arith",
            decls=(
                Decl("A", (("k", "Int"),), ("v", "Interval"), is_output=False),
                Decl("B", (("k", "Int"),), ("v", "Interval"), is_output=False),
                Decl("Mid", (("k", "Int"),), ("v", "Interval"), is_output=True),
                Decl("Out", (("k", "Int"),), ("v", "Interval"), is_output=True),
                Decl("Flags", (("k", "Int"), ("emp", "Bool"), ("bnd", "Bool"), ("has0", "Bool")), is_output=True),
            ),
            facts=tuple(facts),
            rules=(
                Rule(
                    "Mid",
                    (VarExpr("k"),),
                    CallExpr(op1, (VarExpr("a"), VarExpr("b"))),
                    (
                        PosAtom("A", (VarTerm("k"),), VarTerm("a")),
                        PosAtom("B", (VarTerm("k"),), VarTerm("b")),
                    ),
                ),
                Rule(
                    "Out",
                    (VarExpr("k"),),
                    CallExpr(op2, (VarExpr("m"), VarExpr("b"))),
                    (
                        PosAtom("Mid", (VarTerm("k"),), VarTerm("m")),
                        PosAtom("B", (VarTerm("k"),), VarTerm("b")),
                    ),
                ),
                Rule(
                    "Flags",
                    (
                        VarExpr("k"),
                        CallExpr("iv_is_empty", (VarExpr("v"),)),
                        CallExpr("iv_is_bounded", (VarExpr("v"),)),
                        CallExpr("iv_contains", (VarExpr("v"), LitExpr(0))),
                    ),
                    None,
                    (PosAtom("Out", (VarTerm("k"),), VarTerm("v")),),
                ),
            ),
            explain_rels=("Out",),
        )

    if family == 1:
        # Family 1: Mutually recursive mixed-SCC Interval loops (upward & downward + 64-bit thresholds & narrowing)
        n_keys = rng.randint(2, 4)
        bound = rng.randint(5, 25)
        step = rng.randint(1, 3)
        wdelay = rng.randint(0, 3)
        niters = rng.randint(0, 5)
        downward = (round_idx // 8) % 2 == 1
        if downward:
            ts_set = {rng.randint(-60, 20) for _ in range(rng.randint(0, 4))}
            if rng.random() < 0.5:
                ts_set.add(INT64_MIN)
            ts = tuple(sorted(ts_set))
            facts = [
                Fact("P", (k,), PyInterval.make(rng.randint(-2, 4), rng.randint(4, 6)))
                for k in range(n_keys)
            ]
            step_q_expr: Expr = CallExpr(
                "iv_sub",
                (
                    CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_ge", (LitExpr(-bound),)))),
                    CallExpr("iv", (LitExpr(step), LitExpr(step))),
                ),
            )
            step_p_expr: Expr = CallExpr(
                "iv_sub",
                (
                    CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_ge", (LitExpr(-bound),)))),
                    CallExpr("iv", (LitExpr(1), LitExpr(1))),
                ),
            )
        else:
            ts_set = {rng.randint(-20, 60) for _ in range(rng.randint(0, 4))}
            if rng.random() < 0.5:
                ts_set.add(INT64_MAX)
            ts = tuple(sorted(ts_set))
            facts = [
                Fact("P", (k,), PyInterval.make(rng.randint(-4, 2), rng.randint(2, 5)))
                for k in range(n_keys)
            ]
            step_q_expr = CallExpr(
                "iv_add",
                (
                    CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_le", (LitExpr(bound),)))),
                    CallExpr("iv", (LitExpr(step), LitExpr(step))),
                ),
            )
            step_p_expr = CallExpr(
                "iv_add",
                (
                    CallExpr("iv_meet", (VarExpr("r"), CallExpr("iv_le", (LitExpr(bound),)))),
                    CallExpr("iv", (LitExpr(1), LitExpr(1))),
                ),
            )
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_iv_widen_narrow",
            decls=(
                Decl("P", (("k", "Int"),), ("r", "Interval"), is_output=True),
                Decl("Q", (("k", "Int"),), ("r", "Interval"), is_output=True),
                Decl("Tag", (("k", "Int"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
            ),
            facts=tuple(facts),
            rules=(
                Rule(
                    "Tag",
                    (VarExpr("k"),),
                    SetLitExpr((VarExpr("k"),)),
                    (PosAtom("P", (VarTerm("k"),), WildcardTerm()),),
                ),
                Rule(
                    "Q",
                    (VarExpr("k"),),
                    step_q_expr,
                    (
                        PosAtom("P", (VarTerm("k"),), VarTerm("r")),
                        PosAtom("Tag", (VarTerm("k"),), WildcardTerm()),
                    ),
                ),
                Rule(
                    "P",
                    (VarExpr("k"),),
                    step_p_expr,
                    (PosAtom("Q", (VarTerm("k"),), VarTerm("r")),),
                ),
            ),
            widen_delay=wdelay,
            widen_thresholds=ts,
            narrow_iterations=niters,
            explain_rels=("P", "Q", "Tag"),
        )

    if family == 2:
        # Family 2: Min<Int> & Max<Int> graph fixpoint + stratified not
        n_nodes = rng.randint(4, 6)
        facts = [Fact("Dist", (0,), rng.choice((0, 9_007_199_254_740_993)))]
        for _ in range(rng.randint(6, 12)):
            u = rng.randrange(n_nodes)
            v = rng.randrange(n_nodes)
            w = rng.randint(1, 15)
            facts.append(Fact("Edge", (u, v, w)))
        for u in range(n_nodes):
            if rng.random() < 0.4:
                facts.append(Fact("Score", (u,), rng.randint(-50, 50)))
        for u in range(n_nodes):
            if rng.random() < 0.35:
                facts.append(Fact("Blocked", (u,)))
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_minmax_int_graph",
            decls=(
                Decl("Edge", (("u", "Int"), ("v", "Int"), ("w", "Int")), is_output=False),
                Decl("Blocked", (("n", "Int"),), is_output=False),
                Decl("Dist", (("n", "Int"),), ("d", "Min<Int>"), is_output=True),
                Decl("Score", (("n", "Int"),), ("s", "Max<Int>"), is_output=True),
                Decl("OpenDist", (("n", "Int"), ("d", "Int")), is_output=True),
            ),
            facts=tuple(facts),
            rules=(
                Rule(
                    "Dist",
                    (VarExpr("v"),),
                    BinExpr("+", VarExpr("d"), VarExpr("w")),
                    (
                        PosAtom("Dist", (VarTerm("u"),), VarTerm("d")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"), VarTerm("w"))),
                    ),
                ),
                Rule(
                    "Score",
                    (VarExpr("v"),),
                    BinExpr("+", VarExpr("s"), VarExpr("w")),
                    (
                        PosAtom("Score", (VarTerm("u"),), VarTerm("s")),
                        PosAtom("Edge", (VarTerm("u"), VarTerm("v"), VarTerm("w"))),
                        Filter(BinExpr("<", VarExpr("u"), VarExpr("v"))),
                    ),
                ),
                Rule(
                    "OpenDist",
                    (VarExpr("n"), VarExpr("d")),
                    None,
                    (
                        PosAtom("Dist", (VarTerm("n"),), VarTerm("d")),
                        NegAtom("Blocked", (VarTerm("n"),)),
                    ),
                ),
            ),
            explain_rels=("Dist", "Score", "OpenDist"),
        )

    if family == 3:
        # Family 3: Min<Float> & Max<Float> + Float agg sum/min/max
        groups = ("g0", "g1", "g2", "g_empty")
        facts = [Fact("Grp", (g,)) for g in groups]
        for g in groups[:3]:
            for idx in range(rng.randint(1, 5)):
                val = rng.choice((-0.0, 0.0, 0.25, -0.5, 1.5, -2.75, 4.0, 10.125))
                facts.append(Fact("Obs", (g, idx, val)))
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_minmax_float_agg",
            decls=(
                Decl("Grp", (("g", "Str"),), is_output=False),
                Decl("Obs", (("g", "Str"), ("i", "Int"), ("x", "Float")), is_output=False),
                Decl("Lo", (("g", "Str"),), ("v", "Min<Float>"), is_output=True),
                Decl("Hi", (("g", "Str"),), ("v", "Max<Float>"), is_output=True),
                Decl("Tot", (("g", "Str"), ("s", "Float")), is_output=True),
            ),
            facts=tuple(facts),
            rules=(
                Rule("Lo", (VarExpr("g"),), VarExpr("x"), (PosAtom("Obs", (VarTerm("g"), WildcardTerm(), VarTerm("x"))),)),
                Rule("Hi", (VarExpr("g"),), VarExpr("x"), (PosAtom("Obs", (VarTerm("g"), WildcardTerm(), VarTerm("x"))),)),
                Rule(
                    "Tot",
                    (VarExpr("g"), VarExpr("s")),
                    None,
                    (
                        PosAtom("Grp", (VarTerm("g"),)),
                        AggBind("s", "sum", "x0", "Obs", (VarTerm("g"), VarTerm("i0"), VarTerm("x0"))),
                    ),
                ),
            ),
            explain_rels=("Lo", "Hi", "Tot"),
        )

    if family == 4:
        # Family 4: BoolOr & BoolAnd + stratified not on lattice values
        n_nodes = rng.randint(4, 6)
        facts = []
        for _ in range(rng.randint(5, 10)):
            facts.append(Fact("Edge", (rng.randrange(n_nodes), rng.randrange(n_nodes))))
        for u in range(n_nodes):
            if rng.random() < 0.7:
                facts.append(Fact("BOr", (u,), rng.choice((True, False))))
            if rng.random() < 0.7:
                facts.append(Fact("BAnd", (u,), rng.choice((True, False))))
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_bool_or_and",
            decls=(
                Decl("Edge", (("u", "Int"), ("v", "Int")), is_output=False),
                Decl("BOr", (("n", "Int"),), ("b", "BoolOr"), is_output=True),
                Decl("BAnd", (("n", "Int"),), ("b", "BoolAnd"), is_output=True),
                Decl("Disagree", (("n", "Int"),), is_output=True),
            ),
            facts=tuple(facts),
            rules=(
                Rule(
                    "BOr",
                    (VarExpr("v"),),
                    VarExpr("b"),
                    (PosAtom("BOr", (VarTerm("u"),), VarTerm("b")), PosAtom("Edge", (VarTerm("u"), VarTerm("v")))),
                ),
                Rule(
                    "BAnd",
                    (VarExpr("v"),),
                    VarExpr("b"),
                    (PosAtom("BAnd", (VarTerm("u"),), VarTerm("b")), PosAtom("Edge", (VarTerm("u"), VarTerm("v")))),
                ),
                Rule(
                    "Disagree",
                    (VarExpr("n"),),
                    None,
                    (
                        PosAtom("BOr", (VarTerm("n"),), LitTerm(True)),
                        NegAtom("BAnd", (VarTerm("n"),), LitTerm(True)),
                    ),
                ),
            ),
            explain_rels=("BOr", "BAnd", "Disagree"),
        )

    if family == 5:
        # Family 5: Recursive Flat<Int> constant propagation + flat_mul(Top, 0) + flat_add/flat_sub + flat_unwrap Skip
        n_vars = rng.randint(4, 7)
        facts = []
        for _ in range(rng.randint(3, 7)):
            facts.append(Fact("Flow", (rng.randrange(n_vars), rng.randrange(n_vars))))
        for v in range(n_vars):
            for _ in range(rng.randint(1, 2)):
                facts.append(Fact("Val", (v,), rng.choice((-5, 0, 1, 2, 7))))
        mul_c = rng.choice((0, 0, 1, -3, 4))
        shift_c = rng.randint(-5, 5)
        shift_op = rng.choice(("flat_add", "flat_sub"))
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_flat_const_prop",
            decls=(
                Decl("Flow", (("u", "Int"), ("v", "Int")), is_output=False),
                Decl("Val", (("k", "Int"),), ("v", "Flat<Int>"), is_output=True),
                Decl("Scaled", (("k", "Int"),), ("v", "Flat<Int>"), is_output=True),
                Decl("Shifted", (("k", "Int"),), ("v", "Flat<Int>"), is_output=True),
                Decl("Concrete", (("k", "Int"), ("n", "Int")), is_output=True),
            ),
            facts=tuple(facts),
            rules=(
                Rule(
                    "Val",
                    (VarExpr("v"),),
                    VarExpr("x"),
                    (PosAtom("Val", (VarTerm("u"),), VarTerm("x")), PosAtom("Flow", (VarTerm("u"), VarTerm("v")))),
                ),
                Rule(
                    "Scaled",
                    (VarExpr("k"),),
                    CallExpr("flat_mul", (VarExpr("v"), LitExpr(mul_c))),
                    (PosAtom("Val", (VarTerm("k"),), VarTerm("v")),),
                ),
                Rule(
                    "Shifted",
                    (VarExpr("k"),),
                    CallExpr(shift_op, (VarExpr("v"), LitExpr(shift_c))),
                    (PosAtom("Scaled", (VarTerm("k"),), VarTerm("v")),),
                ),
                Rule(
                    "Concrete",
                    (VarExpr("k"), VarExpr("n")),
                    None,
                    (
                        PosAtom("Shifted", (VarTerm("k"),), VarTerm("v")),
                        LetBind("n", CallExpr("flat_unwrap", (VarExpr("v"),))),
                    ),
                ),
            ),
            explain_rels=("Val", "Scaled", "Shifted", "Concrete"),
        )

    if family == 6:
        # Family 6: SetUnion recursive propagation + union/intersect/diff/is_subset/size + in/not in
        n_nodes = rng.randint(4, 6)
        facts = []
        for _ in range(rng.randint(4, 9)):
            facts.append(Fact("Edge", (rng.randrange(n_nodes), rng.randrange(n_nodes))))
        for u in range(n_nodes):
            elems = [rng.randint(0, 7) for _ in range(rng.randint(0, 3))]
            facts.append(Fact("S", (u,), PySet.of(elems)))
        probe = PySet.of([rng.randint(0, 5), rng.randint(0, 5)])
        drop = PySet.of([rng.randint(0, 4)])
        needle = rng.randint(0, 5)
        return LatticeProgramIR(
            name=f"R{round_idx:03d}_setunion_ops",
            decls=(
                Decl("Edge", (("u", "Int"), ("v", "Int")), is_output=False),
                Decl("S", (("n", "Int"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
                Decl("Derived", (("n", "Int"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
                Decl("Meta", (("n", "Int"), ("sz", "Int"), ("sub", "Bool"), ("has", "Bool")), is_output=True),
            ),
            facts=tuple(facts),
            rules=(
                Rule(
                    "S",
                    (VarExpr("v"),),
                    VarExpr("s"),
                    (PosAtom("S", (VarTerm("u"),), VarTerm("s")), PosAtom("Edge", (VarTerm("u"), VarTerm("v")))),
                ),
                Rule(
                    "Derived",
                    (VarExpr("n"),),
                    CallExpr(
                        "union",
                        (
                            CallExpr("diff", (VarExpr("s"), LitExpr(drop))),
                            CallExpr("intersect", (VarExpr("s"), LitExpr(probe))),
                        ),
                    ),
                    (
                        PosAtom("S", (VarTerm("n"),), VarTerm("s")),
                        Filter(BinExpr("not in", LitExpr(99), VarExpr("s"))),
                    ),
                ),
                Rule(
                    "Meta",
                    (
                        VarExpr("n"),
                        CallExpr("size", (VarExpr("s"),)),
                        CallExpr("is_subset", (LitExpr(probe), VarExpr("s"))),
                        BinExpr("in", LitExpr(needle), VarExpr("s")),
                    ),
                    None,
                    (PosAtom("S", (VarTerm("n"),), VarTerm("s")),),
                ),
            ),
            explain_rels=("S", "Derived", "Meta"),
        )

    # Family 7: All 6 aggregations (incl. over lat) + Kleene 3VL (||, &&, !) + stratified not
    n_grps = rng.randint(3, 5)
    facts = [Fact("Grp", (g,)) for g in range(n_grps)]
    for g in range(n_grps - 1):  # keep last group empty intentionally!
        for k in range(rng.randint(1, 5)):
            facts.append(Fact("Item", (g, k, rng.randint(-20, 20))))
            facts.append(Fact("LatItem", (g, k), rng.randint(-15, 15)))
    for g in range(n_grps):
        s_tok = rng.choice(("42", "-7", "not_int", "0", "99999999999999999999999"))
        facts.append(Fact("Raw", (g, s_tok, rng.choice((True, False)))))
    return LatticeProgramIR(
        name=f"R{round_idx:03d}_aggs_kleene_3vl",
        decls=(
            Decl("Grp", (("g", "Int"),), is_output=False),
            Decl("Item", (("g", "Int"), ("k", "Int"), ("v", "Int")), is_output=False),
            Decl("LatItem", (("g", "Int"), ("k", "Int")), ("v", "Min<Int>"), is_output=False),
            Decl("Raw", (("g", "Int"), ("s", "Str"), ("f", "Bool")), is_output=False),
            Decl("Stats", (("g", "Int"), ("c", "Int"), ("cd", "Int"), ("tot", "Int")), is_output=True),
            Decl("LatSum", (("g", "Int"), ("tot", "Int")), is_output=True),
            Decl("Bag", (("g", "Int"),), ("s", "SetUnion"), is_output=True, set_elem_type="Int"),
            Decl("Extrema", (("g", "Int"), ("lo", "Int"), ("hi", "Int")), is_output=True),
            Decl("KleeneOut", (("g", "Int"),), is_output=True),
            Decl("KleeneAndOut", (("g", "Int"),), is_output=True),
        ),
        facts=tuple(facts),
        rules=(
            Rule(
                "Stats",
                (VarExpr("g"), VarExpr("c"), VarExpr("cd"), VarExpr("tot")),
                None,
                (
                    PosAtom("Grp", (VarTerm("g"),)),
                    AggBind("c", "count", None, "Item", (VarTerm("g"), VarTerm("k0"), VarTerm("v0"))),
                    AggBind("cd", "count_distinct", "v1", "Item", (VarTerm("g"), VarTerm("k1"), VarTerm("v1"))),
                    AggBind("tot", "sum", "v2", "Item", (VarTerm("g"), VarTerm("k2"), VarTerm("v2"))),
                ),
            ),
            Rule(
                "LatSum",
                (VarExpr("g"), VarExpr("ltot")),
                None,
                (
                    PosAtom("Grp", (VarTerm("g"),)),
                    AggBind("ltot", "sum", "lv", "LatItem", (VarTerm("g"), VarTerm("lk")), VarTerm("lv")),
                ),
            ),
            Rule(
                "Bag",
                (VarExpr("g"),),
                VarExpr("bs"),
                (
                    PosAtom("Grp", (VarTerm("g"),)),
                    AggBind("bs", "collect_set", "v3", "Item", (VarTerm("g"), VarTerm("k3"), VarTerm("v3"))),
                ),
            ),
            Rule(
                "Extrema",
                (VarExpr("g"), VarExpr("lo"), VarExpr("hi")),
                None,
                (
                    PosAtom("Grp", (VarTerm("g"),)),
                    AggBind("lo", "min", "v4", "Item", (VarTerm("g"), VarTerm("k4"), VarTerm("v4"))),
                    AggBind("hi", "max", "v5", "Item", (VarTerm("g"), VarTerm("k5"), VarTerm("v5"))),
                ),
            ),
            Rule(
                "KleeneOut",
                (VarExpr("g"),),
                None,
                (
                    PosAtom("Raw", (VarTerm("g"), VarTerm("s"), VarTerm("f"))),
                    Filter(
                        BinExpr(
                            "||",
                            BinExpr(">=", CallExpr("parse_int", (VarExpr("s"),)), LitExpr(0)),
                            VarExpr("f"),
                        )
                    ),
                ),
            ),
            Rule(
                "KleeneAndOut",
                (VarExpr("g"),),
                None,
                (
                    PosAtom("Raw", (VarTerm("g"), VarTerm("s"), VarTerm("f"))),
                    Filter(
                        UnaryExpr(
                            "!",
                            BinExpr(
                                "&&",
                                BinExpr(">", CallExpr("parse_int", (VarExpr("s"),)), LitExpr(5)),
                                VarExpr("f"),
                            ),
                        )
                    ),
                ),
            ),
        ),
        explain_rels=("Stats", "LatSum", "Bag", "Extrema", "KleeneOut", "KleeneAndOut"),
    )


# =============================================================================
# 8. Dual-Path Batch Driver & CLI
# =============================================================================


def run_latticelog_batch(
    node_bin: str,
    runner_path: Path,
    module_path: Path,
    requests: list[dict[str, Any]],
    timeout_s: int = 180,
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


def _sample_explain_queries(
    prog: LatticeProgramIR, oracle: OracleResult, max_per_prog: int = 8
) -> list[tuple[str, tuple[tuple[str, Any], ...], Any, list[Any]]]:
    """Choose deterministic explain queries covering every requested output relation."""
    queries: list[tuple[str, tuple[tuple[str, Any], ...], Any, list[Any]]] = []
    decls = {d.name: d for d in prog.decls}
    target_rels = prog.explain_rels or tuple(d.name for d in prog.output_decls())
    for rname in target_rels:
        if rname not in decls:
            continue
        tbl = oracle.tables[rname]
        sorted_keys = sorted(
            tbl.keys(),
            key=lambda kt: tuple(semantic_sort_key(_untag_val(x)) for x in kt),
        )
        for kt in sorted_keys[:2]:
            key_json = [_encode_explain_key_cell(_untag_val(x)) for x in kt]
            queries.append((rname, kt, tbl[kt], key_json))
            if len(queries) >= max_per_prog:
                return queries
    return queries


def run_suite(args: argparse.Namespace) -> dict[str, Any]:
    t_start = time.perf_counter()
    programs: list[LatticeProgramIR] = build_handcrafted_corpus()
    handcrafted_count = len(programs)
    for i in range(args.rounds):
        programs.append(generate_random_program(args.seed, i))

    ll_sources = [emit_latticelog(p) for p in programs]

    # Step 1: Run pure-Python heterogeneous oracle on every program
    t_py = time.perf_counter()
    py_results = [eval_program_python(p) for p in programs]
    py_ms = round((time.perf_counter() - t_py) * 1000.0, 2)

    # Step 2: Build batched requests (provenance=False for all + provenance=True & explain_queries on sampled rounds)
    base_reqs: list[dict[str, Any]] = []
    prov_indices: list[int] = []
    prov_reqs: list[dict[str, Any]] = []
    prov_query_meta: list[list[tuple[str, tuple[tuple[str, Any], ...], Any, list[Any]]]] = []

    for idx, (p, src, py_res) in enumerate(zip(programs, ll_sources, py_results)):
        outs = [d.name for d in p.output_decls()]
        base_req: dict[str, Any] = {
            "program": src,
            "outputs": outs,
            "enable_provenance": False,
            "widen_delay": p.widen_delay,
            "widen_thresholds": [str(t) for t in p.widen_thresholds],
            "narrow_iterations": p.narrow_iterations,
        }
        base_reqs.append(base_req)
        sample_prov = idx < handcrafted_count or (
            args.provenance_every > 0 and idx % args.provenance_every == 0
        )
        if sample_prov:
            eqs = _sample_explain_queries(p, py_res)
            prov_indices.append(idx)
            prov_query_meta.append(eqs)
            prov_reqs.append(
                {
                    **base_req,
                    "enable_provenance": True,
                    "explain_queries": [
                        {"rel": rel, "key": kjson} for rel, _, _, kjson in eqs
                    ],
                }
            )

    ll_raw, ll_ms = run_latticelog_batch(
        args.node, args.runner, args.module, base_reqs + prov_reqs
    )
    ll_base_raw = ll_raw[: len(programs)]
    ll_prov_raw = ll_raw[len(programs) :]

    failures: list[dict[str, Any]] = []
    total_rows_compared = 0
    proof_dags_verified = 0
    proof_nodes_verified = 0
    proof_node_type_counts: dict[str, int] = {}
    neg_reason_counts: dict[str, int] = {}
    lattice_kind_counts: dict[str, int] = {}
    total_widenings = sum(r.widening_applied for r in py_results)
    total_narrowings = sum(r.narrowing_applied for r in py_results)

    for p in programs:
        for d in p.decls:
            if d.lat_col is not None:
                lk = d.lat_col[1]
                lattice_kind_counts[lk] = lattice_kind_counts.get(lk, 0) + 1

    ll_decoded_list: list[dict[str, dict[tuple[tuple[str, Any], ...], Any]]] = []
    for idx, (p, res, py_res) in enumerate(zip(programs, ll_base_raw, py_results)):
        if not res.get("ok"):
            failures.append(
                {
                    "index": idx,
                    "name": p.name,
                    "kind": "latticelog_error",
                    "error": res.get("error"),
                    "latticelog_src": ll_sources[idx],
                }
            )
            ll_decoded_list.append({})
            continue
        dec = {
            d.name: decode_latticelog_table(d, res["tables"][d.name])
            for d in p.output_decls()
        }
        ll_decoded_list.append(dec)
        for d in p.output_decls():
            total_rows_compared += len(py_res.tables[d.name])
        diffs = compare_tables(p.output_decls(), dec, py_res.tables)
        st = res.get("stats", {})
        if st.get("widening_applied") != py_res.widening_applied or st.get(
            "narrowing_applied"
        ) != py_res.narrowing_applied:
            diffs.append(
                {
                    "stats_mismatch": {
                        "ll_widen": st.get("widening_applied"),
                        "py_widen": py_res.widening_applied,
                        "ll_narrow": st.get("narrowing_applied"),
                        "py_narrow": py_res.narrowing_applied,
                    }
                }
            )
        if diffs:
            failures.append(
                {
                    "index": idx,
                    "name": p.name,
                    "kind": "oracle_mismatch",
                    "diffs": diffs,
                    "latticelog_src": ll_sources[idx],
                }
            )

    # Step 3: Check enable_provenance=true parity & run independent Python Proof DAG verifier
    for p_pos, idx in enumerate(prov_indices):
        res = ll_prov_raw[p_pos]
        p = programs[idx]
        py_res = py_results[idx]
        if not res.get("ok"):
            failures.append(
                {
                    "index": idx,
                    "name": p.name,
                    "kind": "latticelog_provenance_error",
                    "error": res.get("error"),
                    "latticelog_src": ll_sources[idx],
                }
            )
            continue
        prov_dec = {
            d.name: decode_latticelog_table(d, res["tables"][d.name])
            for d in p.output_decls()
        }
        if ll_decoded_list[idx]:
            pdiffs = compare_tables(p.output_decls(), ll_decoded_list[idx], prov_dec)
            if pdiffs:
                failures.append(
                    {
                        "index": idx,
                        "name": p.name,
                        "kind": "provenance_parity_mismatch",
                        "diffs": pdiffs,
                    }
                )
        exps = res.get("explanations", [])
        eqs = prov_query_meta[p_pos]
        if len(exps) != len(eqs):
            failures.append(
                {
                    "index": idx,
                    "name": p.name,
                    "kind": "explain_count_mismatch",
                    "expected": len(eqs),
                    "got": len(exps),
                }
            )
            continue
        for (rel, kt, expected_val, _), dag in zip(eqs, exps):
            if dag is None:
                failures.append(
                    {
                        "index": idx,
                        "name": p.name,
                        "kind": "missing_explanation",
                        "rel": rel,
                        "key": repr(kt),
                    }
                )
                continue
            n_nodes, perrs = verify_proof_dag(
                dag,
                rel,
                kt,
                expected_val,
                p,
                py_res,
                type_counts=proof_node_type_counts,
                neg_reason_counts=neg_reason_counts,
            )
            proof_dags_verified += 1
            proof_nodes_verified += n_nodes
            if perrs:
                failures.append(
                    {
                        "index": idx,
                        "name": p.name,
                        "kind": "proof_dag_invalid",
                        "rel": rel,
                        "key": repr(kt),
                        "errors": perrs[:10],
                        "latticelog_src": ll_sources[idx],
                    }
                )

    if failures and args.dump_fail_dir is not None:
        args.dump_fail_dir.mkdir(parents=True, exist_ok=True)
        for fail in failures[:10]:
            stem = f"{fail['index']:03d}_{fail['name']}"
            if "latticelog_src" in fail:
                (args.dump_fail_dir / f"{stem}.latticelog.dl").write_text(
                    fail["latticelog_src"], encoding="utf-8", newline="\n"
                )
            (args.dump_fail_dir / f"{stem}.diff.json").write_text(
                json.dumps(fail, indent=2) + "\n", encoding="utf-8", newline="\n"
            )

    total_ms = round((time.perf_counter() - t_start) * 1000.0, 2)
    return {
        "seed": args.seed,
        "handcrafted_count": handcrafted_count,
        "random_rounds": args.rounds,
        "total_programs": len(programs),
        "total_rows_compared": total_rows_compared,
        "provenance_programs_checked": len(prov_indices),
        "proof_dags_verified": proof_dags_verified,
        "proof_nodes_verified": proof_nodes_verified,
        "proof_node_type_counts": dict(sorted(proof_node_type_counts.items())),
        "neg_reason_counts": dict(sorted(neg_reason_counts.items())),
        "oracle_widenings": total_widenings,
        "oracle_narrowings": total_narrowings,
        "lattice_kind_counts": dict(sorted(lattice_kind_counts.items())),
        "mismatches": len(failures),
        "python_oracle_ms": py_ms,
        "latticelog_ms": ll_ms,
        "total_ms": total_ms,
        "failures": failures,
    }


def _format_summary_md(report: dict[str, Any]) -> str:
    status = "PASS" if report["mismatches"] == 0 else "FAIL"
    lines = [
        f"## Pure-Python Arbitrary-Precision Lattice Oracle Diff ({status})",
        "",
        "| Metric | Value |",
        "| :--- | :--- |",
        f"| Seed | `{report['seed']}` |",
        f"| Programs | `{report['total_programs']}` (`{report['handcrafted_count']}` 64-bit handcrafted + `{report['random_rounds']}` random) |",
        f"| Total rows compared | `{report['total_rows_compared']}` |",
        f"| Proof DAGs / nodes verified | `{report['proof_dags_verified']}` DAGs / `{report['proof_nodes_verified']}` nodes |",
        f"| Widening / narrowing events | `{report['oracle_widenings']}` / `{report['oracle_narrowings']}` |",
        f"| Mismatches | **`{report['mismatches']}`** |",
        f"| Python oracle / latticelog time | `{report['python_oracle_ms']} ms` / `{report['latticelog_ms']} ms` |",
    ]
    return "\n".join(lines) + "\n"


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Zero-shared pure-Python arbitrary-precision Lattice Oracle & Proof DAG verifier."
    )
    ap.add_argument("--rounds", type=int, default=300, help="Number of random programs to run.")
    ap.add_argument("--seed", type=int, default=20261220, help="Deterministic PRNG seed.")
    ap.add_argument("--node", default="node", help="Path to Node.js binary.")
    ap.add_argument("--runner", type=Path, default=DEFAULT_RUNNER, help="Path to run_latticelog_eval.mjs.")
    ap.add_argument("--module", type=Path, default=DEFAULT_MODULE, help="Path to compiled souffle_diff.js.")
    ap.add_argument(
        "--provenance-every",
        type=int,
        default=5,
        help="Sample provenance + Proof DAG verification every K random programs (all handcrafted always checked).",
    )
    ap.add_argument("--dump-fail-dir", type=Path, default=None, help="Directory to dump failing cases.")
    ap.add_argument("--json-out", type=Path, default=None, help="Write JSON report to this path.")
    ap.add_argument("--summary-out", type=Path, default=None, help="Append Markdown summary to this path.")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    report = run_suite(args)

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(
            json.dumps(report, indent=2) + "\n", encoding="utf-8", newline="\n"
        )

    summary_path = args.summary_out
    if summary_path is None and os.environ.get("GITHUB_STEP_SUMMARY"):
        summary_path = Path(os.environ["GITHUB_STEP_SUMMARY"])
    if summary_path is not None:
        with summary_path.open("a", encoding="utf-8", newline="\n") as fh:
            fh.write(_format_summary_md(report))

    tag = "PASS" if report["mismatches"] == 0 else "FAIL"
    print(
        f"[{tag}] lattice_diff seed={report['seed']} "
        f"programs={report['total_programs']} ({report['handcrafted_count']} handcrafted + {report['random_rounds']} random) "
        f"rows={report['total_rows_compared']} "
        f"proofs={report['proof_dags_verified']} DAGs ({report['proof_nodes_verified']} nodes) "
        f"widen={report['oracle_widenings']} narrow={report['oracle_narrowings']} "
        f"mismatches={report['mismatches']} "
        f"py={report['python_oracle_ms']}ms ll={report['latticelog_ms']}ms total={report['total_ms']}ms"
    )
    print(f"  Lattice coverage: {json.dumps(report['lattice_kind_counts'], sort_keys=True)}")
    print(
        f"  Proof nodes verified by type: {json.dumps(report['proof_node_type_counts'], sort_keys=True)} "
        f"| NegatedAbsence reasons: {json.dumps(report['neg_reason_counts'], sort_keys=True)}"
    )

    if report["failures"]:
        for fail in report["failures"][:5]:
            print(
                f"  FAILURE [{fail['index']}] {fail['name']}: {fail['kind']}",
                file=sys.stderr,
            )
            for k in ("error", "diffs", "errors"):
                if k in fail:
                    print(f"    {k}: {json.dumps(fail[k])}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
