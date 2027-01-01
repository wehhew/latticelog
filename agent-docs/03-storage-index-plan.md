# Handbook 03: Storage, Indexes, Query Planner & Evaluator (`datalog/` Ranks 2–6)

## 1. Scope & Owned Files

Covers the unboxed 32-bit value arena, columnar paged tables, Min/Max Zone Maps, flat secondary hash indexes, `PlanOp` query compilation, and runtime expression/lattice/aggregate evaluation.

| File | Rank | Responsibility |
| :--- | :---: | :--- |
| `datalog/value.mbt` | 2 | Public `Value` (9 variants), 32-bit `ValId`, `ValTable` (6 hash-consed pools, `set_depths`/`set_tree_nodes` guards, `snapshot`/`rollback_to`/`clone`), `NodeBudget`. |
| `datalog/value_ops.mbt` | 3 | `SetSortMemo`, `semantic_compare_memo`, `materialize_bounded_opt`, `set_*`, `interval_*` (`interval_widen_thresholds`, `interval_narrow`, etc.), string ops (`str_slice_utf16`, `str_split_set`, `val_to_str`). |
| `datalog/row_view.mbt` | 4 | Public `FromRow` trait and escape-safe `RowView` snapshot cursor (`len`, `col_index`, `get_int32`/`get_int64`/`get_float`/`get_bool`/`get_str`/`get_value`, `is_top`, `to_values`). |
| `datalog/table.mbt` | 5 | `IndexBudget`, `PagedU32`/`PagedI32`, `EdbStore`, `PageZoneMap`/`ZonePred`, unified SoA `Table` (`remove_tid`, `clear_release`, `clone`), `Int128Acc`. |
| `datalog/index.mbt` | 5 | `FlatHashIndex` (`buckets`, `bucket_counts`, `next_tid`), `IndexSpec`, `IndexRegistry` deduplication & `format_summary`. |
| `datalog/plan.mbt` | 6 | `EpochWindow`, `WindowRole`, `PlanOp` (11 ops), `CompiledBranch`/`CompiledRule`/`CompiledProgram`, Delta-First join planner, `ProbeIntersectMin`, `attach_zone_preds`, `insert_dedup_cuts`. |
| `datalog/eval.mbt` | 6 | `CustomLatticeRegistry`, `CustomFnRegistry`, `DedupSet`, `LazyGroupCache`, `eval_agg_step`, `eval_compiled_expr` (Kleene 3VL), `lattice_join_vid` / `leq` / `widen` / `narrow`. |

## 2. Core Data Structures & Control Flow

### 32-Bit `ValId` & 6-Pool `ValTable` (`value.mbt`)

`ValId(UInt32)` packs a 3-bit tag (`[31:29]`) + 29-bit payload (`[28:0]`, `MAX_POOL_IDX = 536_870_911`):

| Tag | Constant | Backing Pool / Representation |
| :---: | :--- | :--- |
| `0` | `TAG_INLINE_INT` | Signed 29-bit inline `Int64` in `[-2^28, 2^28 - 1]` (`0` cells). |
| `1` | `TAG_SPECIAL` | Sentinels `val_false`, `val_true`, `val_bottom` (internal), `val_top`, `val_interval_empty`, `val_skip` (internal `Skip`, never persisted) (`0` cells). |
| `2` | `TAG_STR` | `strings` pool (UTF-16 dedup; tracks `string_bytes`). |
| `3` | `TAG_BIG_INT` | `int64s` pool for integers outside inline 29-bit range. |
| `4` | `TAG_FLOAT` | `floats` + `float_bits` pool (`-0.0 -> +0.0`, finite only). |
| `5` | `TAG_SET` | CSR `set_elems`, `set_offsets`, `set_depths`, `set_tree_nodes` (slot `0` = `val_empty_set`). |
| `6` | `TAG_INTERVAL` | Parallel `iv_lo`, `iv_hi`, `iv_flags` (slot `0` = `val_interval_top`). |
| `7` | `TAG_EXT` | `exts` (`CustomEntry { tag, payload }`). |

`ValTable` accounts for `arena_cells` (pools) separately from `ext_arena_cells` (SoA `Table` pages and `EdbStore`) against shared `max_arena_cells`, so `ValTable::rollback_to` never overwrites live table counts.

### Unified SoA `Table` & Linear `PlanOp` Compiler (`table.mbt`, `plan.mbt`)

