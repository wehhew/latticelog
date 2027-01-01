# DSL Semantics & 10-Lattice Selection Handbook

This guide walks through the full `latticelog` DSL syntax, how to pick the right auto-merging table type among all 10 options, how to add and test custom merge rules and functions, and how aggregations (`agg`) and quiet row-skipping (`Skip`) behave.

---

## Complete DSL Grammar Tour

Comments use `// line comments` and `/* block comments */`. Every statement ends with a period `.`. After declaring your tables, facts and rules can appear in any order — or be loaded across multiple `Engine::load_program` calls.

### 1. Declaring Tables (`rel` and `lat`)

```datalog
rel Edge(src: Str, dst: Str, w: Int).      // Named columns
rel Pair(Str, Str).                        // Unnamed columns auto-named `_0`, `_1`
rel HasCycle().                            // 0-arity relation (boolean flag fact)

lat Dist(src: Str, dst: Str; cost: Min<Int>).  // Mandatory `;` before lattice column
lat Alert(; flag: BoolOr).                     // 0-key lattice (global scalar)
lat Score(u: Str; Max<Float>).                 // Omitted value name defaults to `value`
```

- **Built-in column types (`ColType`)**: use the exact names `Int`, `Float`, `Bool`, `Str`, `Set`, `Interval`, or `Any`. Aliases such as `String`, `Int?`, or lowercase `set` are rejected with `E001`.
- **One value column per `lat`**: v0.2 allows exactly one auto-merging value column after `;`.
- **No name collisions (`E009`)**: column names must be unique within a table, and table names cannot reuse any of the 51 built-in or registered custom function names.

### 2. Input Facts & Special Values

Input facts can use constant expressions — they are evaluated immediately when loaded:

<!-- doc-test: skip reason="fact literal snippet referencing section 1 tables" -->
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

- Positive `9223372036854775808` overflows signed 64-bit `Int` (`E011`), while `-9223372036854775808` is accepted directly.
- If a fact expression yields `Skip` (for example, `Fact("k", flat_unwrap(Top)).`), that fact is quietly ignored instead of crashing.

### 3. Rules, `not` vs `!`, and `let` Bindings

<!-- doc-test: skip reason="abstract rule grammar template" -->
```datalog
Head(k1, k2; val_expr) :- PosAtom(k1, x), not Denied(k1, _), let y = x + 1, !str_starts_with(k1, "tmp_"), y > 0.
```

- **Keep positive table matches simple (`PosAtom`)**: arguments inside a table match can only be variables, `_` wildcards, or literals. Writing math directly inside a match (like `Edge(a, b + 1)`) raises `E001` — compute it with `let` instead.
- **Two different kinds of negation — `not Atom(...)` vs `!expr`**:
  - `not Atom(...)` checks that **no matching row exists in a table** (`not Denied(u, _)` or `not Score(u; 99)`). Writing `not (x > 0)` raises `E001`; writing `not is_top(v)` raises `E005` with a hint to use `!is_top(...)`.
  - `!expr` flips any boolean expression (`!is_top(v)`, `!str_starts_with(...)`).
- **No chained comparisons**: write `a < b && b < c`, not `a < b < c` (`E001`).
- **Flexible `let` order & matching an existing variable (`CheckLetEq`)**:
  - `let` and `agg` clauses can appear in **any order**, as long as they don't form a circular dependency (a cycle like `let a = b, let b = a` raises `E002`).
  - If `let y = x + 1` targets a plain variable `y` that is *already* matched by a table atom (for example, `Node(x), let y = x + 1, Edge(x, y)`), the engine checks that `y == x + 1` (`CheckLetEq`) instead of shadowing `y`.
  - A `let` target cannot unify with a lattice variable that is still changing inside the same loop (`E006`), and an `agg` output variable cannot reuse any already-bound variable name (`E002`).

---

## Choosing Among the 10 Auto-Merging Table Types (Lattices)

Every built-in and custom `lat` table starts with missing keys representing "not computed yet" (`VAL_BOTTOM`). Once a key receives values, the table merges them using one of these 10 strategies:

