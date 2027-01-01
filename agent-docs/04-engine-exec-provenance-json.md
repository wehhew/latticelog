# Handbook 04: Engine Lifecycle, Execution, Narrowing, Provenance & JSON (`datalog/` Ranks 3 & 7–11)

## 1. Scope & Owned Files

Covers `Engine` state and transactions, semi-naive `EpochWindow` execution, bounded descending narrowing, `ProofArena` why-provenance, RFC 8259 JSON loaders/shredder/exporters, and public ABI entrypoints. Public ABI source of truth: [datalog/pkg.generated.mbti](../datalog/pkg.generated.mbti).

| File | Rank | Responsibility |
| :--- | :---: | :--- |
| `datalog/json_codec.mbt` | 3 | `JsonIntEncoding`, `ShredStep`, `ShredExpr`, `ShredRule`, `ShredSpec`, `parse_json_strict`, `parse_rfc8259_exact_i64`, `safe_json_string`, canonical JSON encoders & row/key decoders. |
| `datalog/provenance.mbt` | 7 | `ProofNode` (6 variants), `NegReason`, `AggProofSummary`, `ProofArena`, `compact_proof_arena` (Mark-and-Compact GC), iterative `export_proof_dag_json`. |
| `datalog/engine.mbt` | 8 | `StratumState`, `StagedTable`, `EvalCtx`, `Engine` container, `Engine::new`, `fork()`, `register_lattice`, `register_fn`, `compact_values()`, `ensure_epoch_headroom()`, `renormalize_epochs()`, `clear_derived()`, `reset()`, `count_rows`, `contains_key`, `query_key*`, `query*`, `explain()`, `ensure_proof_capacity`. |
| `datalog/ingest.mbt` | 9 | Atomic `Engine::load_program`, `add_fact`, `add_facts`, `FactBatchStager::commit`, `retract`, `retract_key`. |
| `datalog/narrow.mbt` | 9 | Isolated full-$T_P$ descending narrowing helpers: `Engine::seed_narrow_rhs`, `Engine::commit_narrow_step`. |
| `datalog/exec.mbt` | 9 | `emit_head`, `stage_merge`, `exec_ops`, `commit_staged_round`, `run_stratum`, `Engine::needs_run`, `Engine::run`. |
| `datalog/json_shred.mbt` | 10 | `ShredEvalResult` (`Found \| BranchMiss \| SkipRule`), iterative `validate_shred_spec`, iterative stack `Engine::load_json_shred` & `load_json_str_shred`. |
| `datalog/json_rows.mbt` | 10 | `load_json_rows`, `load_json_str_rows`, `query_json`, `query_typed`, 4-table `load_json_doc`/`load_json_str_doc`, read-only `explain_json[_str]`, `retract_key_json[_str]`. |
| `datalog/lib.mbt` | 11 | Public `version()`, `validate_program()`, `validate_program_with()`. |
| `datalog/extends.mbt` | 11 | `pub extend` method exports (`Eq`, `Show`) for public types under `+implicit_impl_as_method`. |

## 2. Core Data Structures & Control Flow

### Semi-Naive `EpochWindow` Execution (`exec.mbt`)

- `Engine::run()` saves `pre_run_snap = vt.snapshot()`, sets `aborted = true`, evaluates strata `0 ..< n_strata` via `run_stratum`, runs opportunistic post-run `compact_proofs`, and clears `aborted = false` only on normal convergence.
- **Round 1**: `old_win = (0, seen]`, `delta_win = (seen, frozen_limit]`, `total_win = (0, frozen_limit]`. Already-initialized strata with zero active branches skip in O(1).
- **Round 2+ (recursive SCCs)**: `delta_win = (prev_delta_ep - 1, prev_delta_ep]` with `use_delta_tids = true`, skipping branches where `drive_in_stratum == false`.
- **Round barrier**: all derivations funnel through `emit_head` -> `stage_merge` into `StagedTable`s, committed atomically via `commit_staged_round`.
- **Widenable strata (`stratum_has_widen`)**: any `add_fact`, `add_facts`, or JSON ingestion touching a widenable recursive stratum marks that stratum and its downstream closure (`mark_recompute_closure`) for full `clear_and_reseed_stratum` recomputation so incremental runs match batch runs (`needs_run()` returns `true` while staged).

### Bounded Descending Narrowing (`narrow.mbt`, `exec.mbt`)

