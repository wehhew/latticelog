# E006 Monotonicity, Stratification & Diagnostics

Suppose you are computing shortest paths inside a loop. Early on, `Dist("s", "t")` is `20`. If a rule inside that same loop checks `d >= 10` (or `d == 20`), it fires immediately — even though one step later a shorter path drops `Dist("s", "t")` to `5`, making that check false! Once a bad row escapes inside a loop, downstream results can become permanently wrong.

`latticelog` stops these "check too early while values are still changing" bugs **at load time, before anything runs**. It splits rules into safe computation phases (*stratification*, `E003`) and checks every loop read for safety (*monotonicity*, `E006`).

---

## How `latticelog` Splits Rules into Phases

Before running a single rule, the engine builds a dependency graph (`BodyTable -> HeadTable`) and runs two checks:

1. **Pass 1 — Group loops & mark "must-wait" edges (Tarjan SCC)**:
   - Every `not Atom(...)` and `agg ... over Atom(...)` requires the referenced table to finish completely first (marked as a `Strict` edge).
   - Every positive read of a `lat` table is checked against the rule: if the rule checks something that could flip from `true` to `false` as values improve, that edge is also marked `Strict` (`E006`).
   - Tables that depend on each other in a cycle are grouped into a **loop group** (*SCC*, strongly connected component) and ordered from inputs to outputs as **computation phases** (*strata*). If any `Strict` ("must-wait") edge stays inside the **same loop group**, loading fails immediately with `E003` (for `not`/`agg`) or `E006` (for a `lat` read).
2. **Pass 2 — Check all changing values together inside each loop (Joint Intra-SCC `ValTone` Check)**:
   - Tables from **earlier phases** have already finished changing, so their values become plain fixed values (`Discrete`) — you can run any filter, equality check, unwrap, or key projection on them freely.
   - All `lat` tables inside the **same loop group** are checked together by tracking each expression's safety tag (`ValTone`):
     - `Discrete` — fixed value; does not depend on any still-changing `lat` variable in this loop.
     - `Mono(LatticeKind)` — moves strictly in the safe direction for one specific lattice type (mixing incompatible lattice types like `Min<Int>` + `Max<Int>` inside one loop collapses to `NonMono`).
     - `NonMono` — unsafe inside a loop (can flip backwards, leak a changing value into a key column, or join two changing lattice values) -> rejected with `E006`.

```mermaid
flowchart TD
  P["Parsed Rules & Declarations"] --> E["Pass 1: Mark Safe vs Must-Wait Edges"]
  E --> SCC["Group Loops & Order Phases (Tarjan SCC)"]
  SCC -->|"Must-wait edge inside same loop"| ERR["Reject: E003 (not/agg) or E006 (lattice)"]
  SCC -->|"Must-wait edge crosses to next phase"| NEXT["Next Phase (Earlier Lattice = Fixed / Discrete)"]
  SCC -->|"All loop edges safe so far"| P2["Pass 2: Check Combined Loop Values (ValTone)"]
  P2 -->|"All checks safe (Mono only)"| OK["Valid Execution Plan (PlanSummary)"]
  P2 -->|"Unsafe mix or direction conflict"| ERR2["Reject: E006 (NonMonotoneLatticeRead)"]
  NEXT -->|"Any filter, unwrap, or key projection allowed"| OK
```

**Golden rule of thumb**: inside a loop, only use safe operations that move in the same direction as that lattice. Move equality checks (`==`), opposite-direction thresholds, `flat_unwrap`, `iv_lo`/`iv_hi`, and key projections into a **separate table in the next phase** — once the loop finishes, its values are frozen and anything goes.

> **Value-domain monotonicity vs. fail-fast runtime errors**: `E006` guarantees evaluation-order confluence over the **error-free value domain** (and statically blocks same-SCC `Flat<Any>` from entering numeric `flat_add`/`flat_sub`/`flat_mul`, which require `Flat<Int>` or `Flat<Float>` inside an SCC). Because `latticelog` is intentionally fail-fast rather than silently swallowing faults, runtime errors such as `DivisionByZero` (`E010`) inside short-circuit `BoolOr` (`v || (1 / 0 == 0)`) or `IntegerOverflow` (`E011`) on a `Min<Int>` boundary (`INT64_MAX + 1`) abort immediately if an intermediate pre-convergence value triggers them before a later update would mask them. Guard potentially faulting expressions explicitly or run them in a higher stratum.

