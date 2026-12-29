# Getting Started & 10-Minute Mental Model

`wehhew/latticelog` is a pure **MoonBit 1.0** rule engine (**Lattice Datalog**) with zero third-party dependencies. It produces bit-for-bit identical results across all 4 MoonBit targets (`wasm-gc`, `wasm`, `js`, and `native`). This guide gives you the core mental model and a complete working program in 10 minutes.

---

## Why Use `latticelog`?

Plain Datalog is great at asking "can A reach B?" over graphs, because it just collects unique rows into sets until nothing new appears. It falls short the moment you need **the best or combined value for each key inside a loop** — such as shortest-path costs, merged permission sets, constant folding, or numeric ranges.

**Lattice Datalog** solves this by letting a table keep one auto-merging value per key (a *lattice*). Every time a rule produces a new value for the same key, the engine merges it into the current best value. When no row improves anymore, the loop stops automatically.

| What You Need | `wehhew/latticelog` | SQL Recursive CTEs | Hand-Written BFS / Dijkstra / Worklists |
| :--- | :--- | :--- | :--- |
| **Loops that always finish** | Built in: duplicate rows are ignored in `rel`, `lat` values only move in one direction, and automatic loop cutoffs (*widening*) stop open-ended ranges (`Interval`) | Loops forever on cycles unless you manually track paths or cap depth | You must build and debug custom `visited` maps, queues, or worklists for each problem |
| **Best / merged values *inside* loops** | Built in: `Min<Int>`, `Max<Float>`, `SetUnion`, `BoolOr`, `BoolAnd`, `Flat<T>`, `Interval`, plus custom types | Forbidden inside recursive CTE branches (`MIN`/`MAX`/`GROUP BY` are disallowed) | Hard-wired to one algorithm; combining multiple coupled analyses gets brittle fast |
| **Multi-phase execution** | Automatically splits rules into safe phases (*strata*) and catches ordering bugs (`E003`/`E006`) before anything runs | Manual CTE layering; subtle ordering bugs can fail silently | Hand-rolled stage orchestration |
| **"Why did I get this answer?" (`explain`)** | Built-in flat JSON proof graph (`enable_provenance=true`; zero overhead when turned off) | Not available | You must manually wire derivation trees through every loop |
| **Live data updates** | `add_fact` propagates only new changes and skips untouched phases; `retract` recomputes only affected phases | Re-runs the full query | Complex custom cache invalidation |
| **Footprint & portability** | Pure MoonBit 1.0, zero external deps, ~182 KB gzip (`wasm-gc`), identical results on 4 targets | Needs an external database engine | Small, but logic is buried in code and hard to reload at runtime |

**When *not* to pick `latticelog`**: if you are running giant disk-backed analytics joins or simple one-pass CRUD queries, stick with a regular database or plain loops. Reach for `latticelog` when your logic is **recursive, has cycles, runs in multiple stages, reloads policies dynamically, or needs explainable answers**.

---

## Core Mental Model: `rel`, `lat`, and "Missing = Not Computed Yet"

Every table in a `latticelog` program is either a **regular table** (`rel`) or an **auto-merging lattice table** (`lat`):

1. **Regular table (`rel`)** — Stores a set of unique rows. Producing a row that is already in the table does nothing.
   ```datalog
   rel Link(u: Str, v: Str, cost: Int).
   ```
2. **Auto-merging table (`lat`)** — Keeps **one best or merged value per key**. A mandatory `;` separates the key columns on the left from the single value column on the right.
   ```datalog
   lat Dist(u: Str, v: Str; best: Min<Int>).
   lat Reach(u: Str; nodes: SetUnion).
   ```
3. **No SQL `NULL` — missing keys mean "not computed yet" (`VAL_BOTTOM`)** — Every `lat` table treats a missing key as an internal `Bottom` marker (`VAL_BOTTOM`) meaning "no value has reached this key yet." Real values like `false` (`BoolOr`), `0` (`Min<Int>`), `set[]` (`SetUnion`), and `IntervalEmpty` (`Interval`) are stored rows distinct from a missing key. Missing keys simply never match positive conditions in a rule.
4. **Only real improvements keep the loop going (`join`)** — When a fact or rule produces `(k; v_new)` for a key that already stores `(k; v_old)`, the engine merges them with `v_joined = join(v_old, v_new)`:
   - If `v_joined != v_old` (the value genuinely improved or grew), the row updates and enters the next round of work.
   - If `v_joined == v_old` (same or worse — for example, finding cost `20` when `Min<Int>` already holds `10`), the update is ignored and stops spreading.

