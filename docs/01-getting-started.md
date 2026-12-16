# Getting Started & 10-Minute Mental Model

`wehhew/latticelog` is a pure **MoonBit 1.0** **Lattice Datalog** engine with zero external dependencies and bit-identical determinism across all 4 targets (`wasm-gc`, `wasm`, `js`, `native`). This guide gives you the core mental model and a complete working program in 10 minutes.

---

## Why Lattice Datalog?

Classic Datalog handles recursive reachability over sets, but stops short when you need shortest paths, accumulated permission sets, constant propagation, or abstract intervals inside cycles. **Lattice Datalog** extends Datalog by mapping keys to values in a join-semilattice: every derivation joins upward, and propagation stops automatically at fixpoint.

| Capability | `wehhew/latticelog` | SQL Recursive CTEs | Hand-Written BFS / Dijkstra / Worklists |
| :--- | :--- | :--- | :--- |
| **Cycles & termination** | Built-in: deduplicated `rel` sets, monotone `lat` joins, and Cousot widening for infinite chains (`Interval`) | Loops forever on cycles unless manually path-tracked or bounded | Requires bespoke `visited`, priority-queue, or worklist bookkeeping per problem |
| **Aggregates *inside* recursion** | First-class (`Min<Int>`, `Max<Float>`, `SetUnion`, `BoolOr`, `BoolAnd`, `Flat<T>`, `Interval`, custom) | Forbidden in recursive CTE terms (`MIN`/`MAX`/`GROUP BY` disallowed in recursive branch) | Hard-coded to one algorithm; combining multiple coupled analyses is brittle |
| **Multi-stage stratification** | Automatic Tarjan SCC ordering + static `E003`/`E006` soundness checks | Manual CTE layering; subtle semantic bugs fail silently | Ad-hoc phase orchestration |
| **Why-Provenance (`explain`)** | Built-in flat JSON Proof DAG (`enable_provenance=true`, zero overhead when off) | None | Must manually plumb derivation trees through every loop |
| **Incremental updates** | Semi-naive incremental `add_fact` skipping unaffected strata; stratum-scoped `retract` | Full query re-execution | Complex bespoke invalidation logic |
| **Runtime footprint** | Pure MoonBit 1.0, zero third-party deps, ~152 KB gzip (`wasm-gc`), deterministic across 4 targets | Requires external DB engine | Minimal, but logic is non-declarative and hard to hot-reload |

**When *not* to pick `latticelog`**: giant disk-backed OLAP joins or simple single-pass CRUD lookups are better served by a relational database or plain loops. Reach for `latticelog` when rules are **recursive, cyclic, policy-driven, multi-stage, or need explainable derivations**.

---

## Core Mental Model: `rel` vs `lat` & Absence = `Bottom`

Every table in a `latticelog` program is declared as either a **relation** (`rel`) or a **lattice** (`lat`):

1. **`rel` (Set of Tuples)** — Stores unique tuples with idempotent presence. Deriving an already-present tuple is a no-op.
   ```datalog
   rel Link(u: Str, v: Str, cost: Int).
   ```
2. **`lat` (Primary Key → Single Lattice Value)** — Uses a mandatory `;` to separate primary-key columns on the left from **one** lattice value column on the right.
   ```datalog
   lat Dist(u: Str, v: Str; best: Min<Int>).
   lat Reach(u: Str; nodes: SetUnion).
   ```
3. **No SQL `NULL` — Absence Means `VAL_BOTTOM`** — Every lattice is uniformly lifted above an internal `VAL_BOTTOM` sentinel representing *key absence*. Even `false` (`BoolOr`), `0` (`Min<Int>`), `set[]` (`SetUnion`), and `IntervalEmpty` (`Interval`) are concrete facts strictly above `Bottom`. Missing keys simply never match positive body atoms.
4. **Upward `join` Drives Semi-Naive Work** — Whenever a fact or rule derives `(k; v_new)` for an existing key `(k; v_old)`, the engine computes `v_joined = join(v_old, v_new)`:
   - If `v_joined != v_old` (strict upward progress), the row updates and enters the delta for the next semi-naive iteration.
   - If `v_joined == v_old` (equal or worse—e.g. deriving cost `20` when `Min<Int>` already holds `10`), the derivation is absorbed and stops propagating.

```mermaid
flowchart LR
  B["Key Absent (VAL_BOTTOM)"] -->|"First derivation: Dist(s, t; 20)"| V1["Stored: 20"]
  V1 -->|"Better path: join(20, 10) = 10"| V2["Upgraded: 10 (emits delta)"]
  V2 -->|"Worse/cycle path: join(10, 22) = 10"| V2
```

---

## Install & Complete First Program

Add `wehhew/latticelog` to your MoonBit project:

```bash
moon add wehhew/latticelog
```

Import it in your package's `moon.pkg`:

```moonbit
import {
  "wehhew/latticelog",
}
```