---

## Full Diagnostic Code Reference (`E001`–`E019`)

Every `DatalogError` carries a stable code (`err.code()`), typed `ErrorKind` (`err.kind()`), optional source `Span`, source excerpt, and actionable `hint`.

| Code | `ErrorKind` | What Went Wrong | Typical Fix |
| :--- | :--- | :--- | :--- |
| `E001` | `Syntax` | Grammar/token error (`~A(x)`, `Int?`, missing `;` in `lat`, `a < b < c`, `not (x > 0)`, empty body, nesting > 256) | Fix DSL syntax per [Guide 02](02-dsl-and-lattices.md) |
| `E002` | `UnboundVariable` | Variable has no value source (*Range Restriction*: unbound var in head, `not`, filter, `let`, `agg`) or cyclic/duplicate `let`/`agg` | Bind the variable in a positive match, use `_`, or break the `let`/`agg` cycle |
| `E003` | `StratificationCycle` | A loop feeds back through `not Atom(...)` or `agg ... over Atom(...)` | Finish the base loop in an earlier phase before negating or aggregating it |
| `E004` | `TypeMismatch` | Wrong column count, `;` on `rel` or missing `;` on `lat`, mismatched column/operator/function types, `Top` outside `Flat<T>` | Align column types; convert with `to_float`/`to_int` |
| `E005` | `UnknownRelation` | Undeclared table name, or `not fn(...)` written on a function | Declare the table, fix the typo, or use `!fn(...)` for booleans |
| `E006` | `NonMonotoneLatticeRead` | Unsafe check, key projection, or mixed-lattice read on a value still changing in the same loop | Keep only safe ops in the loop, or move the read into a next-phase table |
| `E007` | `UnknownLattice` | Unregistered custom lattice name in a `lat` declaration | Call `eng.register_lattice(...)` before `load_program` |
| `E008` | `UnknownFunction` | Unregistered function name in an expression | Fix the typo or call `eng.register_fn(...)` before `load_program` |
| `E009` | `DuplicateDeclaration` | Duplicate table, column, or registration, or table name colliding with a function | Rename the duplicate or conflicting symbol |
| `E010` | `DivisionByZero` | Runtime `/` or `%` by `0` or `0.0` | Guard the divisor with `d != 0` or `d != 0.0` in the rule body |
| `E011` | `IntegerOverflow` | Checked 64-bit `Int` overflow (`+`, `-`, `*`, `-MIN`, `MIN / -1`, `MIN % -1`, `agg sum`, `to_int`, or `+9223372036854775808`) | Retract bad input facts, call `clear_derived()`, or bound arithmetic |
| `E012` | `FloatNonFinite` | `NaN` or `±Infinity` in float input, arithmetic, `agg sum`, or JSON | Ensure all float inputs and intermediate results stay finite |
| `E013` | `InvalidJson` | Malformed JSON, wrong JSON shape, unknown keys (`strict_keys=true`), missing required `ShredRule` path | Validate JSON shape or mark optional fields `ShredRule(..., optional=true)` |
| `E014` | `JsonPrecisionError` | Fractional or out-of-range integer in JSON load, or `AsNumber` export outside `±(2^53 - 1)` | Use integer JSON values or `JsonIntEncoding::AsString` |
| `E015` | `DecodeError` | `RowView` out-of-bounds index, type mismatch, `get_int32` overflow, or `@json.FromJson` failure | Match column index/type or use `get_int64` |
| `E016` | `InvalidLatticeResult` | Custom `widen(old, joined)` failed to cover both inputs (`!(old <= w)` or `!(joined <= w)`), or custom `narrow(old, rhs)` violated `rhs <= n <= old` | Ensure `widen` returns an upper bound of both inputs and `narrow` stays within `[rhs, old]` |
| `E017` | `ResourceLimitExceeded` | One of the 6 Wasm32 hard budgets tripped (`max_iterations`, `max_facts`, etc.) | Raise the limit in `EngineConfig::new(...)` or fix runaway recursion |
| `E018` | `EngineAborted` | Operation called while the engine is locked after a runtime error in `run()` | Retract bad input facts if needed, then call `clear_derived()` or `reset()` |
| `E019` | `ProvenanceDisabled` | `explain()` called without `enable_provenance=true` | Construct the engine with `EngineConfig::new(enable_provenance=true)` |

