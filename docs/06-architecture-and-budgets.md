# How It Works: Engine Internals, Wasm32 Budgets & Crash Recovery

This guide opens the hood of `wehhew/latticelog`. You will see how rules flow from source text to fast execution, how the memory layout stays compact and cycle-free across all 4 targets (`wasm-gc`, `wasm`, `js`, `native`), how to tune the **6 hard Wasm32 resource budgets**, and how to recover cleanly if a runtime error strikes mid-query.

---

## 1. One-Page Architecture Overview

```mermaid
flowchart TD
  A["DSL Source (StringView)"] --> B["Lexer & Pratt Depth-Guarded Parser (MAX_PARSE_DEPTH = 256)"]
  B --> C["Two-Pass Type & E006 Checker (Unification + Tarjan SCC + ValTone)"]
  C --> D["Linear PlanOp Compiler (IndexRegistry + Delta-First + Two-Tier Guards)"]
  D --> E["EpochWindow Semi-Naive Kernel (Round-Barrier StagedTable + LazyGroupCache)"]
  E --> F["Unified SoA Table (PagedU32 / PagedI32 + pk_slots + EdbStore)"]
  E --> G["FlatHashIndex (buckets + next_tid, val_version tracking)"]
  E --> H["ValTable (32-bit ValId + 6 Hash-Consed Pools)"]
  E --> I["ProofArena (Append-Only Int32 DAG + Mark-and-Compact GC)"]
```

- **Zero third-party dependencies**: pure MoonBit 1.0 (`moonbitlang/core` only), with zero `BigInt` or test/quickcheck code pulled into release builds (`v0.2.2`, `python3 scripts/measure_wasm_size.py`, `moonc v1.0.0-rc3`, decimal `1 KB = 1,000 B`, Linux `zlib 1.3.1` — `wasm-gc --release --strip`: **473.5 KB raw / 181.8 KB gz9**; `wasm --release --strip`: **482.6 KB raw / 199.4 KB gz9**, down `-19.4%` gz9 from `rc2`).
- **Zero reference-counting memory cycles (zero Perceus RC cycles)**: every internal graph (`ValTable`, `Table`, `FlatHashIndex`, `ProofArena`) connects records using plain integer array indices (`UInt32` / `Int32`), never cyclic heap object pointers — so reference-counted targets (`wasm` / `native`) never leak memory.

---

## 2. How the Core Data Structures Work

### Compact 32-Bit Value IDs (`ValId` & `ValTable`)

Instead of boxing every number, string, or set as a separate heap object, `latticelog` represents every runtime value as a **compact 32-bit integer ID (`ValId(UInt32)`)**:

- **Small integers live directly inside the ID** with zero heap allocation.
- **Longer values (strings, big ints, floats, sets, intervals)** are deduplicated once inside flat pools (hash-consing) in `ValTable`.
- Because identical values always share the exact same 32-bit ID, **checking equality is a single 32-bit integer comparison (`a == b`)**.

Bits `[31:29]` hold a 3-bit type tag and bits `[28:0]` hold a 29-bit payload (`MAX_POOL_IDX = 536_870_911`):

| Tag | Name | What Lives in the Payload / Backing Pool | Arena Budget Charge |
| :-: | :--- | :--- | :--- |
| `0` | `TAG_INLINE_INT` | 29-bit two's-complement signed `Int64` in `[-2^28, 2^28 - 1]` (`[-268_435_456, 268_435_455]`) | **0 cells** (zero heap alloc) |
| `1` | `TAG_SPECIAL` | Built-in constants: `0=false`, `1=true`, `2=val_bottom` (internal), `3=val_top`, `4=val_interval_empty`, `5=val_skip` (internal `Skip` sentinel, never persisted) | **0 cells** |
| `2` | `TAG_STR` | Deduplicated UTF-16 `strings: Array[String]` (zero-alloc lookup on `StringView` hit) | `1` cell + `2 * utf16_len` bytes |
| `3` | `TAG_BIG_INT` | Overflow `Int64` pool strictly outside `[-2^28, 2^28 - 1]` | `2` cells |
| `4` | `TAG_FLOAT` | Canonical finite `Double` pool (`-0.0 -> +0.0`, keyed by `UInt64` bit pattern; rejects `NaN`/`±Inf`) | `2` cells |
| `5` | `TAG_SET` | Flat CSR pool (`set_elems: Array[ValId]`, `set_offsets: Array[Int32]`, slot `0` = `set[]`) | `len + 1` cells |
| `6` | `TAG_INTERVAL` | Parallel flat pool (`iv_lo`, `iv_hi`, `iv_flags` bitmask for `-inf`/`+inf`, slot `0` = `[-inf, +inf]`) | `3` cells |
| `7` | `TAG_EXT` | Custom values (`tag: Int32`, `payload: Bytes`) | `payload.len / 4 + 2` cells |

