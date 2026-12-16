# DSL Semantics & 10-Lattice Selection Handbook

This guide covers the complete `latticelog` DSL grammar, how to pick the right lattice among all 10 families, how to register and verify custom lattices/functions, and the exact semantics of aggregations (`agg`) and Kleene 3-valued `Skip`.

---

## Complete DSL Grammar Tour

Comments support `// line comments` and `/* block comments */`. Statements terminate with `.` and may appear in any order after their declarations (or across multiple `Engine::load_program` calls).

### 1. Declarations (`rel` and `lat`)

```datalog
rel Edge(src: Str, dst: Str, w: Int).      // Named columns
rel Pair(Str, Str).                        // Unnamed columns auto-named `_0`, `_1`
rel HasCycle().                            // 0-arity relation (boolean flag fact)

lat Dist(src: Str, dst: Str; cost: Min<Int>).  // Mandatory `;` before lattice column
lat Alert(; flag: BoolOr).                     // 0-key lattice (global scalar)
lat Score(u: Str; Max<Float>).                 // Omitted value name defaults to `value`
```

- **Canonical `ColType` names** are strictly `Int`, `Float`, `Bool`, `Str`, `Set`, `Interval`, `Any` (aliases such as `String`, `Int?`, or lowercase `set` are rejected with `E001`).
- **One lattice column per `lat`**: v0.1 supports exactly one lattice value column after `;`.
- **Name hygiene (`E009`)**: column names must be unique within a declaration, and relation/lattice names cannot shadow any of the 34 built-in or registered custom function names.

### 2. Ground Facts & Special Literals

Ground facts evaluate full constant expressions at load time:

```datalog
Edge("a", "b", 4).
Edge("b", "c", -9223372036854775808).      // Direct INT64_MIN literal supported
HasCycle().
Alert(; true).
Reach("a"; set["a", "b"]).                 // Set literal (`set[]` for empty set)
Bounds("x"; IntervalEmpty).                // Explicit empty interval (> Bottom)
Bounds("y"; iv(0, 10)).                    // Constant builtin expression
ConstVal("k"; Top).                        // `Top` valid strictly in `Flat<T>` / `Any`
```

- Positive `9223372036854775808` overflows signed `Int64` (`E011`); `-9223372036854775808` is valid.
- If a ground fact expression evaluates to `Skip` (e.g., `Fact("k", flat_unwrap(Top)).`), that fact is silently skipped.

### 3. Rules, `not` vs `!`, and Acyclic `let` DAG (`CheckLetEq`)

```datalog
Head(k1, k2; val_expr) :- PosAtom(k1, x), not Denied(k1, _), let y = x + 1, !str_starts_with(k1, "tmp_"), y > 0.
```

- **Positive body atoms (`PosAtom`)**: only variables, `_` wildcards, or literals are allowed inside body atom arguments (complex expressions like `Edge(a, b + 1)` raise `E001`; bind them via `let`).
- **Stratified negation (`not Atom(...)`) vs boolean negation (`!expr`)**:
  - `not Atom(...)` is **strictly for relation negation** (`not Denied(u, _)` or `not Score(u; 99)`). Writing `not (x > 0)` raises `E001`; writing `not is_top(v)` raises `E005` with a hint to use `!is_top(...)`.
  - `!expr` negates any `Bool` expression.
- **No chained comparisons**: write `a < b && b < c`, never `a < b < c` (`E001`).
- **Acyclic `let` DAG & `CheckLetEq`**:
  - `let` and `agg` bindings may appear in **any order** as long as their dependency graph is acyclic (cyclic `let` raises `E002`).
  - If `let y = x + 1` targets a discrete variable `y` that is *also* bound by a `PosAtom` (e.g., `Node(x), let y = x + 1, Edge(x, y)`), the engine compiles it to `CheckLetEq` (equality unification) rather than shadowing.
  - A `let` target cannot unify with an active same-SCC lattice variable (`E006`), and an `agg` target cannot shadow any existing variable (`E002`).

---

## 10-Lattice Decision Guide

Every built-in and custom lattice is **uniformly lifted** above internal `VAL_BOTTOM` (absent key):