| DSL Lattice | Stored Type | How Values Merge (`join`) | Best Used For | Safe Operations Inside a Loop (see [Guide 03](03-e006-and-diagnostics.md)) |
| :--- | :--- | :--- | :--- | :--- |
| `Min<Int>` | `Int` | Smaller wins (`min`) | Shortest paths, minimum hops, cost, latency | `d + c`, `d - c`, `d * k` (`k >= 0` lit), `min_val`, `max_val`, `d <= k`, `d < k` |
| `Max<Int>` | `Int` | Larger wins (`max`) | Longest critical path in a DAG, max risk/priority | `d + c`, `d - c`, `d * k` (`k >= 0` lit), `min_val`, `max_val`, `d >= k`, `d > k` |
| `Min<Float>` | `Float` | Finite double, smaller wins (`min`) | Minimum continuous weight/cost | Same direction as `Min<Int>`; `to_int` -> `Min<Int>` |
| `Max<Float>` | `Float` | Finite double, larger wins (`max`) | Max confidence, reliability, bottleneck capacity | Same direction as `Max<Int>`; `to_int` -> `Max<Int>` |
| `BoolOr` | `Bool` | `false` can upgrade to `true` (`\|\|`) | "Any path reaches this", taint/alert flags | Bare `b`, `b == true`, `\|\|`, `&&` |
| `BoolAnd` | `Bool` | `true` can downgrade to `false` (`&&`) | "Every path passes this check" | `!b`, `b == false`, `&&`, `\|\|` (bare `b` is **unsafe** in a loop!) |
| `SetUnion` | `Set` | Sets only grow (`union`) | Reachable nodes, points-to sets, merged roles | `x in s`, `is_subset(disc, s)`, `union`, `intersect`, `diff(s, disc)`, `size(s)` (`Mono(MaxInt)`) |
| `Flat<T>` | `T` + `Top` | Matching values stay; conflicts become `Top` | Constant propagation, conflict detection | `is_top(c)`, `c == Top`, `flat_add`, `flat_sub`, `flat_mul` (`Flat<Int>` / `Flat<Float>` only inside a loop) |
| `Interval` | `Interval` | Bounding range grows (hull + loop cutoff) | Range analysis, loop bounds, SLA windows | `iv_add`, `iv_sub`, `iv_mul`, `iv_meet`, `iv_join`, `iv_lo_le`, `iv_hi_ge`, `iv_contains`, `iv_not_empty` |
| `CustomName` | User `Value` | Registered via `Engine::register_lattice` | Custom range cutoffs, security labels, version vectors | Custom functions registered with `is_monotone=true` |

> **Note (`SetUnion`):** `x in s` is a **boolean membership filter** (`x` must already be bound by a positive atom or `let`), not a set-unnesting generator — writing `t in parts` after `let parts = str_split_set(...)` with unbound `t` raises `E002`.

### Four Subtle Behaviors Worth Knowing

1. **`IntervalEmpty` is NOT a missing key (`VAL_BOTTOM`)**: a missing key means "no row exists for this key yet" (so positive matches never see it). `IntervalEmpty` is a real stored fact meaning "we analyzed this key and proved its range is empty" (`Bottom < IntervalEmpty < [lo, hi]`). Merging `IntervalEmpty` with `[1, 5]` returns `[1, 5]`, and interval math (`iv_add`, `iv_sub`, `iv_mul`) with `IntervalEmpty` stays `IntervalEmpty`.
2. **`flat_mul(Top, 0) == 0`**: multiplying a conflicting/unknown value (`Top`) by `0` (or `0.0` for floats) still yields `0` (`0.0`) on either side, keeping results precise across unknown branches. Types are checked *before* zero absorption, so `flat_mul("oops", 0)` still raises `E004`.
3. **Clean, deterministic floats (`-0.0 -> +0.0`, no `NaN`/`±Infinity`)**: every float literal, calculation, `Min<Float>`, and `Max<Float>` normalizes `-0.0` to `+0.0` and rejects `NaN` or `±Infinity` with `FloatNonFinite` (`E012`) so all 4 targets produce bit-identical results.
4. **Automatic loop cutoff (`widen_delay`), thresholds & bounded narrowing**: set via `EngineConfig::new(widen_delay=k, widen_thresholds=..., narrow_iterations=n)` (defaults `3`, `[]`, `0`). Inside a recursive loop, the initial insert starts at `upgrades = 0`. The first `k` updates merge normally with `join`; on update `k + 1`, the engine calls `widen(old, joined)` (always passing `joined = join(old, candidate)`) to jump growing bounds to the next threshold or `-∞`/`+∞` so the loop is guaranteed to finish (`RunStats::widening_applied()` counts only strict jumps where `widen(old, joined) != joined`). When `narrow_iterations > 0` and a stratum actually widened, the engine runs up to `n` descending narrowing iterations to tighten narrowable lattices (`Interval` or custom `narrow`) while preserving a sound Tarski post-fixpoint $T_P(I^*) \sqsubseteq I^*$ (in mixed SCCs that combine a narrowable lattice with non-narrowable `rel`/lattice tables, narrowing tightens only the narrowable lattice tables rather than retracting/recomputing non-narrowable relations in the same SCC). Because widening (*Cousot widening*) depends on update order across separate rounds, any recursive phase containing a widenable lattice automatically recomputes from scratch when upstream inputs change — guaranteeing that incremental updates always match a fresh run (`incremental == fresh`).