- Runs ONLY when `is_rec && config.narrow_iterations > 0 && stratum_widened > 0` on narrowable lattices (`Interval` or custom `LatticeOps.narrow`).
- Each step captures `pre_step_ep` BEFORE allocating `step_ep`, seeds an isolated `rhs` `StagedTable` from `tbl.edb` (`seed_narrow_rhs`), runs full-$T_P$ (`isolated_rhs = true`), and commits via `commit_narrow_step` strictly when `rhs <= old`.
- Built-in `Interval` calls `lattice_narrow_vid` -> `ValTable::interval_narrow` -> `ValTable::interval_meet` (bounded descending `meet`, distinct from textbook Cousot `Interval::narrow` in `datalog/lattice/builtins.mbt`). Custom `narrow` callbacks are checked against `rhs <= n <= old`, raising `InvalidLatticeResult` (`E016`) on violation.

### Why-Provenance (`provenance.mbt`)

| `ProofNode` Variant | Purpose |
| :--- | :--- |
| `EdbFact` | Ground input fact with `(rel_id, key, val?, epoch)`. |
| `RuleDerivation` | Single rule firing linking `premises`, `negations`, and `AggProofSummary` list. |
| `LatticeJoin` | Merge of `prev_id` and `contrib_id`; flattened across both spines on JSON export. |
| `Widened` | Records widening transition (`prev_id`, `trigger_id`, `prev_val`, `trigger_val`, `joined_val`, `widened_val`, `upgrades_count`, `threshold_k`). |
| `Narrowed` | Records descending narrowing refinement (`prior_id`, `rhs_id`, `prior_val`, `rhs_val`, `narrowed_val`, `step`). |
| `NegatedAbsence` | Records stratified negation witness (`AbsentInStratum \| BottomValue \| ValueMismatch`). |

`export_proof_dag_json` uses iterative stacks (Wasm32 stack-safe) and dual `SparseIntSet`s (`O(|SubDAG|)` time & memory instead of `O(|ProofArena|)`), flattens nested `LatticeJoin` chains for the same `(rel_id, key)` across BOTH `prev_id` and `contrib_id` spines, and re-indexes reachable nodes deterministically (`0 <= local_child < local_parent`) into `{ version: 1, root, nodes }`. `NegatedAbsence.key_pattern` stores an unboxed `FixedArray[ValId]` using `val_bottom` as the wildcard `_` sentinel.

## 3. Hard Invariants & Subtle Pitfalls

### Fail-Closed `aborted` Lock & `ValTable::rollback_to` Discipline

| State | Permitted Entrypoints | Blocked With `EngineAborted` (`E018`) |
| :--- | :--- | :--- |
| `aborted == true` | `is_aborted`, `needs_run`, `stats`, `explain_plan`, `retract`, `retract_key`, `retract_key_json`, `retract_key_json_str`, `clear_derived`, `reset` | `run`, `count_rows`, `contains_key`, `query_key`, `query_key_row`, `query`, `query_rows`, `query_typed_rows`, `query_json`, `query_typed`, `explain`, `explain_json*`, `fork`, `compact_values`, `load_program`, `add_fact`, `add_facts`, `load_json_*`, `register_*` |

`ValTable::rollback_to` is invoked in two strictly scoped patterns:
1. **Transactional load `errdefer` rollback** (0 rows/schemas mutated; `aborted` stays `false`): `load_program` (`ingest.mbt`), `add_fact` / `add_facts` (`ingest.mbt`), `load_json_rows` (`json_rows.mbt`), `load_json_doc` (`json_rows.mbt`), `load_json_shred` (`json_shred.mbt`).
2. **Aborted-run recovery**: `Engine::clear_derived()` (`engine.mbt`) calls `compact_proofs(None)` FIRST (discarding derived proofs), then calls `self.vt.rollback_to(self.pre_run_snap)` ONLY when `self.aborted == true`. Normal `clear_derived()` keeps `ValTable` monotonic so escaped `RowView` snapshots stay valid; callers reclaim monotonic `ValTable` pools explicitly via `Engine::compact_values()`.

### `ProofArena`, `Engine::fork()`, JSON & ABI Invariants

- **Reserve-before-read & node-bounded GC (`provenance.mbt`, `engine.mbt`, `exec.mbt`, `ingest.mbt`, `narrow.mbt`)**:
  - Callers MUST call `Engine::ensure_proof_capacity(need, extra_staged)` **before** reading any `Table.proofs` or `StagedTable.proofs` ID, then allocate with infallible `ProofArena::alloc_unchecked` (which bumps monotonic `ProofArena.total_allocated`).
  - `run_stratum`, `clear_and_reseed_stratum`, and live EDB/program ingestion (`ingest.mbt`) track per-stratum `StratumState.proof_alloc_bound` and fold invalidated node upper bounds into saturating `ProofArena.dead_hint` on recomputation or rule-addition table clear (preserved across schema-only `load_program`, reset in `clear_derived()`/`reset()`, cloned in `Engine::fork()`). Post-run compaction triggers only for small arenas (`len <= 4096`), `any_narrowing_ran`, or `len >= next_gc_at && dead_hint > len / 2` (NOT unconditionally on `any_recomputed`).
  - `compact_proof_arena` uses a single `remap` array, skips the untouched live prefix `[0 ..< first_dead)` (`dst <= old` and `child < parent` guarantee identity), remaps live `Table.proofs` and `extra_staged`, resets `dead_hint = 0`, and sets `next_gc_at = max(PROOF_GC_MIN_THRESHOLD, 2 * live_count)` (`PROOF_GC_MIN_THRESHOLD = 65_536`).
  - In `narrow.mbt`, all four non-update branches call `mark_staged_dead_proof` so dead `rhs` subgraphs never pin roots.