```mermaid
flowchart LR
  B["Key Missing (not computed yet / VAL_BOTTOM)"] -->|"First match: Dist(s, t; 20)"| V1["Stored: 20"]
  V1 -->|"Better path: join(20, 10) = 10"| V2["Updated: 10 (triggers next round)"]
  V2 -->|"Worse or cyclic path: join(10, 22) = 10"| V2
```

---

## Install & Your First Complete Program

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

The program below computes both **shortest paths over a graph with cycles** (`Min<Int>`) and **all reachable nodes from each node** (`SetUnion`). It reads the results in two ways — raw rows (`query`) and typed MoonBit structs without JSON overhead (`query_typed_rows` via `RowView`/`FromRow`) — and asks the engine to explain how it arrived at `Dist("s", "t") == 10`:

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

Step by step, here is what `eng.run()` does:

- **`Dist("s", "t")`** starts at `20` from `Link("s", "t", 20)`, improves to `10` through `"s" -> "a" -> "t"` (`5 + 5`), and ignores the cycle `"s" -> "a" -> "t" -> "s" -> "t"` because `22 > 10`.
- **`Reach("s")`** starts with `set["a", "t"]`, pulls in `"s"` via `Link("t", "s", 2)` because `"t" in s`, and settles at `set["a", "s", "t"]`.
- **`query("Dist")` and `query_typed_rows("Dist")`** always return rows in the same deterministic primary-key order across all 4 targets.
- **`explain("Dist", [Str("s"), Str("t")])`** takes only the key columns (leave out the lattice value column) and returns `Some(json)` when the key exists, or `None` if nothing reached that key yet (`Bottom`).

### Updating Input Data Live (`add_fact` & `retract`)

Think of your tables in two buckets: **input facts** (often called *EDB* — raw rows you insert directly) and **derived facts** (often called *IDB* — rows computed by your rules). After the first `run()`, you can add or remove input facts without reloading your program:

```moonbit
// Add a shortcut edge: non-widening strata propagate only the new delta
ignore(eng.add_fact("Link", [Str("s"), Str("t"), Int(3L)]))
let s2 = eng.run() // Dist("s", "t") drops from 10 -> 3; unaffected strata skipped

// Retract the exact shortcut tuple: recomputes only the affected strata closure
ignore(eng.retract("Link", [Str("s"), Str("t"), Int(3L)]))
let s3 = eng.run() // Dist("s", "t") returns to 10
ignore((s2.strata_evaluated(), s3.total_facts()))
```

- **`add_fact(rel, tuple)`** inserts one input row and returns `true` only if it is genuinely new (or improves a `lat` value; for `lat` tables, place the lattice value at the end of `tuple`). Standard phases only propagate the newly changed rows and skip untouched earlier phases.
- **`retract(rel, tuple)`** removes one exact input row, while **`retract_key(rel, key)`** removes all input rows sharing a key. Only the affected phases and anything downstream of them recompute on the next `run()`.

---

## Runtime DSL & Catching Mistakes in CI

`latticelog` parses, type-checks, and orders its DSL at runtime instead of using compile-time macros. That gives you two practical advantages:

- **Hot-loadable rules**: policy engines, RBAC checkers, and multi-tenant services can load or extend rules on the fly via `Engine::load_program(...)` without recompiling the binary.
- **Pinpoint error messages**: syntax errors (`E001`), unbound variables (`E002`), impossible negation/aggregate loops (`E003`), type mismatches (`E004`), and unsafe checks inside loops (`E006`) all come with line/column numbers, `^~~~` underlines, and fix hints via `err.format_diagnostic()`.

If your rules live as string constants inside your MoonBit codebase, add a 4-line unit test calling `@latticelog.validate_program` so `moon test` catches typos, type errors, and `E006` bugs in CI before shipping:

```moonbit
test "validate embedded policy DSL" {
  let plan = @latticelog.validate_program(POLICY_DSL)
  assert_true(plan.strata.length() >= 1)
}
```

> **Tip (Custom Lattices & Functions)**: `validate_program` checks against a fresh, empty registry. If your DSL uses custom lattices (`register_lattice`) or custom functions (`register_fn`), validate it statically without constructing runtime closures via `@latticelog.validate_program_with(POLICY_DSL, custom_lattices=[...], custom_fns=[(name, arity, is_monotone), ...])` (or create `Engine::new()`, register them first, and call `eng.load_program(POLICY_DSL)` in `moon test`).

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md) *(you are here)*
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
