# `wehhew/latticelog`

A pure **MoonBit 1.0** **Lattice Datalog** rule engine — zero third-party dependencies and identical results across `wasm-gc`, `wasm`, `js`, and `native`. Declare rules over graphs, policies, or JSON data; let the engine merge shortest paths, growing sets, and value ranges automatically across cycles, catch unsafe recursive checks before running (`E006`), read rows straight into structs (`RowView`/`FromRow`), and explain any result step-by-step with `explain()`.

- **`wehhew/latticelog`** — Datalog rule parser, static type & `E006` loop-safety checker, incremental fixpoint engine, `explain()` proof graphs, zero-JSON `RowView`/`FromRow`, and lossless JSON loaders.
- **`wehhew/latticelog/lattice`** — standalone math lattices (`MinInt`, `MaxInt`, `SetUnion`, `Interval`, etc.) and law checkers you can reuse without the rule engine (see [`lattice/README.md`](https://github.com/wehhew/latticelog/blob/main/datalog/lattice/README.md)).
- **Bilingual Documentation Website**: [English](https://wehhew.github.io/latticelog/) | [简体中文](https://wehhew.github.io/latticelog/zh/)
- **Live Browser Playground & JS/TS SDK**: [Online Wasm-GC Playground](https://wehhew.github.io/latticelog/playground/) (100% offline, zero upload) | [`@latticelog/core` on npm](https://www.npmjs.com/package/@latticelog/core) (`npm install @latticelog/core`)

---

## Documentation & User Guides

| Guide | What You Will Learn |
| :--- | :--- |
| **[01. Getting Started & 10-Minute Mental Model](https://github.com/wehhew/latticelog/blob/main/docs/01-getting-started.md)** | `rel` vs `lat`, why absent key = `Bottom`, when to pick Lattice Datalog over SQL / manual graph loops, first program & CI `validate_program` |
| **[02. DSL Semantics & 10-Lattice Selection Handbook](https://github.com/wehhew/latticelog/blob/main/docs/02-dsl-and-lattices.md)** | Choosing among all 9 built-in lattices, custom `LatticeOps` + `check_lattice_laws`, `agg` rules, acyclic `let`, Kleene 3VL `Skip` |
| **[03. E006 Monotonicity & Diagnostics Troubleshooting](https://github.com/wehhew/latticelog/blob/main/docs/03-e006-and-diagnostics.md)** | Full `E001`–`E019` reference + 6 common `^~~~` error anti-patterns and exact stratum-splitting fixes |
| **[04. Why-Provenance DAG, JSON Bridge & `FromRow`](https://github.com/wehhew/latticelog/blob/main/docs/04-provenance-json-rowview.md)** | All 6 `explain()` JSON node kinds (incl. `Narrowed`), `ShredSpec` + `Coalesce`, 4-table `load_json_doc`, exact `Int64` & `RowView` performance |
| **[05. Industrial Recipes Cookbook](https://github.com/wehhew/latticelog/blob/main/docs/05-cookbook.md)** | 5 complete recipes: Enterprise RBAC, CycloneDX SBOM CVE & license audit, cyclic microservice failover, SSA `Flat<Int>` + `Interval` widening, isolated `fork()` What-If |
| **[06. Architecture, Wasm32 Budgets & Recovery](https://github.com/wehhew/latticelog/blob/main/docs/06-architecture-and-budgets.md)** | `ValId`, SoA `Table`, `FlatHashIndex`, `EpochWindow`, `ProofArena` Mark-and-Compact GC, tuning all 6 budgets & `aborted` lock recovery |
| **[07. Ecosystem Overview: One Kernel, Three Shells](https://github.com/wehhew/latticelog/blob/main/docs/07-ecosystem-overview.md)** | How `datalog/` powers the browser Playground, `@latticelog/core` npm SDK, `wehhew/latticelog-mcp`, and in-repo `tools/*` with zero dependency leakage |
| **[`wehhew/latticelog/lattice` Standalone Guide](https://github.com/wehhew/latticelog/blob/main/datalog/lattice/README.md)** | Reusing the mathematical lattices, saturating `Interval` arithmetic, and law verifiers without the Datalog engine |

---

## Install

```bash
moon add wehhew/latticelog
```

Import in your `moon.pkg`:

```moonbit
import {
  "wehhew/latticelog",
}
```

---

## Quick Start

Copy-pasteable example using only the public API (weighted cyclic shortest paths + why-provenance):

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
eng.load_program(
  (
    #|rel Link(u: Str, v: Str, cost: Int).
    #|lat Dist(u: Str, v: Str; best: Min<Int>).
    #|Link("s", "a", 5). Link("a", "t", 5). Link("s", "t", 20). Link("t", "s", 2).
    #|Dist(u, v; c) :- Link(u, v, c).
    #|Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
  ),
)
let stats = eng.run()
// Query all live tuples sorted in canonical logical primary-key order
let rows = eng.query("Dist")
// Export a flat deduplicated JSON Proof DAG explaining Dist("s", "t") == 10
let proof = eng.explain("Dist", [Str("s"), Str("t")])
```

---

## Why a Runtime DSL (No Proc Macros) + `validate_program` Best Practice

MoonBit does not require procedural macros to host an expressive logic engine. `latticelog` intentionally parses and compiles its Datalog DSL at runtime:

- **Dynamic rule loading & multi-tenant policies**: applications can load, validate, and incrementally extend rules (`Engine::load_program`) at runtime without recompiling the host binary.
- **Rich caret diagnostics**: every syntax, type (`E004`), range-restriction (`E002`), stratification (`E003`), and monotonicity (`E006`) error carries exact line/column spans, `^~~~` underlines, and edit-distance hints via `err.format_diagnostic()`.
- **CI static-check pattern**: for static embedded rule strings, add a 3-line unit test calling `@latticelog.validate_program(MY_RULES)` to catch schema/type/E006 mistakes during `moon test`:

```moonbit
test "validate embedded policy rules" {
  let plan = @latticelog.validate_program(POLICY_DSL)
  assert_true(plan.strata.length() >= 1)
}
```

For programs referencing custom lattices or custom functions, use `validate_program_with(source, custom_lattices=[...], custom_fns=[(name, arity, is_monotone)])` without needing runtime closures. For IDE/LSP and CI workflows that want all independent syntax, type, stratification (`E003`), and monotonicity (`E006`) errors in a single pass plus exact `rel`/`lat` declaration spans (`RelDeclSpan`), call `validate_program_diagnostics(source, custom_lattices=..., custom_fns=...)` which returns a JSON-serializable `DiagnosticReport { plan, diagnostics, decl_spans }`. Every `Value` also implements `Show` (`val.to_string()`).

---

## DSL Quick Reference

| Construct | Syntax | Notes |
| :--- | :--- | :--- |
| Relation declaration | `rel Edge(u: Str, v: Str, w: Int).` | 0-arity allowed: `rel HasCycle().` |
| Lattice declaration | `lat Dist(u: Str, v: Str; cost: Min<Int>).` | Mandatory `;` separates key columns from the lattice value column; 0-key allowed: `lat Alert(; flag: BoolOr).` |
| Column types (`ColType`) | `Int`, `Float`, `Bool`, `Str`, `Set`, `Interval`, `Any` | No SQL `NULL`; missing keys mean lattice `Bottom`. |
| Ground fact | `Edge("a", "b", 4).` / `Dist("a", "b"; 4).` | Constant expressions supported (e.g., `iv(0, 10)`, `set[1, 2]`). |
| Rule | `Head(...) :- Body1, Body2, ... .` | Must satisfy Range Restriction (`E002`) and stratification (`E003`/`E006`). |
| Rule annotation | `@rule("stable.id") Head(...) :- Body.` | Optional non-empty stable ID emitted verbatim as `RuleDerivation.rule_name` in `explain()` Proof DAGs; unannotated rules keep their source text. |
| Stratified negation | `not Blocked(x)` / `not Score(x; 99)` | `not Atom(...)` is strictly for relation negation; use `!expr` for boolean negation. |
| Acyclic `let` binding | `let next = d + w` | Acyclic DAG; discrete `let` vars may unify with `PosAtom` columns (`CheckLetEq`). |
| Stratified aggregation | `let n = agg count() over Edge(x, _)` | Ops: `count()`, `count_distinct(col)`, `sum(col)`, `min(col)`, `max(col)`, `collect_set(col)`. Empty group binds `0`/`0.0`/`set[]` for `count`/`count_distinct`/`sum`/`collect_set`, skips rule for `min`/`max`. `Int` `sum` uses an exact 128-bit accumulator; `Float` `sum` left-folds in canonical logical PK order; `collect_set` enforces `MAX_SET_DEPTH = 64` and `max_arena_cells`. |
| Set & special literals | `set[1, 2]`, `Top`, `IntervalEmpty` | `Top` is only valid in `Flat<T>` positions; `IntervalEmpty` is the identity of `Interval`. Nested `Set` depth is capped at `64`. |
| Kleene 3VL `Skip` | `iv_lo`, `iv_hi`, `flat_unwrap`, `parse_int`, empty `min`/`max` | `Skip` silently skips the current binding (`Skip \|\| true == true`, `false && Skip == false`, `!Skip == Skip`), never flipping negation. |

---

## Built-in & Custom Lattices (10 Families)

All lattices are uniformly lifted above an internal `VAL_BOTTOM` (absent key):

| DSL Type | Element Type | Order / `join` | Widening | Same-SCC E006 Guard |
| :--- | :--- | :--- | :--- | :--- |
| `Min<Int>` | `Int` | Smaller is higher (`min`) | None | `d + c` (discrete `c`; use `c >= 0` for cyclic termination), `d * k` (`k >= 0`), `d <= k` monotone; `d >= k` requires next stratum |
| `Max<Int>` | `Int` | Larger is higher (`max`) | None | `d + c`, `d * k` (`k >= 0`), `d >= k` monotone; `d <= k` requires next stratum |
| `Min<Float>` | `Float` | Finite canonical float (`-0.0 -> +0.0`), `min` | None | Same polarity as `Min<Int>` |
| `Max<Float>` | `Float` | Finite canonical float, `max` | None | Same polarity as `Max<Int>` |
| `BoolOr` | `Bool` | `false < true` (`\|\|`) | None | Bare `b` or `b == true` monotone in filter |
| `BoolAnd` | `Bool` | `true < false` (`&&`) | None | `!b` or `b == false` monotone in filter; bare `b` is non-monotone |
| `SetUnion` | `Set` | Subset inclusion (`union`) | None | `x in s`, `is_subset(discrete_set, s)` (`Mono(BoolOr)`), `union(s, t)`, `intersect(s, t)`, `diff(s, discrete_set)`, `size(s) >= k` monotone; `is_subset(s, _)`, `diff(_, s)`, `size(s) <= k`, `not in` require next stratum |
| `Flat<T>` | `T` + `Top` | `Const(v) < Top` (conflicts join to `Top`) | None | `is_top(c)`, `c == Top`, `flat_{add,sub,mul}` monotone; `flat(x)`/`flat_unwrap(c)` require next stratum |
| `Interval` | `Interval` | `Empty < [lo, hi]` (hull join) | Cousot widening (optional `widen_thresholds` + bounded `narrow_iterations`) | `iv_{add,sub,mul,meet,join}`, `iv_lo_le`, `iv_hi_ge`, `iv_contains`, `iv_not_empty` monotone; `iv`/`iv_point`/`iv_{le,ge,lt,gt}`/`iv_lo`/`iv_hi`/`iv_is_empty`/`iv_is_bounded` require next stratum |
| `CustomName` | User `Value` | Registered via `Engine::register_lattice` | Optional `widen` (checked extensive) & `narrow` (checked `rhs <= n <= old`) callbacks | Custom monotone ops registered via `register_fn(..., is_monotone=true)` |

> **Note (`SetUnion`):** `x in s` is a **boolean membership filter** (`x` must already be bound by a positive atom or `let`), not a set-unnesting generator — writing `t in parts` after `let parts = str_split_set(...)` with unbound `t` raises `E002`.

---

## Built-in Functions Reference (51 Functions)

| Category | Functions (Name / Arity) |
| :--- | :--- |
| **Interval (21)** | `iv(lo, hi)`\*, `iv_point(x)`\*, `iv_empty()`, `iv_top()`, `iv_le(k)`\*, `iv_ge(k)`\*, `iv_lt(k)`\* (`INT64_MIN -> Empty`), `iv_gt(k)`\* (`INT64_MAX -> Empty`), `iv_meet(a, b)`, `iv_join(a, b)`, `iv_lo_le(iv, k)`, `iv_hi_ge(iv, k)`, `iv_contains(iv, k)`, `iv_not_empty(iv)`, `iv_is_empty(iv)`\*, `iv_is_bounded(iv)`\*, `iv_lo(iv)`\* (may `Skip`), `iv_hi(iv)`\* (may `Skip`), `iv_add(a, b)`, `iv_sub(a, b)`, `iv_mul(a, b)` (`UInt64` outer-saturating to `±inf`, `0 * ±inf = 0`) |
| **Set (5)** | `union(a, b)`, `intersect(a, b)`, `diff(a, b)` (monotone in `a` when `b` is discrete), `is_subset(a, b)` (monotone `Mono(BoolOr)` in `b` when `a` is discrete; anti-monotone in `a`), `size(s)` (`Mono(MaxInt)` on `SetUnion`) |
| **Flat (6)** | `is_top(x)`, `flat(x)`\*, `flat_unwrap(x)`\* (`Top` -> `Skip`), `flat_add(a, b)`, `flat_sub(a, b)`, `flat_mul(a, b)` (`flat_mul(Top, 0) == 0`) |
| **Numeric, String & Conversion (19)** | `to_float(x)`, `to_int(x)` (range-checked `[-2^63, 2^63)`), `abs(x)`\* (`Int`/`Float`), `min_val(a, b)`, `max_val(a, b)`, `str_len(s)`\* (UTF-16 code units, O(1)), `str_concat(a, b)`\*, `str_contains(s, sub)`\*, `str_starts_with(s, pfx)`\*, `str_ends_with(s, suf)`\*, `str_lower(s)`\* (pure ASCII `'A'..'Z'`), `str_upper(s)`\* (pure ASCII `'a'..'z'`), `str_trim(s)`\* (ASCII `' '`/`'\t'`/`'\n'`/`'\r'`), `str_index_of(s, sub)`\* (`"" -> 0`, miss `-> -1`), `str_last_index_of(s, sub)`\* (`"" -> len`, miss `-> -1`), `str_slice(s, start, end)`\* (clamped UTF-16 `[start, end)`), `str_split_set(s, sep)`\* (deduped `Set`; `sep == ""` splits Unicode scalar units preserving lone surrogates, `"" -> set[]`), `to_str(v)`\* (any value; `Str` identity unquoted; `-0.0 -> "0"`; live `max_string_bytes` guard), `parse_int(s)`\* (strict ASCII `^[+-]?[0-9]+$`, invalid/overflow -> `Skip`) |

> \* Strictly discrete-only (`NonMono` when given an active same-SCC lattice argument; enforced statically by `E006`). All string/set constructors enforce `max_string_bytes` / `max_arena_cells`. Evolving public enums (`AggOp`, `ColType`, `LatticeKind`, `ShredStep`, `ShredExpr`, `ErrorKind`) are marked `#non_exhaustive` in `v0.2.0`; `Value` (9 variants) and `JsonIntEncoding` remain exhaustive.

---

## Zero-JSON Typed Query (`RowView` + `FromRow`)

For maximum speed and native mixed `Int32`/`Int64` structs without JSON round-trips, implement `FromRow`. Every `RowView` captures an immutable row snapshot + owning `ValTable`, so escaped `RowView` instances remain valid even after `clear_derived()` or `reset()`:

```moonbit
struct AuditRow {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

impl @latticelog.FromRow for AuditRow with fn from_row(rv) {
  {
    service_id: rv.get_int32(0),
    trace_id: rv.get_int64(1),
    name: rv.get_str(2),
    latency_ms: rv.get_float(3),
  }
}

let rows : Array[AuditRow] = eng.query_typed_rows("Audit")
```

---

## Why-Provenance JSON Proof DAG (`explain()`)

Enable via `EngineConfig::new(enable_provenance=true)` (default `false` has zero provenance allocation overhead). `Engine::explain(rel, key)` exports an iteratively flattened, deduplicated JSON DAG (`version: 1`, `0 <= child < parent`):

```json
{
  "version": 1,
  "root": 4,
  "nodes": {
    "0": { "type": "EdbFact", "rel": "UserRole", "key": ["alice", "sre"], "epoch": 1 },
    "1": { "type": "EdbFact", "rel": "RoleGrant", "key": ["sre", "prod-db", "write"], "epoch": 1 },
    "2": {
      "type": "RuleDerivation",
      "rule_id": 0,
      "rule_name": "EffRole(u, r) :- UserRole(u, r).",
      "head": { "rel": "EffRole", "key": ["alice", "sre"] },
      "premises": [0],
      "negations": [],
      "aggregates": []
    },
    "3": {
      "type": "NegatedAbsence",
      "rel": "ExplicitDeny",
      "key_pattern": ["alice", "prod-db", "write"],
      "stratum": 0,
      "epoch": 1,
      "reason": "absent_in_stratum"
    },
    "4": {
      "type": "RuleDerivation",
      "rule_id": 2,
      "rule_name": "Allowed(u, res, act) :- EffRole(u, r), RoleGrant(r, res, act), not ExplicitDeny(u, res, act).",
      "head": { "rel": "Allowed", "key": ["alice", "prod-db", "write"] },
      "premises": [2, 1],
      "negations": [3],
      "aggregates": []
    }
  }
}
```

- **6 node kinds**: `EdbFact`, `RuleDerivation` (with O(1) `aggregates` summaries across all 6 aggregate ops), flattened `LatticeJoin`, `Widened` (`prev_value`, `trigger_value`, `joined_value`, `widened_value`, `upgrades_count`, `threshold_k`), `Narrowed` (`prior_node`, `rhs_node`, `prior_value`, `rhs_value`, `narrowed_value`, `step`), and 3-state `NegatedAbsence` (`absent_in_stratum` with `"_"` wildcards, `bottom_value`, `value_mismatch` with `expected`/`actual`).
- **JSON-keyed explanation (`v0.1.1`)**: `Engine::explain_json(rel, key_json, strict_keys=false)` and `Engine::explain_json_str(rel, key_json_str, strict_keys=false)` decode positional JSON arrays (`[...]`) or named objects (`{"col": ...}`, including full `query_json` rows when `strict_keys=false`) strictly read-only with zero `ValTable` allocation.
- **Memory safety**: append-only integer `ProofNodeId` arena (zero RC cycles) with reserve-before-read on-demand Mark-and-Compact GC.

---

## JSON Fact Bridge & Lossless `Int64` Guide

All string-based JSON loaders parse via `@json.parse(..., preserve_number_repr=true)` and decode integers using an exact RFC 8259 integer parser (preserving `±(2^53 + 1)` .. `INT64_MIN`/`INT64_MAX`, rejecting fractional/overflow inputs with `JsonPrecisionError`, and rejecting `NaN`/`±Inf` with `FloatNonFinite`).

1. **Structured rows (`load_json_str_rows` / `query_json` / `query_typed`)**:
   - `query_json` & `query_typed` default to `int_encoding=AsString` (lossless `Int64`, matching MoonBit RC1 `Int64::from_json`), emit explicit decimal/exponent `repr` on `Float` values (e.g. `1.0`) for lossless `Any`/`Set` round-trips, and sanitize any unpaired UTF-16 surrogate code units to `U+FFFD` so `.stringify()` never panics across all 4 targets (use `RowView::get_str` or `Engine::query` for lossless raw UTF-16 lone surrogates).
   - Pass `col_encodings` for structs mixing `Int32` (`AsNumber`, checked within `±(2^53 - 1)`) and `Int64` (`AsString`):

```moonbit
let encs : Map[String, @latticelog.JsonIntEncoding] = Map([])
encs["service_id"] = AsNumber
let typed : Array[AuditRowJson] = eng.query_typed(
  "Audit",
  int_encoding=AsString,
  col_encodings=encs,
)
```

2. **Unified `$` sentinel codec** (shared by `query_json`, `load_json_rows`, and `explain()`):
   - `IntervalEmpty` ↔ `{"$interval": "empty"}`
   - `Interval(lo, hi)` ↔ `{"$interval": {"lo": <int|null>, "hi": <int|null>}}` (the **only** position where JSON `null` is allowed)
   - `Top` ↔ `{"$top": true}`
   - `Custom(tag, payload)` ↔ `{"$custom": <Int32>, "payload": "<lowercase-hex>"}`
3. **Schema-guided selective shredding (`ShredSpec` / `ShredRule`)**:
   - Iteratively projects nested documents (such as CycloneDX SBOMs) into narrow relational tables via `Field`, `Index`, `EachElem`, `EachElemIndexed`, `EachEntry`, `bind`, `Path`, `Ctx`, `Const`, `SelfVal`, and `Coalesce([...])` (with iterative validation & `Found | BranchMiss | SkipRule` semantics so `null` objects never fabricate defaults and type/precision mismatches are never swallowed).
4. **Schema-free lossless document graph (`load_json_str_doc`)**:
   - Auto-declares 4 anti-collapse relations (`<prefix>j_node(id, kind, len)`, `j_val(id, val)`, `j_prop(obj_id, key, val_id)`, `j_elem(arr_id, idx, val_id)`) only after traversal & budget checks succeed, distinguishing `[]`, `{}`, `null`, missing keys, `0`, `0.0`, `"0"`, and `false`.

---

## Resource Budgets, Transaction Lock & Incremental Semantics

`EngineConfig::new(...)` and `EngineConfig::with_max_join_steps(...)` enforce 7 Wasm32-safe hard budgets (`max_iterations`, `max_join_steps`, `max_facts`, `max_arena_cells`, `max_index_entries`, `max_string_bytes`, `max_proof_nodes`) plus `widen_delay`, `widen_thresholds`, `narrow_iterations`, and `enable_provenance`:

- **Atomic load/ingest**: failures in `load_program`, `add_fact`, `add_facts` (1-epoch atomic batch), `load_json_*` roll back `ValTable` cleanly without setting `aborted`. Empty custom lattice/function names are rejected with `E004` in both `register_lattice`/`register_fn` and `validate_program_with`.
- **Zero-alloc `O(1)` point lookups & `needs_run()`**: use `count_rows`, `contains_key`, `query_key`, and `query_key_row` for primary-key lookups without full-table sorting or `ValTable` cell allocation (on hit or miss), and `needs_run()` to detect dirty, retracted, or widenable-staged strata before querying.
- **Runtime transaction lock**: arithmetic faults (`/ 0`, `% 0`, `INT64_MIN / -1`, overflow, `NaN`/`±Inf`) or budget hits inside `run()` (including `max_join_steps` exposed via `RunStats::join_steps()` and `DatalogError::resource_limit_i64`) set `engine.is_aborted() == true`; remove offending EDB facts via `retract` / `retract_key` / `retract_key_json` / `retract_key_json_str` (all read-only on `ValTable` and permitted while aborted) and call `clear_derived()` to unlock and re-run cleanly.
- **Isolated What-If branching (`Engine::fork()`), in-place compaction (`Engine::compact_values()`), and `reset()`**: `Engine::fork()` deep-copies all mutable tables, hash-consing pools, indexes, strata, proof nodes, and registries (raising `EngineAborted` if aborted), making it the recommended tool for transient What-If simulations. In long-lived streaming services that churn unique strings, `SetUnion` sets, or `Custom(Bytes)` blobs across rounds, call `Engine::compact_values()` periodically to reclaim unreferenced `ValTable` entries in place without losing live tables, rules, or `explain()` DAGs (`compact_values()` is fork-safe and swaps in a fresh `ValTable` so escaped `RowView` snapshots stay valid; `Engine::reset()` discards all schemas and facts).
- **Incremental, narrowing & E006 contract**: non-widening strata perform true semi-naive incremental updates on `add_fact` and skip unaffected lower strata (`RunStats::strata_evaluated()`). Widenable recursive strata (`Interval` or custom `widen`) automatically recompute the stratum and its downstream closure on upstream changes (`e0 + add_fact -> e1 == fresh(E0 ∪ E1)`); when `narrow_iterations > 0`, bounded narrowing refines narrowable lattices while preserving a sound Tarski post-fixpoint $T_P(I^*) \sqsubseteq I^*$ without recomputing non-narrowable same-SCC relations. `E006` guarantees evaluation-order confluence over the error-free value domain (and blocks same-SCC `Flat<Any>` in `flat_add`/`flat_sub`/`flat_mul`); fail-fast runtime faults (`E010` in short-circuit `BoolOr` `v || (1 / 0 == 0)` or `E011` in `Min<Int>` `INT64_MAX + 1`) abort immediately on first encounter.

---

## Benchmarks (B1–B7) & Wasm Binary Size

Measured on **`v0.2.0`** (`9b7b169`) with `moon bench --release` on **Intel Core i5-12500H, Windows 11, `moonc v1.0.0-rc1+3c0520448`**:

| Benchmark | Workload | `wasm-gc` | `js` | `wasm` | `native` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **B1a** | Semi-Naive `Engine` cyclic SSSP (35 nodes, 105 edges, 1,225 pairs) | **1.23 ms** | **1.69 ms** | **3.08 ms** | **3.29 ms** |
| **B1b** | Clean-room Naive Jacobi `RefOracle` (same 35-node SSSP) | 76.95 ms (**62.6×**) | 135.44 ms (**80.1×**) | 269.27 ms (**87.4×**) | 271.48 ms (**82.5×**) |
| **B2a** | 80-node cyclic Transitive Closure (160 edges -> 6,400 tuples) | **1.71 ms** | **2.43 ms** | **3.33 ms** | **3.26 ms** |
| **B2b** | Skewed Hub Andersen 3-way pointer analysis (500 objs, `DedupCut`) | **7.35 ms** | **10.99 ms** | **16.60 ms** | **10.97 ms** |
| **B3a** | 50-variable `Interval` widening convergence (`widen_delay=3`) | **141.67 µs** | **319.76 µs** | **556.31 µs** | **512.55 µs** |
| **B3b-1** | Cold 50-node 2-stratum `Min<Int>` SSSP + `HotReach` | **1.07 ms** | **1.87 ms** | **2.54 ms** | **2.84 ms** |
| **B3b-2** | Incremental `Min<Int>` SSSP single shortcut `add_fact + run` | **909.21 µs** | **1.20 ms** | **1.56 ms** | **1.85 ms** |
| **B3b-3** | Incremental upper-stratum `add_fact` skipping lower SSSP | **39.52 µs** (27.1×) | **51.97 µs** (36.0×) | **60.34 µs** (42.1×) | **29.62 µs** (95.9×) |
| **B4-off / on** | 40-node SSSP + `SetUnion` (`provenance=false` vs `true`) | 694 µs / 976 µs (+41%) | 1.05 ms / 1.77 ms (+69%) | 1.64 ms / 2.29 ms (+40%) | 1.81 ms / 2.61 ms (+44%) |
| **B4-explain** | Cold `explain()` JSON Proof DAG export (8-hop SSSP `0 -> 20`) | **7.31 µs** | **15.39 µs** | **24.25 µs** | **27.47 µs** |
| **B5-shred** | 200-component CycloneDX SBOM `load_json_str_shred` + fixpoint | **376.84 µs** | **696.21 µs** | **1.12 ms** | **968.14 µs** |
| **B5-rowview** | 1,000-row mixed `Int32`/`Int64` via `query_typed_rows` (`RowView`) | **87.25 µs** (**4.8×**) | **128.58 µs** (**7.4×**) | **233.83 µs** (**5.6×**) | **324.61 µs** (**4.2×**) |
| **B5-typed** | 1,000-row mixed `Int32`/`Int64` via `query_typed` (JSON) | 418.84 µs | 956.40 µs | 1.30 ms | 1.36 ms |
| **B7-widen** | 50-var guarded `Interval` analysis (`narrow_iterations=0`) | **181.20 µs** | **459.65 µs** | **723.83 µs** | **681.87 µs** |
| **B7-narrow** | 50-var guarded `Interval` analysis (`narrow_iterations=4`) | **244.08 µs** | **623.06 µs** | **959.87 µs** | **910.25 µs** |
| **B7-thresh** | 50-var guarded `Interval` (`widen_thresholds` + `narrow_iterations=4`) | **304.27 µs** | **791.04 µs** | **1.24 ms** | **1.20 ms** |

**Release Wasm binary size** (measured on **`v0.3.0`** via `python3 scripts/measure_wasm_size.py` with **`moonc v1.0.0-rc3+59b6157b9`** on Linux `zlib 1.3.1`, decimal KB where `1 KB = 1,000 B`, full-API probe with zero `BigInt`/`quickcheck` leakage; raw `.wasm` bytes are OS-independent while `gzip` level-9 sizes vary slightly by host `zlib` build):
- `wasm-gc --release --strip`: **474.8 KB raw / 182.4 KB gz9**; without `Int64::from_json` (`no_i64_fromjson`): **465.2 KB raw / 178.8 KB gz9**
- `wasm --release --strip`: **491.1 KB raw / 202.7 KB gz9**; without `Int64::from_json` (`no_i64_fromjson`): **482.5 KB raw / 199.6 KB gz9**

Reproduce locally:

```bash
moon bench --release --target wasm-gc
moon bench --release --target js
moon bench --release --target wasm
moon bench --release --target native
python3 scripts/measure_wasm_size.py
```

---

## Comparison with Existing MoonBit Datalog Packages

As of December 2026 on `mooncakes.io`, `wehhew/latticelog` is the first general-purpose **Lattice Datalog** engine in MoonBit (supporting Flix/Ascent-style lifted lattices, threshold widening & bounded narrowing, E006 monotonicity stratification, Why-Provenance DAGs, and 4-target deterministic compilation):

| Capability | `wehhew/latticelog` | `haol-05/moondatalog` | `icyaaaww/moondelta` |
| :--- | :--- | :--- | :--- |
| **Core model** | General **Lattice Datalog** (9 built-in lifted lattices + custom `LatticeOps` + threshold widening & bounded narrowing) | Classic batch Datalog (sets only, no lattices) | Positive Datalog over string tuples |
| **Language & checking** | Runtime DSL + `^~~~` diagnostics, E006 monotonicity stratification, stratified `not`, acyclic `let`, `agg` (`count`/`count_distinct`/`sum`/`min`/`max`/`collect_set`), 51 builtins | Stratified `not`, basic arithmetic, `count`/`sum`/`min`/`max`/`avg`, `moon prove` helpers | Programmatic API (no DSL, `not`, arithmetic, `agg`, or dynamic rule updates) |
| **Incremental & deletion** | Semi-naive incremental `add_fact` (non-widening strata) + `Engine::fork()` isolation; affected-stratum transitive recomputation on `retract` and widening strata | Full batch recomputation | Fine-grained **DRed** (Delete-and-Rederive) for positive Datalog deletions |
| **Provenance & data bridge** | Flat JSON Why-Provenance DAG (6 node kinds incl. `Narrowed`, Mark-and-Compact GC), zero-JSON `RowView`/`FromRow`, lossless RFC 8259 JSON (`ShredSpec` + `Coalesce`, `load_json_doc`) | None | None |
| **Targets & dependencies** | All 4 targets (`wasm-gc` / `wasm` / `js` / `native`, Linux + Windows 4-target CI), zero third-party deps, 64-bit Soufflé + pure-Python Lattice Oracle differential CI | `wasm` preferred, depends on `moonbitlang/x` | `wasm-gc` |

> **Scope note**: for pure positive-Datalog fine-grained single-fact deletion, `icyaaaww/moondelta` implements dedicated DRed. `latticelog` `v0.3.x` deliberately uses affected-stratum transitive recomputation on `retract` and widenable strata to preserve exact semantics across lattice widening/narrowing, stratified negation, and aggregation; lattice-aware DRed is not included in `v0.3.0` and remains deferred to `v1.1+` gated by real workload profiles.

---

## License

Apache License 2.0 (see [`LICENSE`](LICENSE)).