- **`Engine::fork()` deep-clone scope (`engine.mbt`)**:
  - Raises `EngineAborted` if `self.aborted`. Deep-clones `vt`, `idx_budget`, `custom_lattices`, `custom_fns`, `schemas` (and each `key_cols`), `name_to_id`, `rules`, `rule_sources`, every `Table` (all `PagedU32`/`PagedI32` pages, `zone_maps`, `pk_slots`, `delta_tids`, `edb`, `indexes`), `strata` (including `proof_alloc_bound` and `agg_caches`), `stratum_has_widen`, and `proofs` (including `total_allocated`); shares immutable `config` and `compiled` (which `compact_values()` deep-clones before remapping so sibling forks never alias), copies `join_budget` and the 7 scalar counters (`global_epoch`, `total_facts`, `next_json_node_id`, `last_iterations`, `last_widening`, `last_narrowing`, `last_strata_evaluated`), sets `aborted = false`, and captures a fresh `pre_run_snap = vt.snapshot()`.
- **Strict RFC 8259 JSON, lone surrogates & `ShredExpr::Coalesce` (`json_codec.mbt`, `json_shred.mbt`)**:
  - String loaders (`load_json_str_*`, `explain_json_str`, `retract_key_json_str`) parse via `parse_json_strict` (`@json.parse(..., preserve_number_repr=true)`). `parse_rfc8259_exact_i64` decodes exact 64-bit integers beyond `±(2^53 - 1)`; pre-parsed `Number(d, repr=None)` outside `±(2^53 - 1)` raises `JsonPrecisionError` (`E014`).
  - `safe_json_string` / `sanitize_json_str` replaces unpaired UTF-16 surrogates with `U+FFFD` on export (zero-alloc fast path when clean).
  - `ShredSpec` static caps: `MAX_SHRED_EXPR_DEPTH = 64`, `MAX_SHRED_EXPR_NODES = 4096`, `MAX_SHRED_RULE_DEPTH = 64`, `MAX_SHRED_RULE_NODES = 4096`, `MAX_SHRED_SPEC_EXPR_NODES = 65_536`, plus runtime `shred_step_limit`.
  - `ShredExpr::Coalesce` evaluates iteratively via `ShredEvalResult`: `Found(BoundVal)` returns immediately; `BranchMiss` (missing/null field) tries the next candidate; `SkipRule` (`cur == Null` under `Field`/`Path` with `optional=true`) aborts enclosing `Coalesce` so defaults are never fabricated over a null parent. Type/precision errors always raise even when `optional=true`.
- **Public ABI (`datalog/pkg.generated.mbti`, `extends.mbt`)**:
  - 6 enums are `#non_exhaustive`: `AggOp`, `ColType`, `ErrorKind`, `LatticeKind`, `ShredExpr`, `ShredStep`. `Value` and `JsonIntEncoding` remain exhaustive.

## 4. Cross-Module Coupling

- `engine.mbt` <-> `provenance.mbt` is the second whitelisted cycle in `AllowedFileCycle` (`tools/ci_audit/audit.mbt`).
- `narrow.mbt` (rank 9) is strictly called one-way by `exec.mbt` (rank 9) and must NEVER call back into `exec.mbt`.
- `explain_json`, `explain_json_str`, `retract_key_json`, and `retract_key_json_str` must remain strictly read-only on `ValTable` (zero pool interning / zero budget charge; verified in `datalog/stage7b_wbtest.mbt`).

## 5. Targeted Verification Commands

```bash
moon test test/engine_test.mbt --target wasm-gc
moon test test/stage5_test.mbt --target wasm-gc
moon test datalog/stage5_wbtest.mbt --target wasm-gc
moon test datalog/stage7b_wbtest.mbt --target wasm-gc
moon test datalog/stage9_wbtest.mbt --target wasm-gc
moon test datalog/stage10_wbtest.mbt --target wasm-gc
```
