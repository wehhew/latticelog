# Architecture, Wasm32 Budgets & Recovery

This guide explains the internal execution pipeline of `wehhew/latticelog`, the systems invariants that guarantee **zero Perceus RC cycles** and **4-target determinism** (`wasm-gc` / `wasm` / `js` / `native`), how to tune the **6 Wasm32 hard budgets**, and how to recover safely from runtime faults.

---

## 1. One-Page Architecture Overview

```mermaid
flowchart TD
  A["DSL Source (StringView)"] --> B["Lexer & Depth-Guarded Parser (MAX_PARSE_DEPTH = 256)"]
  B --> C["Two-Pass Type & E006 Checker (Unification + Tarjan SCC + ValTone)"]
  C --> D["Linear PlanOp Compiler (IndexRegistry + Delta-First + Two-Tier Guards)"]
  D --> E["EpochWindow Semi-Naive Kernel (Round-Barrier StagedTable + LazyGroupCache)"]
  E --> F["Unified SoA Table (PagedU32 / PagedI32 + pk_slots + EdbStore)"]
  E --> G["FlatHashIndex (buckets + next_tid, val_version tracking)"]
  E --> H["ValTable (32-bit ValId + 6 Hash-Consed Pools)"]
  E --> I["ProofArena (Append-Only Int32 DAG + Mark-and-Compact GC)"]
```

- **Zero third-party dependencies**: pure MoonBit 1.0 (`moonbitlang/core` only), no `BigInt` or test/quickcheck leakage in release builds (`wasm-gc --release --strip`: **405.8 KB raw / 152.3 KB gzip**; `wasm --release --strip`: **480.1 KB raw / 202.0 KB gzip**).
- **Zero Perceus RC cycles**: all runtime graphs (`ValTable`, `Table`, `FlatHashIndex`, `ProofArena`) link records strictly via dense `UInt32`/`Int32` indices—never cyclic heap pointers.

---

## 2. Key Systems Design Invariants

### Canonical 32-Bit `ValId` & `ValTable`

Every runtime value is interned into a 32-bit `ValId(UInt32)` with bits `[31:29]` holding a 3-bit tag and bits `[28:0]` holding a 29-bit payload (`MAX_POOL_IDX = 536_870_911`):

| Tag | Name | Payload / Backing Pool | Arena Charge |
| :-: | :--- | :--- | :--- |
| `0` | `TAG_INLINE_INT` | 29-bit two's-complement signed `Int64` in `[-2^28, 2^28 - 1]` (`[-268_435_456, 268_435_455]`) | **0 cells** (zero heap alloc) |
| `1` | `TAG_SPECIAL` | Immediate sentinels: `0=false`, `1=true`, `2=val_bottom` (internal), `3=val_top`, `4=val_interval_empty` | **0 cells** |
| `2` | `TAG_STR` | Interned UTF-16 `strings: Array[String]` (zero-alloc lookup on `StringView` hit) | `1` cell + `2 * utf16_len` bytes |
| `3` | `TAG_BIG_INT` | Overflow `Int64` pool strictly outside `[-2^28, 2^28 - 1]` | `2` cells |
| `4` | `TAG_FLOAT` | Canonical finite `Double` pool (`-0.0 -> +0.0`, keyed by `UInt64` bit pattern; rejects `NaN`/`±Inf`) | `2` cells |
| `5` | `TAG_SET` | CSR flat pool (`set_elems: Array[ValId]`, `set_offsets: Array[Int32]`, slot `0` = `set[]`) | `len + 1` cells |
| `6` | `TAG_INTERVAL` | Parallel flat pool (`iv_lo`, `iv_hi`, `iv_flags` bitmask for `-inf`/`+inf`, slot `0` = `[-inf, +inf]`) | `3` cells |
| `7` | `TAG_EXT` | Custom values (`tag: Int32`, `payload: Bytes`) | `payload.len / 4 + 2` cells |

- **Bit-identical equality**: within one `ValTable`, two values are equal iff their `ValId`s are bit-identical (`a == b` is one `UInt32` compare).
- **4-target determinism**: all open-addressed hash tables use a fixed-seed deterministic 32-bit mixer (`HASH_SEED = 0x811C_9DC5U`) over UTF-16 code units (`hash_str_utf16`), and all external ordering (`query`, `query_json`, `EachEntry`, `load_json_doc`, `Float` `agg sum` left-fold) sorts via `String::lexical_compare` and canonical `semantic_compare`.
- **Trap-free checked arithmetic**: `Int64` arithmetic checks overflow (including `MIN_VALUE / -1` and `MIN_VALUE % -1`), `to_int` guards `[-2^63, 2^63)` before truncating `Double`, `Interval` multiplication uses `UInt64` outer-saturation (`0 * ±inf = 0`), and `Int` `agg sum` folds into an exact 128-bit two's-complement accumulator (`Int128Acc`, zero `BigInt`).

