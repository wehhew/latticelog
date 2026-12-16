# E006 Monotonicity, Stratification & Diagnostics

When a recursive rule reads a lattice value that is still changing, non-monotone operations (such as `d >= 10` on `Min<Int>` or bare `b` on `BoolAnd`) can fire on an early iteration and become invalid later, destroying fixpoint soundness. `latticelog` catches these bugs **statically at load time** via Tarjan SCC stratification (`E003`) and two-pass domain-indexed **E006** monotonicity checking.

---

## How `latticelog` Stratifies Programs

Static checking runs in two coordinated passes over the dependency graph (`BodyRel -> HeadRel`):

1. **Pass 1 (Per-Atom Edge Labeling + Tarjan SCC)**:
   - Every `not Atom(...)` and `agg ... over Atom(...)` emits a `Strict` dependency edge.
   - Each positive lattice body atom is tested against the rule; any non-monotone read labels that edge `Strict` (`E006`).
   - Tarjan's SCC algorithm orders strongly connected components from leaves to heads. If any `Strict` edge stays inside the **same SCC**, compilation fails with `E003` (negation/aggregate cycle) or `E006` (non-monotone lattice cycle).
2. **Pass 2 (Joint Intra-SCC `ValTone` Verification)**:
   - Relations from **strictly lower strata** have already reached fixpoint, so their columns become `Discrete` (any expression, filter, or projection is legal).
   - All lattice atoms inside the **same SCC** are activated together with domain-indexed `ValTone`:
     - `Discrete` — independent of active same-SCC lattice variables.
     - `Mono(LatticeKind)` — monotone into a specific lattice domain (mixing incompatible domains like `Min<Int>` + `Max<Int>` inside one SCC collapses to `NonMono`).
     - `NonMono` — non-monotone, antitone, key-escaping, or cross-atom lattice join → rejected with `E006`.

```mermaid
flowchart TD
  P["Parsed Rules & Declarations"] --> E["Pass 1: Label Edges (Monotone vs Strict)"]
  E --> SCC["Tarjan SCC Stratification"]
  SCC -->|"Strict edge inside same SCC"| ERR["Reject: E003 (not/agg) or E006 (lattice)"]
  SCC -->|"Cross-stratum Strict edge"| NEXT["Next Stratum (Lower Lattice = Discrete)"]
  SCC -->|"Monotone edges in SCC"| P2["Pass 2: Joint Intra-SCC ValTone Check"]
  P2 -->|"All checks pass (Mono only)"| OK["Valid Stratified Plan (PlanSummary)"]
  P2 -->|"Joint conflict / domain mix"| ERR2["Reject: E006 (NonMonotoneLatticeRead)"]
  NEXT -->|"Any filter, unwrap, or key projection allowed"| OK
```

**Golden rule of thumb**: inside a recursive SCC, only use monotone operations for that lattice; move equality checks, anti-monotone thresholds, `flat_unwrap`, `iv_lo`/`iv_hi`, and key projections into a **separate relation in the next stratum**.

---

## Full Diagnostic Code Reference (`E001`–`E019`)

Every `DatalogError` carries a stable code (`err.code()`), typed `ErrorKind` (`err.kind()`), optional `Span`, bounded source excerpt, and actionable `hint`.