| DSL Lattice | Element Type | Order & `join` | Best Used For | Same-SCC Monotone Ops (see [Guide 03](03-e006-and-diagnostics.md)) |
| :--- | :--- | :--- | :--- | :--- |
| `Min<Int>` | `Int` | Smaller is higher (`min`) | Shortest paths, minimum hop/cost/latency | `d + c`, `d - c`, `d * k` (`k >= 0` lit), `min_val`, `max_val`, `d <= k`, `d < k` |
| `Max<Int>` | `Int` | Larger is higher (`max`) | Critical-path DAGs, max risk/priority | `d + c`, `d - c`, `d * k` (`k >= 0` lit), `min_val`, `max_val`, `d >= k`, `d > k` |
| `Min<Float>` | `Float` | Canonical finite double, `min` | Minimum continuous weight/cost | Same polarity as `Min<Int>`; `to_int` -> `Min<Int>` |
| `Max<Float>` | `Float` | Canonical finite double, `max` | Max confidence, reliability, bottleneck capacity | Same polarity as `Max<Int>`; `to_int` -> `Max<Int>` |
| `BoolOr` | `Bool` | `Bottom < false < true` (`\|\|`) | Existential reachability, taint/alert flags | Bare `b`, `b == true`, `\|\|`, `&&` |
| `BoolAnd` | `Bool` | `Bottom < true < false` (`&&`) | Universal invariants ("all paths verified") | `!b`, `b == false`, `&&`, `\|\|` (bare `b` is **non-monotone**!) |
| `SetUnion` | `Set` | `Bottom < set[] < {x} < ...` (`union`) | Points-to sets, reachable nodes, merged roles | `x in s`, `union`, `intersect`, `diff(s, disc)`, `size(s)` (`Mono(MaxInt)`) |
| `Flat<T>` | `T` + `Top` | `Bottom < Const(v) < Top` | Constant propagation, conflict detection | `is_top(c)`, `c == Top`, `flat_add`, `flat_sub`, `flat_mul` |
| `Interval` | `Interval` | `Bottom < IntervalEmpty < [lo, hi]` (hull join + Cousot widening) | Range analysis, loop bounds, SLA windows | `iv_add`, `iv_sub`, `iv_mul`, `iv_lo_le`, `iv_hi_ge`, `iv_contains`, `iv_not_empty` |
| `CustomName` | User `Value` | Registered via `Engine::register_lattice` | Threshold-widened intervals, security labels, version vectors | Custom functions registered with `is_monotone=true` |

### Four Critical Lattice Subtleties

1. **`IntervalEmpty` vs `VAL_BOTTOM`**: `VAL_BOTTOM` means the key does not exist in the table (positive atoms never match it). `IntervalEmpty` is a stored fact strictly above `Bottom` (`Bottom < IntervalEmpty < [lo, hi]`). It is the identity of `Interval` join (`join(IntervalEmpty, [1, 5]) == [1, 5]`) and absorbs in `iv_add`, `iv_sub`, and `iv_mul`.
2. **`flat_mul(Top, 0) == 0`**: Both `flat_mul(Top, 0)` and `flat_mul(0, Top)` (and `0.0` for floats) evaluate to `0` (`0.0`), preserving precision across unknown branches. Both operands are type-checked *before* zero absorption, so `flat_mul("oops", 0)` still raises `E004`.
3. **Canonical `-0.0 -> +0.0` & Finite Floats**: Every float literal, arithmetic result, `Min<Float>`, and `Max<Float>` normalizes `-0.0` to `+0.0` and rejects `NaN`/`±Infinity` with `FloatNonFinite` (`E012`) for 4-target bit-identity.
4. **Per-Key `widen_delay` Upgrades**: Configured via `EngineConfig::new(widen_delay=k)` (default `3`). Inside a recursive stratum, initial key insertion starts at `upgrades = 0`; the first `k` strict upward transitions use `join`, and transition `k + 1` calls `widen(old, joined)` (always passing `joined = join(old, candidate)`). With `widen_delay=2`, a loop `[0,0] -> [0,1] -> [0,2] -> [0,3]` widens on upgrade 3 to `[0, +inf]`. Because Cousot widening is not associative across incremental rounds, widenable recursive strata automatically recompute on upstream edits to preserve `incremental == fresh`.

---

## Custom Lattices & Custom Functions

Register custom lattices and functions on an `Engine` **before** calling `load_program(...)`.

- **Automatic `VAL_BOTTOM` lifting**: The engine handles key absence internally. Your `join`, `leq`, and `widen` callbacks **only ever receive non-bottom `Value`s**.
- **Runtime `widen` extensiveness guard**: Every custom `widen(old, joined)` result `w` is checked for `old <= w` and `joined <= w` (using `leq` if provided, or `join(x, w) == w` otherwise). Any violation aborts with `InvalidLatticeResult` (`E016`).
- **Qualified trait calls (`+implicit_impl_as_method`)**: When reusing `wehhew/latticelog/lattice` types in MoonBit 1.0, invoke trait methods via `@lattice.Lattice::join(a, b)`, `@lattice.Lattice::leq(a, b)`, and `@lattice.WideningLattice::widen(a, b)`.