- **Columnar `Table`**: `rel` has `key_arity` columns (`lat_kind == None`); `lat` has `key_arity + 1` columns where `cols[key_arity]` is the lattice value. `PagedU32` / `PagedI32` grow Page-0 in tiers (`0 -> 16 -> 64 -> 256 -> 1024`), then fixed `1024`-slot (`PAGE_SIZE`) pages without relocating earlier pages.
- **0-key & EDB fast paths**: `key_arity == 0` tables allocate 0 `pk_slots` (`pk_lookup_vals`/`pk_lookup_regs` return `0` when `len > 0`, `-1` when empty). Pure-EDB `rel` tables set `edb = None` and edit in place; mixed EDB+IDB `rel` tables and all `lat` tables retain `EdbStore` to re-seed original EDB truth on recomputation. `EdbStore::remove_exact` uses Knuth Algorithm R backward-shift deletion + 25% shrink hysteresis (preserving the `row_width == 0` guard), and `EdbStore::remove_key` forwards mixed `rel` (`key_arity == row_width`) to `remove_exact` and fast-clears 0-key `lat`. `ValTable::set_union` runs a zero-alloc `set_range_is_subset` fast path (`b <= a` or `a <= b`, with narrowing binary search when `|small| * 8 <= |big|`) before allocating an output buffer.
- **Semi-naive branch planning**: `compile_program` builds `max(1, n_pos)` `CompiledBranch`es per rule. `WindowRole` (`Old` / `Delta` / `Total`) is bound by canonical AST index **before** Delta-First greedy join reordering (`score_pos_atom`), guaranteeing zero duplicate derivations.
- **11 `PlanOp` instructions**: `ScanFull`, `ProbePk`, `ProbeIndex`, `ProbeIntersectMin`, `DedupCut`, `NegCheck`, `Filter`, `EvalLet`, `CheckLetEq`, `Agg`, `EmitHead`.
- **Guard scheduling**: `drain_safe_pushdowns` tracks proven `ExprType` (`var_types : Array[ExprType]` via `advance_proven_types`, tightening `narrow_proven_type` so proven `Scalar(T)` is never downgraded to `Flat(T)`) and pushes ONLY statically error-free, `!expr_can_skip`, zero-alloc items (`NegAtom`, `compiled_expr_is_guaranteed_bool` + `plan_expr_no_alloc_typed` `Filter`, `!compiled_expr_can_error` + `plan_expr_no_alloc_typed` `CheckLetEq`, and L1 `EvalLet` aliases referenced by pending `PosAtom`s) subject to a strict no-earlier-fallible-item barrier; remaining items run via two-tier scheduling (Tier 0 `!plan_item_can_error` before Tier 1 fallible ops in source order).

## 3. Hard Invariants & Subtle Pitfalls

- **Exponential `Set` DAG & materialization guards (`value.mbt`, `value_ops.mbt`)**:
  - `MAX_SET_DEPTH = 64` (`set_depths`) and `set_tree_nodes` (capped at `ValTable::set_tree_node_limit() = min(max_arena_cells, MAX_SET_TREE_NODES)` where `MAX_SET_TREE_NODES = 262_144`) reject exponentially shared nested `Set` DAGs at intern time.
  - `materialize_bounded_opt` enforces `ValTable::materialize_node_limit() = max(max_arena_cells, MAX_MATERIALIZE_NODES)` (`MAX_MATERIALIZE_NODES = 4_000_000`) via `NodeBudget`.
- **`RowView` escape safety (`row_view.mbt`)**:
  - `RowView` owns an immutable `FixedArray[ValId]` snapshot (`Table::snapshot_row`), its `ValTable` reference, and `col_names`, surviving `clear_derived()` and `reset()`.
- **`Table::remove_tid` & 25% shrink hysteresis (`table.mbt`)**:
  - Runs Knuth Algorithm R backward-shift on `pk_slots` BEFORE swap-moving `last -> tid`.
  - Releases all secondary `FlatHashIndex`es, clears `delta_tids`, bumps `val_version`, and invalidates/truncates Zone Maps via `zone_on_remove(tid, last)`.
  - Shrinks `pk_slots` with **25% hysteresis**: halves capacity while `target_cap > 16 && self.len <= target_cap >> 2` (or clears to `0` when `len == 0`) to avoid boundary rehash thrashing. Shrinks SoA pages to `compute_paged_cap_for(self.len)` and refunds exact counts to `vt.ext_arena_cells` and `IndexBudget`.