| Code | `ErrorKind` | Cause | Typical Fix |
| :--- | :--- | :--- | :--- |
| `E001` | `Syntax` | Lexer/parser error (`~A(x)`, `Int?`, missing `;` in `lat`, `a < b < c`, `not (x > 0)`, empty body, nesting > 256) | Fix DSL syntax per [Guide 02](02-dsl-and-lattices.md) |
| `E002` | `UnboundVariable` | Range Restriction violation (unbound var in head, `not`, filter, `let`, `agg`) or cyclic/duplicate `let`/`agg` | Bind variable in a positive atom, use `_`, or break `let`/`agg` cycle |
| `E003` | `StratificationCycle` | Recursive cycle through `not Atom(...)` or `agg ... over Atom(...)` | Separate base recursion and negation/aggregation across strata |
| `E004` | `TypeMismatch` | Arity mismatch, `;` on `rel` or missing `;` on `lat`, mismatched column/op/fn types, `Top` outside `Flat<T>` | Align column types; convert with `to_float`/`to_int` |
| `E005` | `UnknownRelation` | Undeclared relation/lattice name, or `not fn(...)` on a function | Declare relation, fix typo, or use `!fn(...)` for booleans |
| `E006` | `NonMonotoneLatticeRead` | Non-monotone, antitone, key-escaping, or cross-domain lattice read in same SCC | Use monotone op in SCC or move read to a higher-stratum relation |
| `E007` | `UnknownLattice` | Unregistered custom lattice name in `lat` declaration | Call `eng.register_lattice(...)` before `load_program` |
| `E008` | `UnknownFunction` | Unregistered function name in expression | Fix typo or call `eng.register_fn(...)` before `load_program` |
| `E009` | `DuplicateDeclaration` | Duplicate relation/lattice/column/registration, or relation shadowing a function | Rename duplicate or conflicting symbol |
| `E010` | `DivisionByZero` | Runtime `/` or `%` by `0` / `0.0` | Guard divisor with `d != 0` or `d != 0.0` in rule body |
| `E011` | `IntegerOverflow` | Checked `Int64` overflow (`+`, `-`, `*`, `-MIN`, `MIN / -1`, `MIN % -1`, `agg sum`, `to_int`, or `+9223372036854775808`) | Retract bad EDB facts, call `clear_derived()`, or bound arithmetic |
| `E012` | `FloatNonFinite` | `NaN` or `±Infinity` in float input, arithmetic, `agg sum`, or JSON | Ensure all float inputs and intermediate values remain finite |
| `E013` | `InvalidJson` | Malformed JSON, wrong JSON shape, unknown keys (`strict_keys=true`), missing required `ShredRule` path | Validate JSON schema or mark optional `ShredRule(..., optional=true)` |
| `E014` | `JsonPrecisionError` | Fractional or out-of-range integer in JSON load, or `AsNumber` export outside `±(2^53 - 1)` | Use integer JSON values or `JsonIntEncoding::AsString` |
| `E015` | `DecodeError` | `RowView` out-of-bounds index, type mismatch, `get_int32` overflow, or `@json.FromJson` failure | Match column index/type or use `get_int64` |
| `E016` | `InvalidLatticeResult` | Custom `widen(old, joined)` violated extensiveness (`!(old <= w)` or `!(joined <= w)`) | Ensure `widen` always returns an upper bound of both inputs |
| `E017` | `ResourceLimitExceeded` | One of the 6 Wasm32 hard budgets tripped (`max_iterations`, `max_facts`, etc.) | Raise limit in `EngineConfig::new(...)` or fix runaway recursion |
| `E018` | `EngineAborted` | Operation called on an engine locked after a runtime error in `run()` | Retract bad facts if needed, then call `clear_derived()` or `reset()` |
| `E019` | `ProvenanceDisabled` | `explain()` called without `enable_provenance=true` | Construct engine with `EngineConfig::new(enable_provenance=true)` |

---

## 6 High-Frequency Anti-Patterns & Exact Fixes

### 1. Anti-Monotone Bound or Equality on `Min<Int>` Inside a Recursive SCC

In `Min<Int>`, costs move **downward** numerically (`20 -> 5`), so `d >= 10` (or `d == 1`) can stop holding once a shorter path is discovered.

**Rejected (`E006`)**:
```datalog
rel Edge(a: Str, b: Str, w: Int).
lat Dist(a: Str, b: Str; cost: Min<Int>).
Dist(a, b; w) :- Edge(a, b, w).
Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
```

```text
error[E006]: E006: non-monotone or anti-monotone filter on lattice variable in the same stratum (cycle between `Dist` and `Dist`)
  --> line 4, column 52
  |
4 | Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
  |                                                    ^~~~~~~
  = hint: move the non-monotone read of `Dist` into a separate relation in a strictly higher stratum
```

**Fix**: Keep monotone upper bounds (`d <= 100`) inside the SCC; move `d >= 10` or `d == 1` into a higher-stratum relation:
```datalog
rel Far(a: Str, b: Str).
Dist(a, b; w) :- Edge(a, b, w).
Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d <= 100.
Far(a, b) :- Dist(a, b; d), d >= 10.
```

---

### 2. Lattice Variable Escaping into a Key Column or Cross-Atom Lattice Join