```moonbit
fn to_iv(v : @latticelog.Value) -> @lattice.Interval raise @latticelog.DatalogError {
  match v {
    IntervalEmpty => @lattice.Interval::empty()
    Interval(lo~, hi~) => @lattice.Interval::range(lo~, hi~)
    _ => raise @latticelog.DatalogError::type_mismatch("expected Interval")
  }
}

fn from_iv(iv : @lattice.Interval) -> @latticelog.Value {
  match iv {
    Bottom | Empty => IntervalEmpty
    Range(lo~, hi~) => Interval(lo~, hi~)
  }
}

fn setup_threshold_engine() -> @latticelog.Engine raise @latticelog.DatalogError {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=1),
  )
  eng.register_lattice(
    "ThreshIv",
    @latticelog.LatticeOps::new(
      join=(a, b) => from_iv(@lattice.Lattice::join(to_iv(a), to_iv(b))),
      leq=(a, b) => @lattice.Lattice::leq(to_iv(a), to_iv(b)),
      widen=(old, joined) => {
        match joined {
          Interval(lo=Some(l), hi=Some(h)) if h - l > 10L =>
            Interval(lo=None, hi=None)
          _ =>
            from_iv(@lattice.WideningLattice::widen(to_iv(old), to_iv(joined)))
        }
      },
    ),
  )
  // Default `is_monotone=false`: discrete-only (cannot take active same-SCC lattice args)
  eng.register_fn("thresh_iv", 2, args => {
    match (args[0], args[1]) {
      (Int(lo), Int(hi)) => Interval(lo=Some(lo), hi=Some(hi))
      _ => raise @latticelog.DatalogError::type_mismatch("thresh_iv expects (Int, Int)")
    }
  })
  // `is_monotone=true`: promises a <= b => thresh_add(a, d) <= thresh_add(b, d)
  eng.register_fn("thresh_add", 2, is_monotone=true, args => {
    match args[1] {
      Int(d) => from_iv(to_iv(args[0]).add(@lattice.Interval::point(d)))
      _ => raise @latticelog.DatalogError::type_mismatch("thresh_add expects Int delta")
    }
  })
  eng
}
```

### What `is_monotone=true` Promises

When you pass `is_monotone=true` to `Engine::register_fn(name, arity, is_monotone=true, f)`, the static `E006` checker allows calling `name(...)` inside a recursive SCC and combines the tones of its arguments (all active lattice arguments must share the same `LatticeKind`, producing `Mono(L)`). Because the engine cannot inspect arbitrary MoonBit closures statically, **you** guarantee that `f` preserves the lattice order (`x <= y => f(x) <= f(y)`).

### Verifying Lattice Laws in Unit Tests

Import `"wehhew/latticelog/lattice"` in your test package to verify semilattice laws before registering a custom lattice:

```moonbit
test "verify custom join and lattice laws" {
  // 1) Raw non-bottom join callback (checks idempotence, commutativity, associativity)
  let raw_join = fn(a : Int64, b : Int64) -> Int64 { if a < b { a } else { b } }
  assert_eq(@lattice.check_join_laws([0L, 1L, 5L, -3L], raw_join), None)

  // 2) Full `Lattice` / `BoundedLattice` / `WideningLattice` trait implementations
  let ivs : Array[@lattice.Interval] = [
    @lattice.Interval::bottom(),
    @lattice.Interval::empty(),
    @lattice.Interval::point(0L),
    @lattice.Interval::range(lo=Some(0L), hi=Some(10L)),
    @lattice.Interval::top(),
  ]
  assert_eq(@lattice.check_lattice_laws(ivs), None)
  assert_eq(@lattice.check_bounded_lattice_laws(ivs), None)
  assert_eq(@lattice.check_widening_laws(ivs), None)
}
```

`LawViolation` returns exact failing sample indices (`NotIdempotent`, `NotCommutative`, `NotAssociative`, `BottomNotIdentity`, `LeqInconsistent`, `TopNotAbsorbing`, `WidenNotExtensive`).

---

## Aggregations (`agg`) & Kleene 3VL `Skip` Pitfalls

### Stratified Aggregation Rules