- **Identical results across all 4 targets**: every internal open-addressed hash table uses a fixed-seed deterministic 32-bit mixer (`HASH_SEED = 0x811C_9DC5U`) over UTF-16 code units (`hash_str_utf16`). Every user-visible ordering (`query`, `query_json`, `EachEntry`, `load_json_doc`, and `Float` `agg sum` left-fold) sorts via `String::lexical_compare` and canonical `semantic_compare`.
- **No silent overflow or Wasm traps (checked arithmetic)**: `Int64` math checks overflow explicitly (including `MIN_VALUE / -1` and `MIN_VALUE % -1`), `to_int` checks `[-2^63, 2^63)` before truncating a `Double`, `Interval` multiplication uses `UInt64` outer-saturation (`0 * ±inf = 0`), and `Int` `agg sum` accumulates into an exact 128-bit two's-complement counter (`Int128Acc`, zero `BigInt`).

### Column-Oriented Paged Tables (Unified SoA `Table`)

Both `rel` and `lat` relations use one **column-oriented paged table** (Structure-of-Arrays, `cols.length() == key_arity` for `rel`, `key_arity + 1` for `lat` where `cols[key_arity]` stores the lattice value):

- **Small start, zero-copy growth (`PagedU32` / `PagedI32`)**: Page 0 starts tiny and grows `0 -> 16 -> 64 -> 256 -> 1024` slots so small tables never waste 4 KB upfront. Every page after that is a fixed `1024`-slot (`4 KB`) block addressed by `tid >> 10` and `tid & 1023`, so growing a large table never reallocates or copies existing pages.
- **Pay-as-you-go metadata columns**: `epochs: PagedI32` is always present to track when each row changed; `upgrades: PagedI32` is allocated **only** for widenable lattices (`Interval` or custom `widen`); `proofs: PagedI32` is allocated **only** when `enable_provenance=true`.
- **Zero-slot fast path for 0-key tables**: flag tables (`rel HasLeak().`, `lat Alert(; f: BoolOr).`) allocate **0** `pk_slots` and check existence in O(1) directly from `tbl.len`.
- **Pure input tables vs mixed tables (`EdbStore`)**: pure-EDB `rel` tables (never written by a rule head) keep no duplicate `EdbStore` (`edb == None`) and delete in place via Knuth Algorithm R backward-shift + swap-remove + 25%-hysteresis `pk_slots` shrink (halving capacity only once `len <= cap / 4`, or clearing when `len == 0`, to prevent boundary rehash thrashing). Mixed EDB+IDB `rel` tables and all `lat` tables keep a deduplicated `EdbStore` so `clear_derived()` and recomputation always re-seed exact original input facts.
- **Page-level Min/Max Zone Maps (`v0.2.0`)**: for `Int` and `Float` columns, each 1024-slot page maintains a lazy `(min, max, valid)` summary (zero overhead for non-numeric columns; kept synchronized across inserts, `remove_tid` swap-removes, `overwrite_lat_val`, and clears) so range-filtered `ScanFull` loops skip non-overlapping pages in O(1).

### Flat Array Indexes (`FlatHashIndex`) & Freshness

Secondary indexes are built lazily on demand using a **flat array layout** (`buckets: FixedArray[Int32]` + `next_tid: PagedI32`, plus optional `bucket_counts: FixedArray[Int32]` for O(1) cardinality estimation in `ProbeIntersectMin` — zero per-bucket heap arrays). `IndexRegistry` shares one index per `(rel_id, sorted_cols)` across all rules (skipping 0-key tables and full primary-key lookups already served by `pk_slots`):

- **Key-only indexes** (`includes_val_col == false`): catch up incrementally by indexing only newly appended rows `[indexed_rows ..< tbl.len)`.
- **Value-column indexes** (`includes_val_col == true`): compare `built_val_version` against `Table.val_version` (bumped on every insert, lattice overwrite, delete, or clear) and rebuild cleanly only when stale.
- **Never used on mutating loops (strict SCC prohibition)**: value-column secondary indexes are **forbidden** inside an active recursive rule loop where lattice values update in place (`allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)`); they are planned exclusively on frozen earlier stages (including `NegAtom` probes).