Using a changing lattice value as a primary-key column (or joining two same-stratum lattice values via the same variable `Dist(x; d), Dist(y; d)`) leaks provisional intermediate values into key space that can never be retracted.

**Rejected (`E006`)**:
```datalog
lat Dist(x: Int; d: Min<Int>).
Dist(d; d + 1) :- Dist(x; d).
```

```text
error[E006]: E006: lattice variable escapes into key column of head `Dist` (cycle between `Dist` and `Dist`)
  --> line 2, column 6
  |
2 | Dist(d; d + 1) :- Dist(x; d).
  |      ^
  = hint: move the non-monotone read of `Dist` into a separate relation in a strictly higher stratum
```

**Fix**: Project converged lattice values into key columns (or join two lattice values for equality) in a separate higher-stratum relation:
```datalog
lat Dist(x: Int; d: Min<Int>).
rel DistAsKey(k: Int).
rel EqualDist(x: Int, y: Int).
DistAsKey(d) :- Dist(_; d).
EqualDist(x, y) :- Dist(x; d), Dist(y; d).
```

---

### 3. `BoolAnd` Bare Filter (`b`) & `Flat<Bool>` (`v == true`) Traps

- **`BoolAnd`** orders `Bottom < true < false` (join is `&&`, top is `false`). A key starting at `true` can upgrade to `false`, so filtering on bare `b` is **antitone**! Only `!b` and `b == false` are monotone inside a `BoolAnd` SCC.
- **`Flat<Bool>`** orders `Bottom < Const(true) < Top`. A key starting at `true` can upgrade to `Top` when a conflicting `false` arrives, flipping `v == true` from `true` to `false`! Only `is_top(v)` and `v == Top` are monotone inside a `Flat<T>` SCC.

**Rejected (`E006`)**:
```datalog
lat AllOk(k: Str; b: BoolAnd).
AllOk(k; false) :- AllOk(k; b), b.
```

```text
error[E006]: E006: non-monotone or anti-monotone filter on lattice variable in the same stratum (cycle between `AllOk` and `AllOk`)
  --> line 2, column 33
  |
2 | AllOk(k; false) :- AllOk(k; b), b.
  |                                 ^
  = hint: move the non-monotone read of `AllOk` into a separate relation in a strictly higher stratum
```

**Fix**: Use `!b` / `b == false` (for `BoolAnd`) or `is_top(v)` / `v == Top` (for `Flat<T>`) inside the SCC, and test positive `AllOk(k; b), b` or `Flag(k; v), v == true` in a higher stratum:
```datalog
lat AllOk(k: Str; b: BoolAnd).
lat Flag(k: Str; v: Flat<Bool>).
rel Passed(k: Str).
rel DefinitelyTrue(k: Str).

AllOk(k; false) :- AllOk(k; b), !b.          // Monotone in BoolAnd SCC
Flag(k; Top) :- Flag(k; v), is_top(v).       // Monotone in Flat<Bool> SCC
Passed(k) :- AllOk(k; b), b.                 // Next stratum: Discrete read
DefinitelyTrue(k) :- Flag(k; v), v == true.  // Next stratum: Discrete read
```

---

### 4. Non-Monotone `Interval` Extraction Inside a Recursive SCC

When an interval widens (`[0, 5] -> [-inf, 5]`), `iv_lo(r)` switches from `Val(0)` to `Skip` and `iv_is_bounded(r)` flips from `true` to `false`. Therefore `iv_lo`, `iv_hi`, `iv_is_empty`, `iv_is_bounded`, `iv`, and `iv_point` are discrete-only (`NonMono` on same-SCC `Interval` vars).

**Rejected (`E006`)**:
```datalog
lat Bounds(x: Str; r: Interval).
Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
```

```text
error[E006]: E006: non-monotone or anti-monotone filter on lattice variable in the same stratum (cycle between `Bounds` and `Bounds`)
  --> line 2, column 49
  |
2 | Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
  |                                                 ^~~~~~~~~~~~~
  = hint: move the non-monotone read of `Bounds` into a separate relation in a strictly higher stratum
```