---

## Custom Lattices & Custom Functions

Register custom lattices and functions on an `Engine` **before** calling `load_program(...)`.

- **Missing keys are handled for you**: the engine manages `VAL_BOTTOM` internally, so your `join`, `leq`, `widen`, and optional `narrow` callbacks **only ever receive real, non-bottom `Value`s**.
- **Runtime guards on `widen` and `narrow`**: every custom `widen(old, joined)` result `w` must cover both inputs (`old <= w` and `joined <= w`, checked via `leq` if provided or `join(x, w) == w` otherwise), and every optional custom `narrow(old, rhs)` result `n` (invoked when `narrow_iterations > 0` and `rhs <= old`) must satisfy the sandwich law `rhs <= n <= old`. Violating either guard aborts with `InvalidLatticeResult` (`E016`).
- **MoonBit 1.0 qualified trait calls (`+implicit_impl_as_method`)**: when building on types from `wehhew/latticelog/lattice`, call trait methods explicitly via `@lattice.Lattice::join(a, b)`, `@lattice.Lattice::leq(a, b)`, `@lattice.WideningLattice::widen(a, b)`, and `@lattice.WideningLattice::narrow(a, b)`.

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

Passing `is_monotone=true` to `Engine::register_fn(name, arity, is_monotone=true, f)` tells the static `E006` checker that `name(...)` is safe to call inside a recursive loop. Every active lattice argument passed to it from that loop must share the same `LatticeKind`, producing `Mono(L)`. Because the engine cannot read inside arbitrary MoonBit closures at load time, **you** are promising that feeding a better/larger input never makes the output move backward (`x <= y => f(x) <= f(y)`).

### Testing Your Custom Lattice Laws

Import `"wehhew/latticelog/lattice"` in your test package to verify that your custom `join`, `leq`, `widen`, `narrow`, `meet`, and threshold widening behave consistently (same result regardless of order or duplicates, `widen` never shrinks, and `narrow` stays within `[rhs, old]`):

```moonbit
test "verify custom join and lattice laws" {
  // 1) Raw non-bottom join callback (checks idempotence, commutativity, associativity)
  let raw_join = fn(a : Int64, b : Int64) -> Int64 { if a < b { a } else { b } }
  assert_eq(@lattice.check_join_laws([0L, 1L, 5L, -3L], raw_join), None)

  // 2) Full `Lattice` / `BoundedLattice` / `WideningLattice` / Stage 9 law verifiers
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
  assert_eq(@lattice.check_narrowing_laws(ivs), None)
  assert_eq(@lattice.check_meet_laws(ivs, @lattice.Interval::meet), None)
  assert_eq(@lattice.check_threshold_widening_laws(ivs, [0L, 10L, 100L]), None)
}
```

If a check fails, `LawViolation` pinpoints the exact sample indices and reason (`NotIdempotent`, `NotCommutative`, `NotAssociative`, `BottomNotIdentity`, `LeqInconsistent`, `TopNotAbsorbing`, `WidenNotExtensive`), while Stage 9 verifiers (`check_narrowing_laws` / `check_narrow_fn_laws`, `check_meet_laws`, `check_threshold_widening_laws`) return dedicated `NarrowLawViolation`, `MeetLawViolation`, and `ThresholdWidenViolation` diagnostics.

In addition to these runtime law checkers, the built-in `MinInt`, `MaxInt`, `BoolOr`, `BoolAnd`, and `Flat[Int64]` lattices are formally verified by Z3 SMT (`moon -C datalog prove lattice`, 41 lemmas / `47 goals proved` on Linux CI `z3 4.13.3` in `datalog/lattice/laws.mbtp`) as a blocking Linux CI gate. `MinFloat`, `MaxFloat`, `ValSet[T]`, and `Interval` remain verified by property and differential testing (`Interval` SMT lemmas await an upstream `moonc-prove` fix for labelled enum constructors `Range(lo~, hi~)`).

---

## Aggregations (`agg`) & Quiet Row-Skipping (`Skip`)

### Running Aggregations Across Phases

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

