# Glossary & Cheat Sheet

This page is a one-stop lookup for `latticelog` terms, a compact DSL/API cheat sheet, and short answers to the questions that come up while reading Guides 01–07. It does not replace those guides: each section points to the page that owns the full explanation.

---

## 1. Glossary

| Term | Meaning in `latticelog` | Read more |
| :--- | :--- | :--- |
| **`rel`** | Regular table: a set of unique rows. Inserting a row that is already present does nothing. | [01](01-getting-started.md) |
| **`lat`** | Auto-merging lattice table: one merged value per key. A mandatory `;` separates key columns from the single value column. | [01](01-getting-started.md), [02](02-dsl-and-lattices.md) |
| **Missing key / `VAL_BOTTOM`** | No row exists for that key yet. Positive matches never see a missing key. This is distinct from stored values such as `false`, `0`, `set[]`, or `IntervalEmpty`. | [01](01-getting-started.md) |
| **`join`** | Lattice merge. A `lat` row updates only when `join(old, new)` is a real improvement over `old`. | [01](01-getting-started.md) |
| **Stratum / SCC** | Computation phase. Mutually recursive tables form one loop group (strongly connected component) and run together. | [03](03-e006-and-diagnostics.md) |
| **`E006`** | Static rejection of a non-monotone read of a `lat` value that is still changing inside the same loop. | [03](03-e006-and-diagnostics.md) |
| **`Skip`** | Quietly drops the current rule match (Kleene three-valued logic). Produced by `iv_lo`/`iv_hi` on unbounded or empty intervals, `flat_unwrap(Top)`, failed `parse_int`, and empty-group `agg min`/`agg max`. | [02](02-dsl-and-lattices.md) |
| **`Top`** | Conflict marker for `Flat<T>` (and `Any`). Valid only in those column types. | [02](02-dsl-and-lattices.md) |
| **`IntervalEmpty`** | A stored empty interval. It is a real fact, not a missing key. | [02](02-dsl-and-lattices.md) |
| **Widening / narrowing** | Loop cutoff (`widen_delay`, default `3`) plus optional descending tightening (`narrow_iterations`, default `0`) so open-ended `Interval` (or custom widenable) loops finish. | [02](02-dsl-and-lattices.md), [06](06-architecture-and-budgets.md) |
| **EDB / IDB** | Input facts you insert directly vs rows derived by rules. `add_fact` / `retract` operate on input facts. | [01](01-getting-started.md) |
| **`explain()`** | Why-provenance JSON proof graph. Requires `EngineConfig::new(enable_provenance=true)`. Pass only the key columns. | [04](04-provenance-json-rowview.md) |
| **`RowView` / `FromRow`** | Zero-JSON typed read of a query row by column index. | [04](04-provenance-json-rowview.md) |
| **`ShredSpec`** | Declarative extractor that pulls selected fields out of nested JSON. | [04](04-provenance-json-rowview.md) |
| **`aborted` / `E018`** | Safety lock after a runtime fault in `run()`. Queries stay blocked until `clear_derived()` or `reset()`. | [06](06-architecture-and-budgets.md) |
| **`fork()`** | Isolated deep copy of an engine for What-If queries. | [06](06-architecture-and-budgets.md) |
| **4 targets** | `wasm-gc`, `wasm`, `js`, and `native`. User-visible results are bit-for-bit identical across all four. | [01](01-getting-started.md), [06](06-architecture-and-budgets.md) |

---

## 2. DSL Cheat Sheet

Comments are `//` and `/* ... */`. Every statement ends with `.`. Column types must be spelled exactly `Int`, `Float`, `Bool`, `Str`, `Set`, `Interval`, or `Any`.

```datalog
rel Link(u: Str, v: Str, cost: Int).
lat Dist(u: Str, v: Str; best: Min<Int>).
lat Reach(u: Str; nodes: SetUnion).

Link("s", "a", 5).
Link("a", "t", 5).
Link("s", "t", 20).
Link("t", "s", 2).

Dist(u, v; c) :- Link(u, v, c).
Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
Reach(u; set[v]) :- Link(u, v, _).
Reach(u; union(s, set[w])) :- Reach(u; s), Link(v, w, _), v in s.
```

On this program, `Dist("s", "t")` converges to `10` and `Reach("s")` converges to `set["a", "s", "t"]` (see [Guide 01](01-getting-started.md)).

Useful syntax reminders:

| Construct | Rule |
| :--- | :--- |
| `not Atom(...)` | Stratified negation. The referenced table must finish in an earlier phase (`E003` if it stays in the same loop). |
| `!fn(...)` | Boolean negation of a function call. `not fn(...)` is `E005`. |
| `let y = expr` | Acyclic binding. An unbound or cyclic `let` is `E002`. |
| `agg count()` / `sum` / `min` / `max` / `count_distinct` / `collect_set` | Aggregation over a finished table. Empty-group `min`/`max` yield `Skip`. |
| `x in s` | Membership filter. `x` must already be bound (`E002` otherwise). |

The engine ships **51** built-in functions (`iv`, `union`, `flat_unwrap`, `str_contains`, `parse_int`, …). The full list lives in [`datalog/README.md`](../datalog/README.md).

---

## 3. Lattice Picker

Nine built-in merge rules, plus a custom lattice registered with `Engine::register_lattice`:

| Lattice | Value type | Merge rule | Typical use |
| :--- | :--- | :--- | :--- |
| `Min<Int>` / `Min<Float>` | `Int` / `Float` | Smaller wins | Shortest path, minimum cost |
| `Max<Int>` / `Max<Float>` | `Int` / `Float` | Larger wins | Longest path, max priority |
| `BoolOr` | `Bool` | `false` can become `true` | Reachability / alert flags |
| `BoolAnd` | `Bool` | `true` can become `false` | "Every path passes" checks |
| `SetUnion` | `Set` | Sets only grow | Reachable nodes, merged roles |
| `Flat<T>` | `T` + `Top` | Conflicts become `Top` | Constant propagation |
| `Interval` | `Interval` | Bounding range grows | Loop bounds, range analysis |
| Custom name | User `Value` | Your `LatticeOps` | Domain-specific labels |

Safe operations *inside a loop* depend on the lattice direction. Equality checks, opposite-direction thresholds, `flat_unwrap`, `iv_lo`/`iv_hi`, and key projections belong in a **later** stratum. Details and the full safe-op table are in [Guide 02](02-dsl-and-lattices.md).

`LatticeKind` in the public ABI is `MinInt`, `MaxInt`, `MinFloat`, `MaxFloat`, `BoolOr`, `BoolAnd`, `SetUnion`, `Flat(ColType)`, `Interval`, or `Custom(String)`.

---

## 4. Public API Cheat Sheet

Frozen signatures live in `datalog/pkg.generated.mbti` and `datalog/lattice/pkg.generated.mbti`. The package guide is [`datalog/README.md`](../datalog/README.md). Current package version string: `@latticelog.version()` returns `"0.2.2"`.

| Task | Call |
| :--- | :--- |
| Static check without running | `validate_program(dsl)` or `validate_program_with(dsl, custom_lattices=..., custom_fns=...)` |
| Create an engine | `Engine::new(config=EngineConfig::new(...))` |
| Load rules / facts | `eng.load_program(dsl)` |
| Run to fixpoint | `eng.run()` → `RunStats` |
| Read rows | `eng.query(rel)`, `eng.query_json(rel)`, `eng.query_rows(rel, fn)`, `eng.query_typed(rel)`, `eng.query_typed_rows(rel)` |
| Explain a key | `eng.explain(rel, key_values)` (needs provenance enabled) |
| Incremental edit | `eng.add_fact(rel, tuple)`, `eng.retract(rel, tuple)`, `eng.retract_key(rel, key)` |
| JSON ingest | `load_json_rows`, `load_json_shred`, `load_json_doc` (and the `_str_` variants) |
| Recover from `E018` | `eng.retract(...)` if needed, then `eng.clear_derived()`, then `eng.run()` |
| Wipe schemas but keep config | `eng.reset()` |
| Isolated copy | `eng.fork()` |

`Value` has 9 variants: `Int(Int64)`, `Float(Double)`, `Bool(Bool)`, `Str(String)`, `Set(Array[Value])`, `IntervalEmpty`, `Interval(lo~, hi~)`, `Top`, `Custom(tag~, payload~)`.

`JsonIntEncoding` is `AsString` or `AsNumber`. `AsNumber` export outside `±(2^53 - 1)` raises `E014`.

Default `EngineConfig` budgets (Wasm32-safe):

| Field | Default |
| :--- | ---: |
| `max_iterations` | `10_000` |
| `max_facts` | `1_000_000` |
| `max_arena_cells` | `4_000_000` |
| `max_index_entries` | `4_000_000` |
| `max_string_bytes` | `32_000_000` |
| `max_proof_nodes` | `1_000_000` |
| `widen_delay` | `3` |
| `narrow_iterations` | `0` |
| `widen_thresholds` | `[]` |
| `enable_provenance` | `false` |