---

## 6 Common Mistakes & Exact Fixes

### 1. Checking an Opposite-Direction Bound or Equality on `Min<Int>` Inside a Loop

In `Min<Int>`, costs only move **down** (`20 -> 5`). A check like `d >= 10` (or `d == 1`) can pass on an early round and then become false once a shorter path is found.

**Rejected (`E006`)**:
<!-- doc-test: expect-error=E006 -->
```datalog
rel Edge(a: Str, b: Str, w: Int).
lat Dist(a: Str, b: Str; cost: Min<Int>).
Dist(a, b; w) :- Edge(a, b, w).
Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
```

```text
error[E006]: non-monotone filter on `d` (Min<Int>) (tone NonMono, requires Discrete or Mono(BoolOr)) (cycle: `Dist` -> `Dist`)
  --> line 4, column 52
  |
4 | Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
  |                                                    ^~~~~~~
  = hint: move the non-monotone read of `Dist` into a separate relation in a strictly higher stratum
```

**Fix**: Upper caps (`d <= 100`) stay true as numbers shrink, so they are safe inside the loop. Move `d >= 10` (or `d == 1`) into a separate table in the next phase:
```datalog
rel Edge(a: Str, b: Str, w: Int).
lat Dist(a: Str, b: Str; cost: Min<Int>).
rel Far(a: Str, b: Str).
Dist(a, b; w) :- Edge(a, b, w).
Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d <= 100.
Far(a, b) :- Dist(a, b; d), d >= 10.
```

---

### 2. Putting a Changing Lattice Value into a Key Column (or Joining Two Changing Values)

Copying a still-changing lattice value into a primary-key column — or joining two changing lattice rows on the same variable (`Dist(x; d), Dist(y; d)`) — bakes temporary intermediate numbers into keys that can never be undone later.

**Rejected (`E006`)**:
<!-- doc-test: expect-error=E006 -->
```datalog
lat Dist(x: Int; d: Min<Int>).
Dist(d; d + 1) :- Dist(x; d).
```

```text
error[E006]: lattice variable `d` (Min<Int>) escapes into key column of head `Dist` (cycle: `Dist` -> `Dist`)
  --> line 2, column 6
  |
2 | Dist(d; d + 1) :- Dist(x; d).
  |      ^
  = hint: move the non-monotone read of `Dist` into a separate relation in a strictly higher stratum
```

**Fix**: Wait until `Dist` finishes, then project final values into keys (or join two rows on equal distances) in a next-phase table:
```datalog
lat Dist(x: Int; d: Min<Int>).
rel DistAsKey(k: Int).
rel EqualDist(x: Int, y: Int).
DistAsKey(d) :- Dist(_; d).
EqualDist(x, y) :- Dist(x; d), Dist(y; d).
```

---

### 3. `BoolAnd` Bare Filter (`b`) & `Flat<Bool>` (`v == true`) Traps

- **`BoolAnd`** moves from `true` toward `false` (`Bottom < true < false`, merging via `&&`). A key that starts `true` can flip to `false` once a failing path shows up — so checking bare `b` inside the loop can flip from true to false! Inside a `BoolAnd` loop, only `!b` and `b == false` stay true once triggered.
- **`Flat<Bool>`** moves `Bottom < Const(true) < Top`. A key holding `true` can upgrade to `Top` if a conflicting `false` arrives, flipping `v == true` to false! Inside a `Flat<T>` loop, only `is_top(v)` and `v == Top` stay true once triggered.

**Rejected (`E006`)**:
<!-- doc-test: expect-error=E006 -->
```datalog
lat AllOk(k: Str; b: BoolAnd).
AllOk(k; false) :- AllOk(k; b), b.
```

```text
error[E006]: non-monotone filter on `b` (BoolAnd) (tone Mono(BoolAnd), requires Discrete or Mono(BoolOr)) (cycle: `AllOk` -> `AllOk`)
  --> line 2, column 33
  |
2 | AllOk(k; false) :- AllOk(k; b), b.
  |                                 ^
  = hint: move the non-monotone read of `AllOk` into a separate relation in a strictly higher stratum
```