```datalog
rel Dept(d: Str).
rel Salary(d: Str, emp: Str, amt: Int).
rel Payroll(d: Str, headcount: Int, total: Int).
rel Peak(d: Str, highest: Int).

Payroll(d, n, s) :-
  Dept(d),
  let n = agg count() over Salary(d, _, _),
  let s = agg sum(amt) over Salary(d, _, amt).

Peak(d, hi) :- Dept(d), let hi = agg max(amt) over Salary(d, _, amt).
```

- **Group-by inference**: variables inside `over Atom(...)` that are already bound in an outer `PosAtom` or earlier `let`/`agg` become group-by keys (`d` above); fresh variables (`amt`) are local to the aggregate.
- **Strict stratum boundary**: `agg` always forces the aggregated relation into a strictly lower stratum (`E003` if cyclic).
- **Exact empty-group semantics**:
  - `count()` → `Int(0L)` (takes zero arguments; `count(x)` is a syntax error `E001`).
  - `sum(col)` → `Int(0L)` for `Int`/`Min<Int>`/`Max<Int>`/unbound `Any`; `Float(0.0)` for `Float`/`Min<Float>`/`Max<Float>` (or `Any` unified with an outer `Float`).
  - `min(col)` / `max(col)` → `Skip` (silently skips the rule binding instead of fabricating `0` or `INT64_MAX`).
- **Order-independent precision & safety**:
  - **`Int` `sum`**: folds in a zero-`BigInt` **128-bit two's-complement accumulator**, so intermediate order never causes false overflows (e.g. `[INT64_MIN, INT64_MIN, INT64_MAX, INT64_MAX]` evaluates cleanly to `-2L`). Raises `E011` only if the true final sum exceeds signed 64-bit bounds.
  - **`Float` `sum`**: sorts matched rows in **canonical logical primary-key order** before left-folding with `canon_float(acc + d)` — bit-identical across all 4 targets, rejecting `NaN`/`±Infinity` with `E012`.
  - **Rejecting non-numeric & widened bounds**: `sum`/`min`/`max` statically reject non-numeric columns (`Interval`, `Flat<T>`, `Str`, `Set`, `Bool`) with `E004`. When aggregating bounds from an `Interval` lattice, extract them in a higher stratum using `iv_lo`/`iv_hi` (which turn `IntervalEmpty` and widened `±infinity` bounds into `Skip`) or guard explicitly with `iv_is_bounded(r)`.

### Kleene 3-Valued Logic (`Skip`) Truth Table & Pitfalls

Four operations produce `Skip` rather than raising a runtime error: **`iv_lo(r)`** (on `IntervalEmpty` or `-infinity`), **`iv_hi(r)`** (on `IntervalEmpty` or `+infinity`), **`flat_unwrap(x)`** (on `Top`), and **empty-group `agg min`/`agg max`**.

Inside filters and expressions, `Skip` follows **Kleene 3-valued logic** (left-to-right short-circuiting):

| Expression | Result | Why It Matters |
| :--- | :--- | :--- |
| `Skip \|\| true` / `true \|\| Skip` | `true` | A definite `true` branch rescues a `Skip` branch (rule fires). |
| `Skip \|\| false` / `false \|\| Skip` | `Skip` | Drops the current binding. |
| `false && Skip` / `Skip && false` | `false` | A definite `false` short-circuits to `false`. |
| `true && Skip` / `Skip && true` | `Skip` | Drops the current binding. |
| `!Skip` | `Skip` | **Negation never turns `Skip` into `true`!** |

**Three `Skip` Pitfalls to Avoid**:
1. **`!(flat_unwrap(f) == 5)` drops `Top` rows**: When `f` is `Top`, `flat_unwrap(f)` is `Skip`, so `!(Skip == 5)` evaluates to `!Skip == Skip`. If you want `Top` rows to match too, write `is_top(f) || flat_unwrap(f) != 5` (`true || Skip == true`).
2. **Unused `let` still filters**: Writing `let _unused = iv_lo(r)` or `let tmp = flat_unwrap(c)` skips the binding whenever the expression yields `Skip`. Inside a recursive SCC, even an unused `NonMono` `let` is rejected with `E006`.
3. **Same-SCC Kleene `Skip` monotonicity hazard**: Combining a `Skip`-capable expression with a same-SCC `BoolOr` via `&&` (e.g. `(flat_unwrap(f) == 0) && b`) or with `BoolAnd` via `||` breaks monotonicity (`Skip && false == false > Bottom`, whereas `Skip && true == Skip`) and is statically rejected by `E006`. The monotone counterparts (`Skip || BoolOr` and `Skip && BoolAnd`) remain legal.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md) *(you are here)*
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