**Fix**: Use the monotone interval predicates (`iv_lo_le`, `iv_hi_ge`, `iv_contains`, `iv_not_empty`) inside the SCC, and extract concrete bounds in the next stratum:
```datalog
lat Bounds(x: Str; r: Interval).
rel Summary(x: Str, lo: Int, hi: Int).

Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo_le(r, 0), iv_not_empty(r).
Summary(x, iv_lo(r), iv_hi(r)) :- Bounds(x; r), iv_is_bounded(r).
```

---

### 5. `not fn(...)` vs `!fn(...)` (`E005`) and Negative/Aggregate Cycles (`E003`)

`not` is reserved strictly for stratified relation negation. Applying it to a built-in/custom function raises `E005`:

**Rejected (`E005`)**:
```datalog
lat F(x: Str; v: Flat<Int>).
rel Out(x: Str).
Out(x) :- F(x; v), not is_top(v).
```

```text
error[E005]: `is_top` is a function, not a relation; `not` is reserved for relation negation
  --> line 3, column 24
  |
3 | Out(x) :- F(x; v), not is_top(v).
  |                        ^~~~~~~~~
  = hint: use `!is_top(...)` for boolean negation
```

**Fix**: Write `Out(x) :- F(x; v), !is_top(v).` (valid because `Out` is in a strictly higher stratum than `F`).

Similarly, feeding a negated or aggregated relation back into itself creates an unstratifiable cycle (`E003`):

**Rejected (`E003`)**:
```datalog
rel Node(x: Str).
rel P(x: Str).
rel Q(x: Str).
P(x) :- Node(x), not Q(x).
Q(x) :- P(x).
```

```text
error[E003]: unstratifiable cycle through negation `not Q`: `Q` -> `P` -> `Q`
  --> line 4, column 18
  |
4 | P(x) :- Node(x), not Q(x).
  |                  ^~~~~~~~
  = hint: break the cycle so negation or aggregation only reads relations from strictly lower strata
```

**Fix**: Break the feedback loop so `Q` converges in a lower stratum before `P` negates `Q` (and ensure `agg ... over R(...)` never derives back into `R`).

---

### 6. Unbound Variable / Range Restriction (`E002`)

Every variable appearing in a rule head, filter, `not` atom, or `agg` group-by key must be bound by a positive body atom (or an acyclic `let`/`agg` derived from one).

**Rejected (`E002`)**:
```datalog
rel Node(x: Str).
rel Edge(u: Str, v: Str).
rel Isolated(x: Str).
Isolated(x) :- Node(x), not Edge(x, y).
```

```text
error[E002]: variable `y` in negated atom `not Edge` is not positively bound
  --> line 4, column 37
  |
4 | Isolated(x) :- Node(x), not Edge(x, y).
  |                                     ^
  = hint: bind `y` in a positive body atom or use `_`
```

**Fix**: Replace existentially quantified wildcards inside `not` with `_` (`Isolated(x) :- Node(x), not Edge(x, _).`), and bind group-by keys in a positive atom before `agg` (e.g., `Dept(d), let s = agg sum(w) over Salary(d, w)`).

---

## Using `format_diagnostic()` & `explain_plan()` in Production

Use `err.format_diagnostic()` for human/CI logs, `err.code()` / `err.kind()` for programmatic handling, and `eng.explain_plan()` (or `validate_program()`) to audit stratum topology and auto-planned secondary indexes:

```moonbit
fn load_and_inspect(
  eng : @latticelog.Engine,
  dsl : String,
) -> Result[@latticelog.PlanSummary, String] {
  try {
    eng.load_program(dsl)
    let plan = eng.explain_plan()
    // Inspect strata order, recursion flags, and deduplicated secondary indexes:
    // for s in plan.strata { println("stratum \{s.stratum}: \{s.relations} (rec=\{s.is_recursive})") }
    // for idx in plan.indexes { println("index: \{idx}") }
    Ok(plan)
  } catch {
    err => {
      // Structured code (`"E006"`, etc.) + full `^~~~` caret diagnostic with hint
      let report = "[\{err.code()}] failed to load policy:\n\{err.format_diagnostic()}"
      Err(report)
    }
  }
}
```

Both `DatalogError` and `PlanSummary` derive `@json.ToJson`, so you can also serialize them directly into structured telemetry logs or HTTP API error payloads.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md) *(you are here)*
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