### Unified Columnar SoA `Table`

Both `rel` and `lat` relations share one Structure-of-Arrays `Table` layout (`cols.length() == key_arity` for `rel`, `key_arity + 1` for `lat` with `cols[key_arity]` storing the lattice value):

- **Graded `PagedU32` / `PagedI32` paging**: Page-0 starts tiny and grows `0 -> 16 -> 64 -> 256 -> 1024` slots, avoiding 4 KB waste on small relations; every subsequent page is a fixed `1024`-slot (`4 KB`) chunk indexed by `tid >> 10` and `tid & 1023` with zero copying on growth.
- **Pay-as-you-go metadata columns**: `epochs: PagedI32` is always present; `upgrades: PagedI32` is allocated **only** for widenable lattices (`Interval` or custom `widen`); `proofs: PagedI32` is allocated **only** when `enable_provenance=true`.
- **Zero-slot 0-key fast path**: 0-key tables (`rel HasLeak().`, `lat Alert(; f: BoolOr).`) allocate **0** `pk_slots` and resolve primary-key lookups in O(1) directly from `tbl.len`.
- **Pure-EDB vs `EdbStore`**: pure-EDB `rel` tables store no duplicate `EdbStore` (`edb == None`) and delete directly via Knuth Algorithm R backward-shift + swap-remove + `pk_slots` shrink; mixed EDB+IDB `rel`s and all `lat` tables keep a deduplicated `EdbStore` so `clear_derived()` and recomputation always re-seed exact ground truth.

### `FlatHashIndex` & Cross-Stratum Freshness

Secondary indexes use an intrusive flat layout (`buckets: FixedArray[Int32]` + `next_tid: PagedI32`, zero per-bucket heap arrays), deduplicated per `(rel_id, sorted_cols)` by `IndexRegistry` (excluding 0-key tables and full-PK lookups handled directly by `pk_slots`):

- **Key-only indexes** (`includes_val_col == false`): lazily index only newly appended rows `[indexed_rows ..< tbl.len)`.
- **Value-column indexes** (`includes_val_col == true`): track `built_val_version` against `Table.val_version` (bumped on every insert, lattice overwrite, delete, or clear) and perform a clean full rebuild when stale.
- **Strict SCC prohibition**: value-column secondary indexes are **forbidden** inside an active recursive SCC where lattice values mutate in place (`allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)`); they are planned solely on frozen lower strata (including `NegAtom` probes).

### `EpochWindow`, Linear `PlanOp`, Two-Tier Guards & `ProofArena` GC

- **Half-open `EpochWindow` `(lo_excl, hi_incl]`**: unifies cold start, incremental Round 1, and recursive Round 2+ under a single window predicate (`ep > lo_excl && ep <= hi_incl`):

| Phase | `old_win` | `delta_win` | `total_win` | Active Branches |
| :--- | :--- | :--- | :--- | :--- |
| **Round 1** (cold `seen=0` or incremental `seen=last_seen_epoch`) | `(0, seen]` | `(seen, frozen_limit]` | `(0, frozen_limit]` | All branches whose atoms satisfy `max_epoch > lo_excl` |
| **Round 2+** (recursive SCC after committing `prev_delta_ep`) | `(0, prev_delta_ep - 1]` | `(prev_delta_ep - 1, prev_delta_ep]` (`use_delta_tids=true`) | `(0, prev_delta_ep]` | Only `drive_in_stratum == true` branches; iterates `tbl.delta_tids` directly |

  Each rule compiles one `CompiledBranch` per positive atom (`Old` / `Delta` / `Total` roles assigned by canonical AST index **before** Delta-First greedy join reordering, preventing duplicate derivations). If an initialized stratum has zero active branches in Round 1, the entire stratum is skipped in O(1).