**Fix**: Check `!b` / `b == false` (for `BoolAnd`) or `is_top(v)` / `v == Top` (for `Flat<T>`) inside the loop, and check final `AllOk(k; b), b` or `Flag(k; v), v == true` in a next-phase table:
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

### 4. Extracting Concrete `Interval` Bounds Inside a Loop

When an `Interval` widens (`[0, 5] -> [-inf, 5]`), `iv_lo(r)` changes from `0` to `Skip` and `iv_is_bounded(r)` flips from `true` to `false`. Because those answers can disappear mid-loop, `iv_lo`, `iv_hi`, `iv_is_empty`, `iv_is_bounded`, `iv`, and `iv_point` are only allowed on finished values (not on an active loop's `Interval`).

**Rejected (`E006`)**:
<!-- doc-test: expect-error=E006 -->
```datalog
lat Bounds(x: Str; r: Interval).
Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
```

```text
error[E006]: non-monotone filter on `r` (Interval) (tone NonMono, requires Discrete or Mono(BoolOr)) (cycle: `Bounds` -> `Bounds`)
  --> line 2, column 49
  |
2 | Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
  |                                                 ^~~~~~~~~~~~~
  = hint: move the non-monotone read of `Bounds` into a separate relation in a strictly higher stratum
```

**Fix**: Inside the loop, use the safe range checks (`iv_lo_le`, `iv_hi_ge`, `iv_contains`, `iv_not_empty`), which stay true even if the interval widens to infinity. Extract concrete endpoints in a next-phase table:
```datalog
lat Bounds(x: Str; r: Interval).
rel Summary(x: Str, lo: Int, hi: Int).

Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo_le(r, 0), iv_not_empty(r).
Summary(x, iv_lo(r), iv_hi(r)) :- Bounds(x; r), iv_is_bounded(r).
```

---

### 5. `not fn(...)` vs `!fn(...)` (`E005`) and Negation/Aggregate Cycles (`E003`)

`not` is strictly for checking that a row is absent from a table. Putting `not` in front of a function call raises `E005`:

**Rejected (`E005`)**:
<!-- doc-test: expect-error=E005 -->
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

**Fix**: Write `Out(x) :- F(x; v), !is_top(v).` (valid because `Out` runs in a later phase after `F` is done).

Likewise, if a table feeds back into itself through `not` or `agg`, neither side can finish first — that fails with `E003`:

**Rejected (`E003`)**:
<!-- doc-test: expect-error=E003 -->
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

**Fix**: Break the loop so `Q` finishes in an earlier phase before `P` checks `not Q(x)` (and make sure `agg ... over R(...)` never derives back into `R`).

---

### 6. Variable With No Source (`E002` — Range Restriction)

Every variable used in a rule head, filter, `not` match, or `agg` group-by key must first get its value from a positive table match (or from an acyclic `let`/`agg` built on one). Otherwise the engine wouldn't know which values to try!

**Rejected (`E002`)**:
<!-- doc-test: expect-error=E002 -->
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

**Fix**: When you mean "there is no edge to *anything*", use `_` inside `not` (`Isolated(x) :- Node(x), not Edge(x, _).`). For `agg`, always bind group-by keys in a positive match first (e.g., `Dept(d), let s = agg sum(w) over Salary(d, w)`).

---

## Using `format_diagnostic()` & `explain_plan()` in Production

Use `err.format_diagnostic()` for human-readable or CI logs, `err.code()` / `err.kind()` for branching in code, and `eng.explain_plan()` (or `validate_program()`) to inspect the execution phases and automatically planned indexes:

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

Both `DatalogError` and `PlanSummary` derive `@json.ToJson`, so you can log them as structured JSON or return them straight from an HTTP API.

For editor/LSP and batch CI validation that should report **all** independent syntax, type, stratification (`E003`), and monotonicity (`E006`) errors in a single pass—along with exact UTF-16 `RelDeclSpan` (`span` + `name_span`) locations for every `rel`/`lat` declaration—use `validate_program_diagnostics(source, custom_lattices=..., custom_fns=...)`. It returns a deterministically sorted `DiagnosticReport { plan, diagnostics, decl_spans }` (deriving `@json.ToJson`), retaining `decl_spans` even when downstream rules contain errors, while `validate_program` / `validate_program_with` remain fail-fast on the first error.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md) *(you are here)*
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