### Version-Windowed Incremental Loop (`EpochWindow`), Linear `PlanOp`, Guard Ordering & Proof GC

- **Only scanning newly changed rows (`EpochWindow` `(lo_excl, hi_incl]`)**: every row records the version number (`epoch`) of its latest change. A single half-open window check (`ep > lo_excl && ep <= hi_incl`) drives cold runs, incremental Round 1, and recursive Round 2+ without duplicating execution code:

| Phase | `old_win` | `delta_win` | `total_win` | Active Branches |
| :--- | :--- | :--- | :--- | :--- |
| **Round 1** (cold `seen=0` or incremental `seen=last_seen_epoch`) | `(0, seen]` | `(seen, frozen_limit]` | `(0, frozen_limit]` | All branches whose atoms satisfy `max_epoch > lo_excl` |
| **Round 2+** (recursive SCC after committing `prev_delta_ep`) | `(0, prev_delta_ep - 1]` | `(prev_delta_ep - 1, prev_delta_ep]` (`use_delta_tids=true`) | `(0, prev_delta_ep]` | Only `drive_in_stratum == true` branches; iterates `tbl.delta_tids` directly |

  Each rule compiles one `CompiledBranch` per positive body atom (`Old` / `Delta` / `Total` roles assigned by canonical AST order **before** Delta-First greedy join reordering, guaranteeing zero duplicate derivations). If a previously converged stage has zero active branches in Round 1, the entire stage is skipped in O(1).
- **Flat 11-op executor (`PlanOp`)**: rules compile into 11 flat instructions (`ScanFull`, `ProbePk`, `ProbeIndex`, `ProbeIntersectMin`, `DedupCut`, `NegCheck`, `Filter`, `EvalLet`, `CheckLetEq`, `Agg`, `EmitHead`). Non-looping steps run in a straight `while` loop; recursion happens only on looping scans (`ScanFull`/`ProbeIndex`/`ProbeIntersectMin`), capping Wasm32 stack depth at the number of looping positive atoms. `DedupCut` uses compile-time backward live-variable analysis to deduplicate fan-out subtrees when sound (no lattice-head influence, no `agg`, zero runtime-error subtree; active under both `enable_provenance=false` and `enable_provenance=true`, preserving bit-identical witness derivation), while `ProbeIntersectMin` dynamically picks the shorter index bucket on 2-way shared-variable joins while verifying both `EpochWindow` bounds.
- **Safe guards run before risky math (two-tier `can_error` scheduling)**: during join planning, only statically type-proven infallible, non-`Skip`, zero-allocation checks (`NegAtom`, guaranteed-Bool `Filter`, infallible `CheckLetEq`, and L1 `EvalLet` aliases used by pending joins) are pushed early between joins — strictly excluding `Flat`/`Any`/`TopLit`/`Custom` operands and never crossing an earlier fallible item. After joins finish, **Tier 0** runs ready infallible steps (`!plan_item_can_error`, including `agg count()`) before **Tier 1** runs steps that could fault (arithmetic `/`, `%`, `+`, `-`, `*`, `sum`/`min`/`max`, custom functions) in strict source order — so a guard like `d != 0` always protects `100 / d`.
- **Automatic cleanup of obsolete proofs (`ProofArena` node-bounded reserve-before-read GC & `O(|SubDAG|)` export)**: before reading any `Table.proofs` / `StagedTable.proofs` ID, callers invoke `ensure_proof_capacity(need, extra_staged)`. Each stratum tracks an exact upper bound of proof nodes it allocated (`StratumState.proof_alloc_bound` via monotonic `ProofArena.total_allocated`), feeding invalidated node counts into `dead_hint` on recomputation so large arenas (`> 4096` nodes) avoid unconditional compaction on every recompute and compact only when capacity runs low or `len >= next_gc_at` (`PROOF_GC_MIN_THRESHOLD = 65_536`, then `2 * live`) with `dead_hint > len / 2`. An iterative, order-preserving Mark-and-Compact pass skips the unchanged live prefix `[0 ..< first_dead)` and slides surviving nodes down in place (`dst <= old`), preserving `0 <= child < parent`; `explain()` uses dual sparse integer sets so single-node export scales as `O(|SubDAG|)` rather than `O(|ProofArena|)`.

---

## 3. Hard Wasm32 Budgets & How to Tune Them

