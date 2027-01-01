# `wehhew/latticelog/lattice`

A standalone, zero-dependency **lattice** library in pure **MoonBit 1.0** with identical behavior across `wasm-gc`, `wasm`, `js`, and `native`.

In plain terms, a **lattice** is a value type with a well-behaved `join(a, b)` merge rule (such as taking the smaller cost, taking the union of two sets, or widening an integer range) plus a `Bottom` value meaning "not set yet". Use this package on its own for dataflow analysis, graph fixpoints, state merging, or testing custom merge rules passed to `Engine::register_lattice`—without pulling in the Datalog parser or engine.

---

## Install & Import

```bash
moon add wehhew/latticelog
```

Import just the `lattice` subpackage in your `moon.pkg`:

```moonbit
import {
  "wehhew/latticelog/lattice",
}
```

---

## Traits

| Trait | Methods | Required Algebraic Laws |
| :--- | :--- | :--- |
| `Lattice` (`: Eq`) | `bottom()`, `join(self, other)`, `leq(self, other)` (default `self.join(other) == other`) | Idempotent, commutative, associative, `bottom` identity, `leq` consistent with `join` |
| `BoundedLattice` (`: Lattice`) | `top()` | All `Lattice` laws + `top` absorbing (`x.join(top) == top`) |
| `WideningLattice` (`: Lattice`) | `widen(self, other)`, `narrow(self, other)` (default returns `self`) | All `Lattice` laws + extensiveness (`a <= widen(a, b)` and `b <= widen(a, b)`) + narrowing sandwich (`rhs <= narrow(old, rhs) <= old` when `rhs <= old`) |

---

## Nine Uniformly Lifted Standard Lattices

Every built-in lattice includes an explicit `Bottom` variant representing absence (unvisited / undefined key), cleanly separated from concrete values—including `Interval::Empty` and `ValSet::empty()`:

| Type | Order / `join` | Traits | Special Invariants |
| :--- | :--- | :--- | :--- |
| `MinInt` | `Bottom < Val(a)`; smaller `Int64` is higher (`min`) | `Lattice` | Exact `Int64` including `INT64_MIN` / `INT64_MAX` |
| `MaxInt` | `Bottom < Val(a)`; larger `Int64` is higher (`max`) | `Lattice` | Exact `Int64` |
| `MinFloat` | `Bottom < Val(d)`; smaller finite `Double` is higher (`min`) | `Lattice` | Read-only enum; `from_double` canonicalizes `-0.0 -> +0.0` and rejects `NaN`/`±Inf` |
| `MaxFloat` | `Bottom < Val(d)`; larger finite `Double` is higher (`max`) | `Lattice` | Same canonical finite `Double` invariant as `MinFloat` |
| `BoolOr` | `Bottom < Val(false) < Val(true)` (`\|\|`) | `Lattice`, `BoundedLattice` | `top() == Val(true)` |
| `BoolAnd` | `Bottom < Val(true) < Val(false)` (`&&`) | `Lattice`, `BoundedLattice` | `top() == Val(false)` |
| `Flat[T]` | `Bottom < Const(v) < Top` | `Lattice`, `BoundedLattice` | Conflicting `Const(a) ⊔ Const(b)` (`a != b`) rises to `Top` |
| `Interval` | `Bottom < Empty < Range(lo, hi)` (convex hull) | `Lattice`, `BoundedLattice`, `WideningLattice` | Read-only enum; `range(lo, hi)` normalizes `lo > hi` to `Empty`; `Empty` is join/widen identity above `Bottom` |
| `ValSet[T]` | `Bottom < empty() < { ... }` (sorted deduplicated set union) | `Lattice` | Opaque struct; `from_array`, `singleton`, `contains` (binary search), `intersect`, `elements` |

---

## `Interval` Saturating Arithmetic, Threshold Widening & Narrowing

`Interval::{add, sub, mul}` operate with exact `UInt64` outer-bound saturation (overflowing finite endpoints widen safely to `None` representing `±infinity`, never trapping on `INT64_MIN` / `INT64_MAX` across Wasm/JS/Native), alongside `Interval::meet`, `Interval::{le, ge, lt, gt}`, threshold widening, and Cousot narrowing:

- `Bottom` propagates; `Empty` absorbs non-bottom operands (`Empty + [1, 2] == Empty`).
- `0 * ±infinity == 0` (standard interval arithmetic convention).
- `Interval::widen(prev, next)` drops unstable lower bounds to `-infinity` (`None`) and unstable upper bounds to `+infinity` (`None`); `Interval::widen_with_thresholds(prev, next, thresholds)` snaps unstable bounds to the nearest sorted threshold landmark before falling back to `±infinity`.
- `Interval::meet(a, b)` computes exact interval intersection; `Interval::narrow(old, rhs)` and `Interval::narrow_with_thresholds(old, rhs, thresholds)` tighten infinite or threshold-widened bounds back down while preserving `rhs <= narrowed <= old`.

```moonbit
let i0 = @lattice.Interval::point(0L)
let i1 = @lattice.Lattice::join(i0, i0.add(@lattice.Interval::point(1L))) // [0, 1]
let w = @lattice.WideningLattice::widen(i0, i1) // [0, +infinity]: Range(lo=Some(0L), hi=None)
assert_true(w.contains(1_000_000L))
assert_false(w.contains(-1L))
```

---

## Algebraic Law Verifiers

Validate any custom `Lattice`, `BoundedLattice`, `WideningLattice`, or raw non-bottom `join` callback (such as one passed to `Engine::register_lattice`) in your unit tests:

```moonbit
let samples : Array[@lattice.Interval] = [
  @lattice.Interval::bottom(),
  @lattice.Interval::empty(),
  @lattice.Interval::point(0L),
  @lattice.Interval::range(lo=Some(-10L), hi=Some(10L)),
  @lattice.Interval::top(),
]
assert_eq(@lattice.check_bounded_lattice_laws(samples), None)
assert_eq(@lattice.check_widening_laws(samples), None)
```

Available checkers:
- `check_lattice_laws(samples)` — idempotence, commutativity, associativity, `bottom` identity, `leq` consistency
- `check_bounded_lattice_laws(samples)` — all `Lattice` laws + `top` absorption
- `check_widening_laws(samples)` / `check_widen_fn_laws(samples, widen_fn)` — `a <= a.widen(b)` and `b <= a.widen(b)`
- `check_narrowing_laws(samples)` / `check_narrow_fn_laws(samples, narrow_fn)` — sandwich invariant `rhs <= narrow(old, rhs) <= old` whenever `rhs <= old`
- `check_meet_laws(samples, meet_fn)` — idempotence, commutativity, associativity, join/meet absorption, and `leq` consistency
- `check_threshold_widening_laws(samples, thresholds)` — extensiveness, right-monotonicity, and refinement over unbounded `widen`
- `check_join_laws(samples, join_fn)` — checks idempotence, commutativity, and associativity on a raw non-bottom `(T, T) -> T` callback

---

## Formal SMT Verification (`moon prove`)

Alongside the runtime law verifiers above, `datalog/lattice/laws.mbtp` formally proves **41 algebraic lemmas** (`47 goals proved` on Linux CI `z3 4.13.3`; Why3 leaf goal splitting varies slightly across Z3 versions) directly over the `#proof_pure` implementations via `moon -C datalog prove lattice` (enforced as a blocking Linux CI gate on `dev` and `main`):

- **Z3 SMT-proved**: `MinInt`, `MaxInt`, `BoolOr`, `BoolAnd`, and `Flat[Int64]` (idempotence, commutativity, associativity, `Bottom` identity, `Top` absorption where bounded, `leq`/`join` consistency, join upper bounds, and `Flat[Int64]` partial-order axioms + join monotonicity).
- **Property- & differential-tested**: `MinFloat`, `MaxFloat`, `ValSet[T]`, and `Interval` (join, meet, saturating arithmetic, widening, threshold widening, and narrowing) are verified via `test/lattice_test.mbt` and `scripts/lattice_diff.py`. Formal `Interval` SMT lemmas are deferred pending an upstream MoonBit `moonc-prove` fix for labelled enum constructors (`Range(lo~, hi~)`: `Error [4207]` in `#proof_pure` bodies and `Error [3002]` in `.mbtp` pattern matches).

---

## Further Reading

- [`wehhew/latticelog` Overview & Quick Start](https://github.com/wehhew/latticelog/blob/main/datalog/README.md)
- [DSL Semantics & 10-Lattice Selection Handbook](https://github.com/wehhew/latticelog/blob/main/docs/02-dsl-and-lattices.md)
- [E006 Monotonicity & Stratification Troubleshooting](https://github.com/wehhew/latticelog/blob/main/docs/03-e006-and-diagnostics.md)
- [Architecture, Budgets & Transaction Recovery](https://github.com/wehhew/latticelog/blob/main/docs/06-architecture-and-budgets.md)