- **Automatic group-by keys**: any variable inside `over Atom(...)` that was already matched earlier in the rule (`d` above) becomes a group-by key; brand-new variables (`amt`) belong only to the aggregate.
- **Must finish in an earlier phase**: `agg` always forces the aggregated table to complete in an earlier phase before summarizing it (feeding an aggregate back into the same table raises `E003`).
- **What happens on an empty group**:
  - `count()` -> `Int(0L)` (takes zero arguments; `count(x)` is a syntax error `E001`).
  - `count_distinct(col)` -> `Int(0L)` (accepts any column type; `AggProofSummary` records `op: "count_distinct"` and `matched_count` = total matched rows).
  - `collect_set(col)` -> `Set([])` (accepts any column type; deduplicated `Set` charged to `max_arena_cells` and capped at `MAX_SET_DEPTH = 64`; `AggProofSummary` records `op: "collect_set"`).
  - `sum(col)` -> `Int(0L)` for `Int`/`Min<Int>`/`Max<Int>`/unbound `Any`; `Float(0.0)` for `Float`/`Min<Float>`/`Max<Float>` (or `Any` unified with an outer `Float`).
  - `min(col)` / `max(col)` -> `Skip` (quietly skips that rule match instead of inventing `0` or `INT64_MAX`).
- **Order-independent math & type safety**:
  - **`Int` `sum`**: adds numbers in a **128-bit two's-complement accumulator** (no `BigInt` overhead), so row order never causes a false overflow midway (e.g., `[INT64_MIN, INT64_MIN, INT64_MAX, INT64_MAX]` evaluates cleanly to `-2L`). It raises `E011` only if the true final sum exceeds signed 64-bit bounds.
  - **`Float` `sum`**: sorts matched rows in canonical primary-key order before summing left-to-right with `canon_float(acc + d)` — bit-identical across all 4 targets, rejecting `NaN`/`±Infinity` with `E012`.
  - **Numeric columns only**: `sum`/`min`/`max` statically reject non-numeric columns (`Interval`, `Flat<T>`, `Str`, `Set`, `Bool`) with `E004`. To aggregate bounds from an `Interval` table, extract them in a later phase using `iv_lo`/`iv_hi` (which turn `IntervalEmpty` and widened `±infinity` bounds into `Skip`) or check `iv_is_bounded(r)` first.

### How `Skip` Works (Kleene 3-Valued Logic) & Three Pitfalls

Five operations quietly return **`Skip`** (drop the current row match) instead of crashing at runtime:
- **`iv_lo(r)`** when `r` is `IntervalEmpty` or has no lower bound (`-infinity`),
- **`iv_hi(r)`** when `r` is `IntervalEmpty` or has no upper bound (`+infinity`),
- **`flat_unwrap(x)`** when `x` is `Top`,
- **`parse_int(s)`** when `s` does not strictly match pure-ASCII `^[+-]?[0-9]+$` (no automatic whitespace trimming) or overflows `Int64` (passing a non-`Str` from an `Any` column still raises `TypeMismatch`), and
- **`agg min` / `agg max`** on an empty group.

Inside boolean filters, `Skip` follows three-valued short-circuit rules (**Kleene 3VL**, evaluated left-to-right):

| Expression | Result | What It Means in Practice |
| :--- | :--- | :--- |
| `Skip \|\| true` / `true \|\| Skip` | `true` | A definite `true` side rescues a `Skip` side (the rule fires). |
| `Skip \|\| false` / `false \|\| Skip` | `Skip` | The current row match is dropped. |
| `false && Skip` / `Skip && false` | `false` | A definite `false` short-circuits to `false`. |
| `true && Skip` / `Skip && true` | `Skip` | The current row match is dropped. |
| `!Skip` | `Skip` | **Negating `Skip` NEVER turns it into `true`!** |

**Three `Skip` Pitfalls to Watch Out For**:
1. **`!(flat_unwrap(f) == 5)` silently drops `Top` rows**: when `f` is `Top`, `flat_unwrap(f)` produces `Skip`, so `!(Skip == 5)` becomes `!Skip == Skip`. If you want `Top` rows to match as well, write `is_top(f) || flat_unwrap(f) != 5` (`true || Skip == true`).
2. **An unused `let` still filters rows**: writing `let _unused = iv_lo(r)` or `let tmp = flat_unwrap(c)` still skips the match whenever the expression evaluates to `Skip`. Inside a recursive loop, even an unused unsafe `let` is rejected with `E006`.
3. **Combining `Skip` with `BoolOr`/`BoolAnd` inside a loop**: combining a `Skip`-capable expression with a same-loop `BoolOr` via `&&` (e.g., `(flat_unwrap(f) == 0) && b`) or with `BoolAnd` via `||` can flip backwards as the boolean updates (`Skip && false == false > Bottom`, while `Skip && true == Skip`), so the static checker rejects it with `E006`. The safe counterparts (`Skip || BoolOr` and `Skip && BoolAnd`) remain allowed.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md) *(you are here)*
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