Because untrusted rules or data can easily blow up memory or CPU in a browser or edge worker, `latticelog` enforces **7 hard resource budgets** via `EngineConfig::new(...)` and `EngineConfig::with_max_join_steps(...)` (negative values clamp to `0`, where `max_join_steps = 0L` disables the join-step cap). Tripping any limit stops cleanly with `ErrorKind::ResourceLimitExceeded` (`E017`) naming the exact budget that ran out:

| `EngineConfig` Field / Builder | Default | What It Caps | Est. Wasm32 Memory / CPU at Default | `RunStats` Metric |
| :--- | ---: | :--- | :--- | :--- |
| `max_iterations` | `10_000` | Total fixpoint rounds across all stages in a single `run()` call | CPU / latency cap | `stats.iterations()` |
| `max_join_steps` (`with_max_join_steps`) | `50_000_000L` | Inner join/probe/scan/negation/aggregation steps per `run()` (`0L` = unlimited) | CPU DoS cap | `stats.join_steps()` |
| `max_facts` | `1_000_000` | Live distinct primary keys across all `rel` and `lat` tables | Scales with `arena_cells` | `stats.total_facts()` |
| `max_arena_cells` | `4_000_000` | Shared cap over `ValTable` pools, SoA `Table` pages, and `EdbStore` | ~16–32 MB (4–8 B/cell) | `stats.arena_cells()` |
| `max_index_entries` | `4_000_000` | Combined `pk_slots` + secondary `FlatHashIndex` `buckets` & `next_tid` slots | ~16 MB (4 B/slot) | `stats.index_entries()` |
| `max_string_bytes` | `32_000_000` | Total UTF-16 bytes (`2 * utf16_len`) of deduplicated strings | 32 MB | `stats.string_bytes()` |
| `max_proof_nodes` | `1_000_000` | Live nodes in `ProofArena` (compacts dead records first before failing) | 0 B if off; ~32–48 MB if on | `stats.proof_nodes()` |

Other `EngineConfig` & `RunStats` knobs:
- `widen_delay` (default **`3`**): how many times a key's lattice value may upgrade inside a recursive stage before `widen(old, joined)` fires (count visible via `stats.widening_applied()`).
- `widen_thresholds` (default **`[]`**) & `narrow_iterations` (default **`0`**): optional sorted threshold landmarks for `Interval` widening and bounded post-widening narrowing passes (count visible via `stats.narrowing_applied()`).
- `enable_provenance` (default **`false`**): turns `ProofArena` explanation tracking on or off.
- `stats.strata_evaluated()`: number of stages actually evaluated (not O(1)-skipped) during the last `run()`.
- **Epoch overflow protection**: internal `Int32` epochs automatically rank-compress live epochs onto `1..K` at quiescent boundaries before approaching `Int32::max_value()` (and raise `E017` `max_epoch` if exhausted inside a run).

### Symptom → Root Cause → Fix