Negative budget arguments are clamped to `0`. Tuning and recovery steps are in [Guide 06](06-architecture-and-budgets.md).

---

## 5. Error Codes at a Glance

Every `DatalogError` has `err.code()`, `err.kind()`, optional `err.span()`, and `err.format_diagnostic()`. Full fixes and `^~~~` examples are in [Guide 03](03-e006-and-diagnostics.md).

| Code | `ErrorKind` | Typical cause |
| :--- | :--- | :--- |
| `E001` | `Syntax` | Grammar / token error |
| `E002` | `UnboundVariable` | Range restriction or cyclic `let`/`agg` |
| `E003` | `StratificationCycle` | Loop through `not` or `agg` |
| `E004` | `TypeMismatch` | Column, operator, or function type error |
| `E005` | `UnknownRelation` | Undeclared table, or `not fn(...)` |
| `E006` | `NonMonotoneLatticeRead` | Unsafe `lat` read inside the same loop |
| `E007` | `UnknownLattice` | Custom lattice not registered |
| `E008` | `UnknownFunction` | Function not registered |
| `E009` | `DuplicateDeclaration` | Duplicate table/column/registration, or name clash with a function |
| `E010` | `DivisionByZero` | `/` or `%` by zero |
| `E011` | `IntegerOverflow` | Checked 64-bit overflow |
| `E012` | `FloatNonFinite` | `NaN` or `±Infinity` |
| `E013` | `InvalidJson` | Malformed JSON or wrong shape |
| `E014` | `JsonPrecisionError` | Integer precision / `AsNumber` range |
| `E015` | `DecodeError` | `RowView` / `FromJson` decode failure |
| `E016` | `InvalidLatticeResult` | Custom `widen`/`narrow` law violation |
| `E017` | `ResourceLimitExceeded` | One of the 6 hard budgets tripped |
| `E018` | `EngineAborted` | Call while the engine is locked after `run()` failed |
| `E019` | `ProvenanceDisabled` | `explain()` without `enable_provenance=true` |

While `eng.is_aborted()` is `true`, `run()`, `query*()`, `explain*()`, `fork()`, loaders, and registration raise `E018`. `retract` / `retract_key`, `clear_derived()`, `reset()`, `stats()`, and `explain_plan()` remain available.

---

## 6. Common Confusions

**Why is a missing key different from `false` or `0`?**  
A missing `lat` key means "not computed yet". Stored `false` (`BoolOr`), `0` (`Min<Int>`), `set[]`, and `IntervalEmpty` are real rows. See [Guide 01](01-getting-started.md).

**Why did `explain()` raise `E019`?**  
Provenance is off by default. Construct the engine with `EngineConfig::new(enable_provenance=true)`. Pass only key columns, not the lattice value. See [Guide 04](04-provenance-json-rowview.md).

**Why did a later `query()` raise `E018`?**  
A runtime fault in `run()` left the engine aborted so callers cannot read half-computed results. Retract the bad input if needed, call `clear_derived()`, then `run()` again. See [Guide 06](06-architecture-and-budgets.md).

**Should I call `validate_program` or `load_program`?**  
`validate_program` parses and checks a DSL string against an empty registry and returns a `PlanSummary` without executing rules — useful in `moon test`. `load_program` installs the program on a live `Engine`. Custom lattices/functions need `validate_program_with` or registration on the engine before load. See [Guide 01](01-getting-started.md).

**Which read API should I use?**  
`query` returns `Array[Array[Value]]`. `query_json` / `query_typed` go through JSON. `query_rows` / `query_typed_rows` use `RowView`/`FromRow` and skip JSON. See [Guide 04](04-provenance-json-rowview.md).

**Which surface should I embed?**  
MoonBit apps use `datalog/` directly. Browsers can use the [Playground](https://wehhew.github.io/latticelog/playground/?lang=en). JS/TS apps use [`@latticelog/core`](https://www.npmjs.com/package/@latticelog/core). Agent hosts can use [`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp). The decision matrix is in [Guide 07](07-ecosystem-overview.md).

**How do I try a program with zero install?**  
Open the [Online Playground](https://wehhew.github.io/latticelog/playground/?lang=en). It runs client-side and does not upload your rules or data.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md) *(you are here)*
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