- **Linear `PlanOp` executor**: 9 flat ops (`ScanFull`, `ProbePk`, `ProbeIndex`, `NegCheck`, `Filter`, `EvalLet`, `CheckLetEq`, `Agg`, `EmitHead`). Non-branching ops execute in a flat `while` loop; recursion occurs only on looping scans (`ScanFull`/`ProbeIndex`), bounding Wasm32 stack depth to the number of looping positive atoms.
- **Two-tier guard scheduling (`can_error`)**: during join planning, only statically infallible, zero-allocation guards (`NegAtom`, guaranteed-Bool `Filter`, infallible `CheckLetEq`) are pushed eagerly between joins. Post-join, **Tier 0** schedules ready infallible items (`!plan_item_can_error`, including `agg count()`) before **Tier 1** schedules potentially faulting items (arithmetic `/`, `%`, `+`, `-`, `*`, `sum`/`min`/`max`, custom fns) strictly in source order—so `d != 0` always shields `100 / d`.
- **`ProofArena` reserve-before-read GC**: callers always invoke `ensure_proof_capacity(need, extra_staged)` **before** reading any `Table.proofs` / `StagedTable.proofs` IDs. When capacity is tight—or opportunistically at round/run boundaries once `len >= next_gc_at` (`PROOF_GC_MIN_THRESHOLD = 65_536`, then `2 * live`) and `dead_hint > len / 2`—an iterative order-preserving Mark-and-Compact remaps live nodes in place (`dst <= old`), preserving `0 <= child < parent` without ever dangling a local `ProofNodeId`.

---

## 3. The 6 Wasm32 Hard Budgets Tuning Table

All 6 limits are configured via `EngineConfig::new(...)` (negative inputs clamp to `0`) and raise `ErrorKind::ResourceLimitExceeded` (`E017`) naming the tripped budget:

| `EngineConfig` Field | Default | What It Guards | Est. Wasm32 Memory at Default | `RunStats` Telemetry |
| :--- | ---: | :--- | :--- | :--- |
| `max_iterations` | `10_000` | Total fixpoint rounds across all strata in a single `run()` call | CPU / latency cap | `stats.iterations()` |
| `max_facts` | `1_000_000` | Live distinct primary keys across all `rel` and `lat` tables | Scales with `arena_cells` | `stats.total_facts()` |
| `max_arena_cells` | `4_000_000` | Shared cap over `ValTable` intern pools, SoA `Table` pages, and `EdbStore` | ~16–32 MB (4–8 B/cell) | `stats.arena_cells()` |
| `max_index_entries` | `4_000_000` | Combined `pk_slots` + secondary `FlatHashIndex` `buckets` & `next_tid` slots | ~16 MB (4 B/slot) | `stats.index_entries()` |
| `max_string_bytes` | `32_000_000` | Total UTF-16 bytes (`2 * utf16_len`) of interned strings | 32 MB | `stats.string_bytes()` |
| `max_proof_nodes` | `1_000_000` | Live nodes in `ProofArena` (compacts automatically before tripping) | 0 B if off; ~32–48 MB if on | `stats.proof_nodes()` |

Additional `EngineConfig` & `RunStats` controls:
- `widen_delay` (default **`3`**): per-key lattice upgrades allowed inside a recursive stratum before calling `widen(old, joined)` (observed via `stats.widening_applied()`).
- `enable_provenance` (default **`false`**): toggles `ProofArena` tracking.
- `stats.strata_evaluated()`: count of strata actually evaluated (not O(1)-skipped) in the most recent `run()`.

### Budget Symptom & Tuning Guide

| Tripped Budget (`E017`) | Common Root Cause | Recommended Fix |
| :--- | :--- | :--- |
| `max_iterations` | Negative-weight cycle in `Min<Int>`, unbounded counter (`x + 1`), or deep chain (`> 10_000` hops) | Use `Interval` widening or add upper bound; raise `max_iterations` only for legitimate deep DAGs |
| `max_facts` | Unintended Cartesian join or unbounded generated keys | Inspect `explain_plan().indexes`; add join keys or filter before head emission |
| `max_arena_cells` | Wide tuples, large `SetUnion` sets, or many `EdbStore` copies | Narrow projected columns (`ShredSpec`), deduplicate early, or raise `max_arena_cells` |
| `max_index_entries` | Many distinct query shapes creating multiple secondary `FlatHashIndex`es on large tables | Check `explain_plan().indexes`; align join key order or raise `max_index_entries` |
| `max_string_bytes` | Recursive `str_concat` growth or large raw JSON strings | Avoid unbounded string concatenation in recursive rules; shred only needed fields |
| `max_proof_nodes` | High-fanout `SetUnion` / multi-hop derivation graph with `enable_provenance=true` | Keep `enable_provenance=false` in batch/hot paths, or raise `max_proof_nodes` for audit runs |