- **Page-level Min/Max Zone Maps (`table.mbt`, `plan.mbt`, `exec.mbt`)**:
  - Allocated ONLY for concrete `Int` (`MinInt`/`MaxInt`) and `Float` (`MinFloat`/`MaxFloat`) columns (`schema_col_zone_kind` excludes `Any`, `Flat(_)`, `Custom(_)`, `Str`, `Bool`, `Set`, `Interval`).
  - `attach_zone_preds` attaches `ZonePred`s (`ZLt`/`ZLe`/`ZGt`/`ZGe`) ONLY to `ScanFull` ops and halts at the first potentially data-erroring op so runtime errors are never suppressed.
  - At runtime (`exec.mbt`), `zone_page_excluded` runs ONLY on non-`use_delta_tids` `ScanFull` loops and lazily recomputes dirty pages. Dirtying hooks: `overwrite_lat_val` (`zone_invalidate_page`), `remove_tid` (`zone_on_remove`), `clear_release` (`zone_clear_all`).
- **`FlatHashIndex` freshness & SCC prohibition (`index.mbt`, `plan.mbt`)**:
  - Key-only indexes (`includes_val_col == false`) append incrementally from `indexed_rows`; value-column indexes (`includes_val_col == true`) check `built_val_version == tbl.val_version` and fully rebuild on mismatch.
  - Value-column secondary indexes are **strictly forbidden inside the same stratum** (`allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)`); legal only on frozen lower strata and `NegAtom`.
  - `track_counts = true` allocates `bucket_counts` (charging `2x` bucket slots to `IndexBudget`) for O(1) cardinality estimation in `ProbeIntersectMin`.
- **`ProbeIntersectMin` (`plan.mbt`, `exec.mbt`)**:
  - Pairs two `ProbeIndex` candidates ONLY when no `ProbePk` (`score >= 9_000`) is available, they share **exactly 1** newly bound variable (`count_shared_strings == 1`), and binding either side turns the other into a full `ProbePk`. Runtime probes the shorter bucket (skipping building the second index if `len_first <= 8` or `len_first * 64 < tbl_second.len`).
- **`DedupCut` soundness & provenance safety (`plan.mbt`, `eval.mbt`, `exec.mbt`)**:
  - `insert_dedup_cuts` skips rules with `Custom(_)` head lattices and inserts a cut ONLY when variables die at the cut point, downstream work exists (`suffix_has_work`), and the suffix has zero `Agg`, zero error-capable expressions, and statically proven head column/lattice types (`suffix_safe`).
  - **Active when `enable_provenance == true`**: `exec.mbt` allocates/resets `rule_dedups` unconditionally and caches parallel `DedupSet.pc_tids` alongside `pc_vals` on fused `ProbeIndex + DedupCut` so `ctx.matched_tids` is restored on both cache hit and miss, keeping `explain()` DAGs bit-identical.
  - `DedupSet` is soft-capped (never raises `E017`): trips an adaptive 0%-hit circuit breaker at `cap >= 16_384` and passes through cleanly on saturation.
- **Kleene 3VL & `Int128Acc` (`eval.mbt`, `table.mbt`)**:
  - `eval_compiled_expr` evaluates `&&`/`||` with Kleene 3VL (`false && Skip -> false`, `true || Skip -> true`, `true && Skip -> Skip`).
  - `Int` `agg sum` accumulates into exact 128-bit `Int128Acc` (permutation-independent, zero `BigInt`); `Float` `agg sum` sorts matching `tid`s via `Table::compare_keys` before left-folding.

## 4. Cross-Module Coupling

- `index.mbt` <-> `table.mbt` is one of the two whitelisted mutual cycles in `AllowedFileCycle` (`tools/ci_audit/audit.mbt`). Keep `plan.mbt` and `eval.mbt` strictly acyclic.
- Adding mutable fields to `ValTable`, `Table`, `FlatHashIndex`, or `LazyGroupCache` requires updating their `::clone()` methods (used by `Engine::fork()`) and `ValTable::snapshot()` / `rollback_to()` for pooled state.

## 5. Targeted Verification Commands

```bash
moon test datalog/value_wbtest.mbt --target wasm-gc
moon test datalog/stage8_wbtest.mbt --target wasm-gc
moon test test/stage8_test.mbt --target wasm-gc
moon test datalog/hardening_wbtest.mbt --target wasm-gc
```