| Tripped Budget (`E017`) | Usual Culprit | Recommended Fix |
| :--- | :--- | :--- |
| `max_iterations` | Negative-weight cycle in `Min<Int>`, unbounded counter (`x + 1`), or a very long chain (`> 10_000` hops) | Use `Interval` widening or add an upper bound; raise `max_iterations` only for legitimate deep chains |
| `max_join_steps` | High-fanout intermediate join probes filtered or deduplicated before producing output rows | Tighten join keys/filters, inspect `explain_plan().indexes`, or raise via `with_max_join_steps(...)` (`0L` = unlimited) |
| `max_facts` | Accidental cross-join (missing shared variable) or unbounded generated keys | Inspect `explain_plan().indexes`; add missing join keys or filter earlier |
| `max_arena_cells` | Wide rows, huge `SetUnion` sets, or uncompacted long-lived `ValTable` churn | Call `eng.compact_values()` between churn cycles, project fewer columns with `ShredSpec`, or raise `max_arena_cells` |
| `max_index_entries` | Many distinct join patterns creating extra secondary `FlatHashIndex`es on large tables | Check `explain_plan().indexes`; align join key order or raise `max_index_entries` |
| `max_string_bytes` | Recursive `str_concat` growing strings without bound, or long-lived string churn | Call `eng.compact_values()` after retracting stale facts, avoid unbounded recursion, or shred only needed fields |
| `max_proof_nodes` | High-fanout `SetUnion` or deep multi-hop derivations with `enable_provenance=true` | Keep `enable_provenance=false` on hot/batch paths, or raise `max_proof_nodes` for audit runs |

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
).with_max_join_steps(5_000_000L)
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
  st.join_steps(),
  st.strata_evaluated(),
  st.widening_applied(),
  st.narrowing_applied(),
)
```

---

## 4. Transaction Safety & Crash Recovery Playbook

### All-or-Nothing Loading (No Aborted Lock on Bad Input)

Every load entrypoint — `load_program`, `add_fact`, `load_json[_str]_rows`, `load_json[_str]_shred`, and `load_json[_str]_doc` — saves a `ValTable::snapshot()` with `errdefer rollback_to`, pre-evaluates ground facts and custom lattice joins, and pre-checks all budgets **before** touching any table or schema:

- If anything fails (syntax, type, E006, JSON precision, nesting depth, or budget): **0 rows commit**, **0 schemas leak** (including `load_json_doc`), all `ValTable` counters snap back to their exact pre-call values, and **`eng.is_aborted()` stays `false`**.

### The Runtime Safety Lock (`aborted` / `E018`) & Exact Recovery Steps

When `run()` starts, the engine saves a `pre_run_snap` checkpoint and flips on a safety lock (`aborted = true`), clearing it only when execution finishes cleanly. If a runtime fault happens mid-calculation (`DivisionByZero` `E010`, `IntegerOverflow` `E011`, `FloatNonFinite` `E012`, `TypeMismatch` `E004`, `InvalidLatticeResult` `E016`, `ResourceLimitExceeded` `E017`), the lock stays engaged so callers can **never accidentally read half-computed results**:

| Allowed While `is_aborted() == true` | Blocked With `EngineAborted` (`E018`) |
| :--- | :--- |
| `is_aborted()`, `stats()`, `explain_plan()`, `retract()`, `retract_key()`, `retract_key_json[_str]()`, `clear_derived()`, `reset()` | `run()`, `query*()`, `explain()`, `explain_json[_str]()`, `fork()`, `compact_values()`, `load_program()`, `add_fact()`, `load_json_*()`, `register_lattice()`, `register_fn()` |

**4-step recovery workflow** (verified in `T15`):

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

> **Memory Lifecycle Best Practice (`fork()` vs `compact_values()` vs `clear_derived()` vs `reset()`)**:
> - For **transient What-If queries** (e.g. simulating a CVE exemption or link failure without mutating the primary engine), call **`Engine::fork()`** — it performs an isolated full deep copy of all mutable pages and pools in sub-millisecond time (~0.5 ms on 52k rows) and is cleanly reclaimed when dropped.
> - For **long-lived streaming services** that continuously ingest and retract unique strings, `SetUnion` sets, or `Custom(Bytes)` blobs across many rounds, call **`Engine::compact_values()`** periodically (e.g. when `stats.arena_cells()` or `stats.string_bytes()` crosses a watermark) to reclaim unreferenced `ValTable` entries in place without losing live tables, EDB facts, rules, or `explain()` DAGs. `compact_values()` is **fork-safe** (deep-clones `CompiledProgram` and `ProofNode` payloads before remapping) and swaps in a fresh `ValTable` rather than mutating pools in place, so `RowView` instances should still be consumed inside `query_rows` callbacks (any escaped `RowView` retains the prior `ValTable` until dropped). Use **`Engine::reset()`** only when discarding all schemas and facts.

### Incremental Updates, Widenable Loops & `retract` Equivalence

| Change You Make | What the Engine Does | Exactness Guarantee |
| :--- | :--- | :--- |
| `add_fact` / `load_json_*` into a non-widening stage | True semi-naive incremental `EpochWindow` propagation; unaffected earlier stages are skipped in O(1) (`B3b-3`: 27×–96× faster than a cold run) | Exact equivalence; strict downstream dependencies (`not`, `agg`, non-monotone reads) recompute only the downstream closure |
| `add_fact` / `load_json_*` touching a widenable recursive stage (`Interval` or custom `widen`) | Automatically marks that stage and its downstream stages for full re-seeding & recomputation | Guarantees exact batch equivalence `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` (since Cousot widening depends on arrival order across rounds) |
| `retract` / `retract_key` | Marks the edited stage and its downstream stages for recomputation (`mark_recompute_closure`); unaffected earlier or sibling stages stay untouched | Exact fresh fixpoint across widening, negation, and aggregates with zero stale derivations |

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Explanations (`explain()`), JSON Bridge & Fast `FromRow` Reads](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [How It Works: Engine Internals, Wasm32 Budgets & Crash Recovery](06-architecture-and-budgets.md) *(you are here)*
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