```moonbit
// Tight sandbox profile for multi-tenant edge Wasm32 workers (~8–12 MB ceiling)
let cfg = @latticelog.EngineConfig::new(
  max_iterations=2_000,
  max_facts=100_000,
  max_arena_cells=500_000,
  max_index_entries=500_000,
  max_string_bytes=4_000_000,
  max_proof_nodes=100_000,
  widen_delay=3,
  enable_provenance=false,
)
let eng = @latticelog.Engine::new(config=cfg)
// Inspect live telemetry after `run()` or at any point via `eng.stats()`:
let st = eng.stats()
let _ = (
  st.total_facts(),
  st.arena_cells(),
  st.index_entries(),
  st.string_bytes(),
  st.proof_nodes(),
  st.iterations(),
  st.strata_evaluated(),
  st.widening_applied(),
)
```

---

## 4. Transaction Safety & Recovery Playbook

### Atomic Load & Ingest (Non-Aborting Rollback)

Every ingestion entrypoint—`load_program`, `add_fact`, `load_json[_str]_rows`, `load_json[_str]_shred`, and `load_json[_str]_doc`—captures `ValTable::snapshot()` with `errdefer rollback_to`, pre-evaluates ground facts and custom lattice joins, and pre-checks all budgets **before** mutating any table or schema:

- On any syntax, type, E006, JSON precision, depth, or budget error: **0 rows commit**, **0 schemas leak** (including `load_json_doc`), `ValTable` counters return to exact pre-call values, and **`eng.is_aborted()` stays `false`**.

### Runtime `aborted` Lock (`E018`) & Exact Recovery Sequence

At the start of `run()`, the engine saves `pre_run_snap` and sets `aborted = true`, clearing it only on normal completion. If any runtime fault occurs mid-fixpoint (`DivisionByZero` `E010`, `IntegerOverflow` `E011`, `FloatNonFinite` `E012`, `TypeMismatch` `E004`, `InvalidLatticeResult` `E016`, `ResourceLimitExceeded` `E017`), the engine locks to prevent reading half-converged tables:

| Allowed While `is_aborted() == true` | Blocked With `EngineAborted` (`E018`) |
| :--- | :--- |
| `is_aborted()`, `stats()`, `explain_plan()`, `retract()`, `retract_key()`, `clear_derived()`, `reset()` | `run()`, `query*()`, `explain()`, `load_program()`, `add_fact()`, `load_json_*()`, `register_lattice()`, `register_fn()` |

**Recovery workflow** (verified in `T15`):

```moonbit
// 1. Detect runtime fault and aborted lock
let _ = try {
  ignore(eng.run())
} catch {
  _err => () // e.g., DivisionByZero (E010) or ResourceLimitExceeded (E017)
}
if eng.is_aborted() {
  // 2. Remove offending EDB fact(s) (`retract` / `retract_key` work while aborted
  //    and perform pure read-only lookup without interning new values)
  ignore(eng.retract("Divisor", [Int(0L)]))
  // 3. Clear derived tables + compact proofs + rollback ValTable to pre-run snapshot + unlock
  eng.clear_derived()
  // 4. Re-converge cleanly from preserved EDB facts and compiled rules
  ignore(eng.run())
}
// Alternative: `eng.reset()` wipes schemas, rules, facts, and allocates a fresh `ValTable`
// while preserving `EngineConfig`, custom lattices, and custom functions.
```

### Incremental Updates, Widenable Strata & `retract` Equivalence

| Mutation | Execution Strategy | Semantic Guarantee |
| :--- | :--- | :--- |
| `add_fact` / `load_json_*` into non-widening stratum | True semi-naive incremental `EpochWindow` propagation; unaffected lower strata skipped in O(1) (`B3b-3`: 30×–92× faster than cold run) | Exact equivalence; strict downstream edges (`not`, `agg`, non-monotone reads) recompute only the downstream closure |
| `add_fact` / `load_json_*` touching a widenable recursive stratum (`Interval` or custom `widen`) | Automatically marks the widenable stratum and its transitive downstream closure for full re-seeding & recomputation | Guarantees exact batch equivalence `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` (since Cousot widening is non-associative across rounds) |
| `retract` / `retract_key` | Marks the edited stratum and its transitive downstream closure for recomputation (`mark_recompute_closure`); unaffected lower/sibling strata remain intact | Exact fresh fixpoint across lattice widening, negation, and aggregates without stale derivations |

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md) *(you are here)*
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