The example below computes **cyclic weighted shortest paths** (`Min<Int>`) and **transitive reachable node sets** (`SetUnion`) in one program, reads results via both raw `query()` and zero-JSON `query_typed_rows()` (`RowView`/`FromRow`), and exports a **Why-Provenance JSON DAG** via `explain()`:

```moonbit
struct PathRow {
  from : String
  to : String
  cost : Int64
}

impl @latticelog.FromRow for PathRow with fn from_row(rv) {
  { from: rv.get_str(0), to: rv.get_str(1), cost: rv.get_int64(2) }
}

fn run_demo() -> Unit raise @latticelog.DatalogError {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Link(u: Str, v: Str, cost: Int).
      #|lat Dist(u: Str, v: Str; best: Min<Int>).
      #|lat Reach(u: Str; nodes: SetUnion).
      #|Link("s", "a", 5). Link("a", "t", 5). Link("s", "t", 20). Link("t", "s", 2).
      #|Dist(u, v; c) :- Link(u, v, c).
      #|Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
      #|Reach(u; set[v]) :- Link(u, v, _).
      #|Reach(u; union(s, set[w])) :- Reach(u; s), Link(v, w, _), v in s.
    ),
  )
  let stats = eng.run()
  // 1) Raw Value rows sorted in canonical logical primary-key order
  let reach_rows = eng.query("Reach")
  // 2) Zero-JSON typed structs via RowView + FromRow
  let paths : Array[PathRow] = eng.query_typed_rows("Dist")
  // 3) Flat deduplicated JSON Proof DAG explaining Dist("s", "t") == 10
  let proof = eng.explain("Dist", [Str("s"), Str("t")])
  ignore((stats.iterations(), reach_rows, paths, proof))
}
```

What happens when `eng.run()` executes:

- **`Dist("s", "t")`** starts at `20` from `Link("s", "t", 20)`, upgrades to `10` via `"s" -> "a" -> "t"` (`5 + 5`), and ignores the cycle `"s" -> "a" -> "t" -> "s" -> "t"` (`22 > 10`).
- **`Reach("s")`** starts at `set["a", "t"]`, joins `"s"` via `Link("t", "s", 2)` because `"t" in s`, and converges to `set["a", "s", "t"]`.
- **`query("Dist")` / `query_typed_rows("Dist")`** always return rows sorted in canonical logical primary-key order across all 4 targets.
- **`explain("Dist", [Str("s"), Str("t")])`** takes only the primary-key columns (omitting the lattice value) and returns `Some(json)` when present or `None` if the key is absent (`Bottom`).

### Incremental Updates (`add_fact` & `retract`)

After the initial `run()`, you can mutate EDB facts incrementally without reloading the program:

```moonbit
// Add a shortcut edge: non-widening strata propagate only the new delta
ignore(eng.add_fact("Link", [Str("s"), Str("t"), Int(3L)]))
let s2 = eng.run() // Dist("s", "t") drops from 10 -> 3; unaffected strata skipped

// Retract the exact shortcut tuple: recomputes only the affected strata closure
ignore(eng.retract("Link", [Str("s"), Str("t"), Int(3L)]))
let s3 = eng.run() // Dist("s", "t") returns to 10
ignore((s2.strata_evaluated(), s3.total_facts()))
```

- **`add_fact(rel, tuple)`** appends a fact and returns `true` iff it was novel (for `lat`, `tuple` includes the lattice value at the end). Non-widening strata perform true semi-naive delta propagation and skip unaffected lower strata.
- **`retract(rel, tuple)`** removes an exact EDB tuple, and **`retract_key(rel, key)`** removes all EDB facts matching a primary key. Affected strata and their downstream closure recompute cleanly on the next `run()`.

---

## Runtime DSL & CI Static Validation Pattern

`latticelog` intentionally parses, type-checks, and stratifies its Datalog DSL at runtime rather than relying on procedural macros:

- **Dynamic rule loading**: policy engines, RBAC evaluators, and multi-tenant analyzers can load or incrementally extend rules at runtime via `Engine::load_program(...)` without recompiling the host binary.
- **Exact caret diagnostics**: every syntax (`E001`), Range Restriction (`E002`), stratification (`E003`), type (`E004`), and monotonicity (`E006`) failure carries line/column spans, `^~~~` underlines, and edit-distance hints via `err.format_diagnostic()`.

For static rule strings embedded in your MoonBit codebase, add a 4-line unit test using `@latticelog.validate_program` so `moon test` catches schema, type, and `E006` bugs in CI before deployment:

```moonbit
test "validate embedded policy DSL" {
  let plan = @latticelog.validate_program(POLICY_DSL)
  assert_true(plan.strata.length() >= 1)
}
```

> **Tip (Custom Lattices & Functions)**: `validate_program` checks against an empty custom registry. If your DSL references custom lattices (`register_lattice`) or custom functions (`register_fn`), validate it in `moon test` by constructing `Engine::new()`, registering them first, and calling `eng.load_program(POLICY_DSL)`.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md) *(you are here)*
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
