# Changelog

All notable changes to `wehhew/latticelog` are documented in this file.
This project adheres to [Semantic Versioning](https://semver.org/) within the `0.x` pre-1.0 cycle: minor releases (`0.x.0`) may introduce documented breaking changes, while patch releases (`0.x.y`) stay strictly backward-compatible.

---

## [0.3.0] - 2027-01-01

> **100% API Backward-Compatible Minor Release** — **0 removed public symbols** relative to `v0.2.2` (`479260e`):
> - **`wehhew/latticelog` (`datalog/pkg.generated.mbti`)**: **`+19` additive `pub fn`s** (`96` → `115`: `validate_program_diagnostics`, `DatalogError::resource_limit_i64`, `DiagnosticReport::equal`, `RelDeclSpan::equal`, `Engine::{add_facts, compact_values, contains_key, count_rows, needs_run, query_key, query_key_row}`, `EngineConfig::{max_join_steps, with_max_join_steps}`, `RowView::{col_name, col_names, get_custom, get_interval, get_set}`, `RunStats::join_steps`) plus **`2` new `pub(all)` structs** (`DiagnosticReport`, `RelDeclSpan`); net `+21` lines (`286` → `307`, including MoonBit 1.0 `rc3` opaque-struct `.mbti` notation `pub struct X { // private fields }` → `type X`).
> - **`wehhew/latticelog/lattice` (`datalog/lattice/pkg.generated.mbti`)**: **0 public functions or types added or removed** (relative to `v0.2.2`, only the MoonBit 1.0 `rc3` abstract-type `.mbti` notation update `pub struct ValSet[T] { // private fields }` → `type ValSet[T]` from `#67` / `2b459e5`, with the public method set unchanged).
> - Delivers major kernel performance, security/scale hardening, formal Z3 verification, universal zero-import linear Wasm, SARIF 2.1.0, standalone CLI, and an in-process LSP + VS Code extension.

### Kernel Performance, Safety, Diagnostics & Formal Proofs (`datalog/`)

- **Eval hot-path unboxing & compiled builtins (`#86`, PR `#116`)**: eliminated boxed `EvalOutcome` allocations on hot paths, added zero-allocation scalar/interval `ValId` accessors, compiled built-ins into `BuiltinOp` enum dispatch, and added `TAG_INLINE_INT` fast paths (**9.88×** native / **20.49×** wasm on `BK3`).
- **Sound optimizer pushdown & provenance-safe `DedupCut` (`#87`, PR `#120`)**: added type-aware `Filter` pushdown, unlocked all 5 `DedupCut` gates when `enable_provenance=true` (**35.2×–49.4×** on `BK2d`), and added L1 `EvalLet` alias pushdown.
- **Provenance, storage & `SetUnion` acceleration (`#88`, PR `#124`)**: dual `SparseIntSet` Proof DAG export, node-bounded `ProofArena` Mark-and-Compact GC, `EdbStore` Knuth-R open addressing (**42.4×–103.9×** on `BK_edb_retract`), and lazy-alloc `SetUnion` (**6.87×–15.76×** on `BK6a`).
- **Wasm binary slimming (`#89`, PR `#125`)**: eliminated 180 private tuple monomorphizations and flattened nested array/CSR cold paths (`probe_with_typed:wasm-gc` **`474.8 KB` raw / `182.4 KB` gz9** on Linux `zlib 1.3.1` after all `v0.3.0` features, well under the `200 KB` CI budget).
- **Exact BFS cycle witnesses & contextual diagnostics (`#94`, PR `#126`)**: shortest-path BFS cycle witnesses for `E003`/`E006`, contextual `E006` / syntax hints, and removed stale `"v0.1"` strings.
- **CPU DoS guard, `Engine::compact_values()`, & epoch overflow protection (`#96`, PR `#127`)**: additive `EngineConfig::with_max_join_steps` / `RunStats::join_steps()` covering every join, scan, ZoneMap-page, negation, and aggregate loop; fork-safe failure-atomic `Engine::compact_values()` reclaiming `ValTable` pools with deep-cloned `CompiledProgram` and `ProofArena`/`EdbStore` remapping; pre-commit epoch headroom & quiescent epoch rank-compression.
- **O(1) point lookups & atomic batch ingest (`#97`, PR `#128`)**: added `query_key`, `query_key_row`, `contains_key`, `count_rows`, strictly atomic `add_facts`, `needs_run`, `RowView` typed/column getters (`col_name`, `col_names`, `get_set`, `get_interval`, `get_custom`), and empty-name `E004` parity.
- **Blocking Linux `moon prove` Z3 CI (`#106`, PR `#129`)**: promoted `moon -C datalog prove lattice` to a permanent blocking `ubuntu-latest` + `z3` CI job proving **41** non-trivial SMT lemmas (`47` Z3 goals) across `MinInt`, `MaxInt`, `BoolOr`, `BoolAnd`, and `Flat[Int64]` with `0` `.mbti` diff (`Interval` SMT proofs remain deferred pending upstream `moonc-prove` `Error [4207]` fix on labeled enum constructors).
- **`@rule("id")` annotations & multi-diagnostic validation (`#102`, PR `#130`)**: added `@rule("id")` populating `ProofNode::RuleDerivation.rule_name`, plus deterministic span-sorted `validate_program_diagnostics` returning `DiagnosticReport` and `RelDeclSpan` (`decl_spans`).

### Cross-Ecosystem Distribution, Tooling & Demos (`bindings/`, `tools/`, `playground/`, `editors/`, `examples/`)

- **`@latticelog/core@0.3.0` (`#90`, `#92`, `#98`, `#100`, PR `#111`, `#113`, `#131`, `#132`, `#134`)**:
  - Strict-CSP precompiled Wasm loading, `structuredClone`-safe `DatalogError` / `DatalogValue`, `createWasmEngine` & schema caching, `queryJsonRaw`, `validateProgramWith`, and 23-opcode `validateProgramDiagnostics` across all 3 runtimes.
  - Canonical `ShredSpec v1` cross-repo JSON schema aligned with `wehhew/latticelog-mcp`.
  - Zero-dependency OASIS SARIF 2.1.0 exporter (`@latticelog/core/sarif`) with bounded Proof DAG `codeFlows`, plus `scripts/ci_self_audit.py --sarif` and SARIF CLI templates (`01`, `04`).
  - Universal zero-import linear Wasm ABI (`bindings/wasm-universal/`, `@latticelog/core/wasm-linear`, `wit/latticelog.wit`, **`imports: []`**, `~224.7 KB` gz9 across all 23 opcodes) unlocking Cloudflare Workers, Safari, Node 20/22, Bun, Python, and Go.
- **Standalone `latticelog` CLI & TypeScript codegen (`#91`, `#99`, PR `#112`, `#133`)**: zero-third-party-dep `tools/cli/` (`check`, `eval`, `test`, `explain`, `gen`, `serve-jsonl`) with 4-platform native release pipeline (`linux-x64`, `linux-arm64`, `darwin-arm64`, `win32-x64`), 113-keyword MoonBit escaping + live `moonc` CI (`verify_codegen.py`), and TypeScript binding generation.
- **Zero-dependency In-Process LSP & VS Code Extension (`#101`, PR `#134`)**: `tools/lsp/` (`@latticelog/lsp`) + `editors/vscode/` extension & deterministic `.vsix` packaging (`188.9 KB`, 0 `node_modules`) delivering live `E001–E019` diagnostics, UTF-16 spans, schema/builtin hover, completion, go-to-definition, and token-safe quick-fixes.
- **Playground v2 & Offline K8s YAML RBAC Web Demo (`#95`, PR `#115`, `#117`, `#119`)**: `#code=` URL sharing, Web Worker timeout/cancel isolation, standalone SVG & SARIF 2.1.0 export, OG/Twitter SEO cards, offline PWA, plus the standalone `yuxuan-fan/moonmark@0.36.3` + `wehhew/latticelog` K8s YAML RBAC auditor CLI & Carbon Graphite web workbench (`/k8s-audit/`).
- **Static analysis kit (`#93`, PR `#114`) & Bilingual docs (`#122`, `#123`)**: fixed `SanitizedSet` label-washing in `tools/analysis_kit`, expanded constant-prop/interval IR, added bilingual Glossary & Cheat Sheet (`docs/08`), and isolated `fork()` What-If cookbook recipes.

---

## [@latticelog/core 0.2.3] - 2026-12-26

> **Standalone JS/TS SDK Patch Release** — wraps unchanged MoonBit kernel **`wehhew/latticelog@0.2.2`** (**0 edits to `datalog/`**, **0-byte `.mbti` diff**).

### Fixed (`@latticelog/core` Proof DAG Schema & Formatter Alignment)

- **Aligned `ProofNode` & `ProofAggregate` TypeScript declarations (`bindings/js/src/types.ts`) with real kernel JSON output (`datalog/provenance.mbt`)**:
  - Removed phantom `.d.ts` fields that were never emitted at runtime (`LatticeJoin.result`, `Widened.{before, after}`, `Narrowed.{before, after}`). TypeScript consumers who previously typed against those dead properties should migrate to the real kernel JSON fields:
    - `LatticeJoin`: `value` (replaces phantom `result`).
    - `Widened`: `prev_value`, `trigger_value`, `joined_value`, `widened_value`, `upgrades_count`, `threshold_k` (replaces phantom `before` / `after`).
    - `Narrowed`: `prior_value`, `rhs_value`, `narrowed_value`, `step` (replaces phantom `before` / `after`).
  - Added optional kernel fields to `ProofAggregate` (`group_key?`, `matched_count?`) and `NegatedAbsence` (`val_pattern?`, `stratum?`, `epoch?`, `expected?`, `actual?`) so both live engine DAGs and hand-constructed test DAGs type-check cleanly.
- **Fixed `@latticelog/core/proof` formatters (`bindings/js/src/proof.ts`)**:
  - `formatProofNodeLine` (and `formatProofTree` / `summarizeProofDag`) now reads real kernel fields instead of rendering `null`:
    - `LatticeJoin`: `#<id> [LatticeJoin] <rel>(<key>; <value>)`
    - `Widened`: `#<id> [Widened] <rel>(<key>): <prev_value> -> <widened_value>`
    - `Narrowed`: `#<id> [Narrowed] <rel>(<key>): <prior_value> -> <narrowed_value>`
    - `NegatedAbsence`: includes `; <val_pattern>` when `val_pattern !== undefined` (`#<id> [NegatedAbsence] not <rel>(<key_pattern>; <val_pattern>)`), otherwise `#<id> [NegatedAbsence] not <rel>(<key_pattern>)`.
- **Decoupled `@latticelog/core` patch version from `wehhew/latticelog` kernel version**:
  - `VERSION` (`"0.2.3"`) now tracks the `@latticelog/core` npm package version while `version()` (`"0.2.2"`) continues reporting the underlying MoonBit core engine version (`scripts/check_version_sync.py` enforces 3-way equality across `bindings/js/package.json`, `bindings/js/src/index.ts`, and `scripts/build_npm_core.mjs` `EXPECTED_PACKAGE_VERSION` with `js_major == core_major`, `js_minor == core_minor`, `js_patch >= core_patch`).

---

## [0.2.2] - 2026-12-21

> **100% API Backward-Compatible Patch Release** — **0 API Breaking Changes** and **0-byte `.mbti` diff** across both `wehhew/latticelog` and `wehhew/latticelog/lattice`.

### License

- Reverted the repository license from `MITNC-1.0` (`LicenseRef-MITNC-1.0`) back to **`Apache-2.0`** (effective in `v0.2.2`; the previously published `v0.2.1` release remains under `MITNC-1.0`, and `v0.1.0`/`v0.2.0` remain under `Apache-2.0`). Restored `LICENSE` and `datalog/LICENSE` to Apache License 2.0, removed `editors/vscode/LICENSE`, updated all `moon.mod` manifests and `editors/vscode/package.json` to `Apache-2.0`, and synced bilingual documentation and tests.

---

## [0.2.1] - 2026-12-20

> **100% API Backward-Compatible Patch Release** — **0 API Breaking Changes** and **0-byte `.mbti` diff** across both `wehhew/latticelog` and `wehhew/latticelog/lattice`.

### License

- Relicensed from `Apache-2.0` to **MIT + NO CLAUDE License (`MITNC-1.0`, SPDX `LicenseRef-MITNC-1.0`)** per [`the-shop/mitnc`](https://github.com/the-shop/mitnc) (MIT-style permissive source-available terms for everyone except Anthropic, PBC; previously published `v0.1.0` and `v0.2.0` releases remain under `Apache-2.0`). Updated `LICENSE`, `datalog/LICENSE`, `editors/vscode/LICENSE`, all `moon.mod` manifests (`LicenseRef-MITNC-1.0`), `editors/vscode/package.json` (`SEE LICENSE IN LICENSE`), and bilingual documentation.

### Changed & Optimized (3-Wave Code & Wasm Binary Slimming, PR #44–#46)

- **Generic monomorphization & Wasm size reduction** (net **`-261`** production lines across 22 files in `datalog/*.mbt` vs `v0.2.0` `ad7c10b` (`22,554 -> 22,293`), and **`-319`** lines vs pre-slimming `ceafe28` (`22,612 -> 22,293`) after PR #41–#42 overview comments):
  - Converged production stdlib `Map[K, V]` instantiations from 20 down to **3** (`Map[String, Json]`, `Map[String, JsonIntEncoding]`, `Map[String, Int32]`) via compact open-addressed registries (`CustomLatticeRegistry`, `CustomFnRegistry`, `CheckEnv`, `ExprTypeEnv`, `ValToneEnv`).
  - Converged stdlib sorting from 6 instantiations down to **1** (`Array[Int32]::sort_by`) plus zero-allocation in-place unsigned `sort_valids_u32` / `sort_dedup_valids_inplace`, `sort_strings_lex`, lazily initialized `SetSortMemo`, and amortized doubling compaction in `str_split_set`.
  - Refactored `datalog/builtins.mbt` into a compact table-driven `BuiltinSig` dispatch (preserving `all_builtin_fn_names()` for VS Code grammar drift checks), deduplicated frontend/eval/JSON decoding & kernel storage helpers (`rebuild_*_slots`, `exec_intersect_ordered`, `alloc_join_proof_unchecked`, zero-temp-array `for_each_proof_child`), and removed stale `"json_bridge.mbt"` audit exemptions from `tools/ci_audit/audit.mbt`.
  - **Reproducible bare-engine Wasm size** (run `python3 scripts/measure_wasm_size.py`; `--release --strip`, `moonc v1.0.0-rc2+ca74ebe6d`, decimal KB where `1 KB = 1,000 B`, `Python gzip.compress(raw, compresslevel=9, mtime=0)`). **Raw `.wasm` byte counts are OS-independent and byte-exact** across Linux and Windows (compared against pre-slimming `ceafe28` under the same probe); exact `gzip` byte counts depend on the host `zlib` implementation (`Linux stock zlib 1.3.1` vs `Windows 1.3.1.zlib-ng`):
    - Full public API probe (`probe_with_typed`, incl. `query_typed` `Int32`/`Int64`):
      - `wasm-gc`: **473.9 KB raw** (`473,928 B`, **`-11.51%`** vs `535,550 B`) / **182.2 KB gzip** on Linux `zlib 1.3.1` (`182,165 B`, **`-8.06%`** vs `198,144 B`; Windows `1.3.1.zlib-ng`: **182.5 KB**, `182,518 B`, `-8.40%` vs `199,260 B`)
      - `wasm`: **555.4 KB raw** (`555,384 B`, **`-13.45%`** vs `641,681 B`) / **247.5 KB gzip** on Linux `zlib 1.3.1` (`247,455 B`, **`-8.31%`** vs `269,881 B`; Windows `1.3.1.zlib-ng`: **248.3 KB**, `248,314 B`, `-8.43%` vs `271,171 B`)
    - Without `Int64::from_json` (`probe_no_i64_fromjson`, `RowView`/`FromRow` path):
      - `wasm-gc`: **467.3 KB raw** (`467,255 B`, **`-11.52%`** vs `528,103 B`) / **178.7 KB gzip** on Linux `zlib 1.3.1` (`178,736 B`; Windows `1.3.1.zlib-ng`: **180.2 KB**, `180,240 B`)
      - `wasm`: **547.2 KB raw** (`547,236 B`, **`-13.62%`** vs `633,522 B`) / **243.9 KB gzip** on Linux `zlib 1.3.1` (`243,870 B`; Windows `1.3.1.zlib-ng`: **244.8 KB**, `244,798 B`)
  - Retains the full `B1–B7` release benchmark suite (`moon bench --release`) unchanged in scope.

### Fixed (Correctness & Determinism Hardening, PR #45 & PR #47)

- **`--target wasm` shallow linear-stack overflow at 255-deep nesting** (`datalog/parser.mbt`): replaced `Parser::parse_left_binop` and its 4 closure wrappers with a single closure-free Pratt precedence-climbing loop `parse_binop_h(min_prec)`, cutting per-nesting stack frames from ~16–17 down to ~4–5 while preserving precedence, associativity, non-associative comparison chains (`E001`), and `MAX_PARSE_DEPTH = 256` across all 4 targets (`set[...]`, `abs(...)`, `(...)`, 5-precedence climbing).
- **Deterministic unknown-key error reporting** (`datalog/json_codec.mbt`, `datalog/json_rows.mbt`): fixed 2 hash-order-dependent unknown-key scans in `load_json_rows(strict_keys=true)` and `query_json(col_encodings=...)` via lexicographically minimum unknown-key selection (`check_strict_json_keys`).
- **Pool rollback regression**: added 0-element `ValTable::rollback_to` coverage across all 6 hash-consing pools (`datalog/value_wbtest.mbt`).

### Verification & Tooling (Verification v2, PR #48 & PR #49)

- **Zero-shared pure-Python Lattice Oracle & full Proof DAG verifier** (`scripts/lattice_diff.py` + permanent CI job `lattice-diff`): arbitrary-precision independent reference solver covering all 9 built-in lattices, exact `INT64_MIN`/`INT64_MAX` outer-saturating arithmetic, `Int128Acc`-equivalent canceling `agg sum`, and mathematical back-calculation of all 6 `explain()` Proof DAG node kinds (`25` curated + `300` random programs, `4,258` rows, `419` Proof DAGs / `1,813` nodes, `0` mismatches per CI run).
- **4-target blackbox state-machine fuzzer** (`test/state_machine_fuzz_test.mbt`): permanent **180-step** randomized stateful fuzzing covering `add_fact`, `retract`, `fork()`, `clear_derived()`, `reset()`, genuine mixed-SCC narrowing, and hot `load_program` SCC merge verified via `explain_plan()`.
- **Directed mutation suite expanded to 20/20 `KILLED`** (`scripts/verify_mutations.py`): added `M16`–`M20` targeting `Interval` `0 * ±inf`, Pratt `+`/`*` precedence, `set_tree_nodes` DAG cap, `check_strict_json_keys` lex-min ordering, and `ZoneMap` page skip guard.
- **Reproducible Wasm size probe & CI cross-verification**: added `scripts/measure_wasm_size.py` for zero-mutation byte-exact Wasm measurement; verified across Linux (`verify-linux`) and Windows (`verify-windows`) 4-target CI (`183/183 × 4`), `self-audit-dogfood` (`blocking=0`), `lattice-diff` (`325` programs / `0` mismatches), and 64-bit Soufflé 2.5 `souffle-diff` (**`110` programs (`10` curated + `100` random) / `2,013` rows / `0` mismatches** per PR CI; scheduled and `workflow_dispatch` runs support `--rounds 500`).

---

## [0.2.0] - 2026-12-18

### Breaking Changes

- **`#non_exhaustive` on 5 evolving public enums** (`datalog/pkg.generated.mbti`):
  - `AggOp`, `ColType`, `LatticeKind`, `ShredStep`, and `ShredExpr` are now marked `#non_exhaustive` (matching `ErrorKind`), so external `match` expressions must include a wildcard `_ => ...` arm.
  - **`Value` (9 variants) and `JsonIntEncoding` remain exhaustive** by design so downstream pattern matching on runtime values stays ergonomic and compiler-checked.

### Added

- **Lightweight Query Optimizer (Stage 8, Closes #21)**:
  - `PlanOp::DedupCut`: compile-time backward live-variable analysis with flat open-addressed generation-stamped deduplication before fan-out probes (guarded by three strict soundness invariants: no lattice-head variable influence, no `agg` subtree, zero runtime-error subtree; disabled when `enable_provenance=true` to preserve exact dual-path parity). Speeds up skewed Hub Andersen pointer analysis (`B2b`) by **4.8×–7.8×** across all 4 targets (`wasm-gc`: `42.92 ms -> 7.35 ms`; `native`: `85.64 ms -> 10.97 ms`).
  - `PlanOp::ProbeIntersectMin`: dynamic short-bucket intersection on 2-way joins sharing a single unbound variable, backed by $O(1)$ per-bucket `bucket_counts` on `FlatHashIndex` with strict dual `EpochWindow` verification.
  - **Page-level Min/Max Zone Maps**: per-page `(min, max, valid)` summaries over the existing 1024-slot paged SoA columns (`Int`/`Float`) to skip entire non-overlapping pages during `ScanFull` range predicates (`<`, `<=`, `>`, `>=`).
  - **`pk_slots` 25% shrink hysteresis** (`Table::remove_tid`): halves capacity only when `len <= cap / 4` (retaining full clear when `len == 0`), eliminating shrink/rehash thrashing at the 50% boundary (`S1b`: **11.9×** faster).
- **Threshold Widening, Bounded Narrowing & Interval Refinement (Stage 9, Closes #22)**:
  - `datalog/lattice`: added `WideningLattice::narrow` (with default identity implementation), `Interval::{meet, narrow, widen_with_thresholds, narrow_with_thresholds, le, ge, lt, gt}`, and law verifiers `check_narrowing_laws`, `check_narrow_fn_laws`, `check_meet_laws`, `check_threshold_widening_laws` (preserving frozen `LawViolation` with dedicated violation enums).
  - `EngineConfig::new` / getters: added `widen_thresholds : ArrayView[Int64]` and `narrow_iterations : Int32` (default `0`), plus `RunStats::narrowing_applied()`.
  - `LatticeOps::new`: added optional `narrow?` callback with runtime soundness checks (`rhs <= narrowed <= old`).
  - **6 Interval DSL built-ins**: `iv_meet`, `iv_join` (same-SCC `Mono(Interval)`), and discrete constructors `iv_le`, `iv_ge`, `iv_lt` (`INT64_MIN -> Empty`), `iv_gt` (`INT64_MAX -> Empty`).
  - **6th Why-Provenance node (`Narrowed`)**: `explain()` records bounded narrowing refinements (`prior_node`, `rhs_node`, `prior_value`, `rhs_value`, `narrowed_value`, `step`) while preserving Tarski post-fixpoint soundness $T_P(I^*) \sqsubseteq I^*$.
- **DSL & API v2 Ergonomics (Stage 10, Closes #23)**:
  - **`ShredExpr::Coalesce(Array[ShredExpr])`**: iterative left-to-right fallback over missing fields and `null` (with `Found | BranchMiss | SkipRule` semantics — never fabricates defaults when `cur == null` under `Field`/`Path` and never swallows `TypeMismatch` or `JsonPrecisionError`).
  - **11 new DSL built-in functions (40 → 51 total)**: `is_subset(a, b)` (asymmetric E006 polarity: anti-monotone in `a`, `Mono(BoolOr)` in `b`), plus pure-ASCII string & conversion helpers `str_ends_with`, `str_lower`, `str_upper`, `str_trim`, `str_index_of`, `str_last_index_of`, `str_slice`, `str_split_set`, `to_str`, `parse_int` (strict `^[+-]?[0-9]+$`, invalid/overflow -> Kleene `Skip`).
  - **2 new stratified aggregates (4 → 6 total)**: `count_distinct(col)` and `collect_set(col)` (guarded by `MAX_SET_DEPTH = 64` and `max_arena_cells`).
- **64-bit Soufflé Differential CI, Mutation Runner & Editor Support (Stage 11, Closes #24)**:
  - Added isolated `tools/souffle_diff/` bridge + `scripts/souffle_diff.py` dual-text IR generator (bypassing `parser.mbt` sharing) and Linux CI job `souffle-diff` against 64-bit Soufflé 2.5 (verified with `3_000_000_000` and `9_007_199_254_740_993` 64-bit probes, 0 mismatches across 100 random + 10 curated programs).
  - Added isolated `--target-dir` mutation regression runner `scripts/verify_mutations.py` (15/15 `KILLED`) + manual `workflow_dispatch` CI workflow `.github/workflows/verify-mutations.yml`.
  - Added TextMate syntax highlighting bundle for `.dl` files under `editors/vscode/` with automated drift check against `datalog/builtins.mbt`.

### Fixed (Pre-Release Falsification Hardening, PR #36 & PR #37)

- **E006 `Flat<Any>` soundness**: blocked same-SCC `Mono(Flat(Any))` from entering numeric `flat_add`/`flat_sub`/`flat_mul` (`E006`); same-SCC numeric flat arithmetic requires `Flat<Int>` or `Flat<Float>`.
- **Exponential shared `Set` DAG protection**: added $O(1)$ `set_tree_nodes` tracking in `ValTable::intern_set` alongside materialization and JSON decode/encode expansion caps (`min(max_arena_cells, 262_144)`), preventing exponential blowup before rows ever reach `RowView::to_values()`.
- **Bounded narrowing precision & SCC safety**: fixed mixed-SCC narrowing so non-narrowable same-SCC relations are not spuriously re-evaluated, and prevented `eval_narrow_step` from regressing narrowed values.
- **JSON & UTF-16 safety**:
  - Replaced lone UTF-16 surrogates with `U+FFFD` via `safe_json_string` on all JSON exports (`query_json`, `query_typed`, `explain`), preventing `.stringify()` panics across all 4 targets.
  - Emitted explicit decimal/exponent `repr` (e.g. `1.0`) for `Value::Float` in JSON exports so integer-valued floats round-trip losslessly in `Any`/`Set` across both in-memory `Json` and `.stringify()` text paths.
  - Rejected pre-parsed `Json::number` (`repr=None`) integer values outside `±(2^53 - 1)` with `JsonPrecisionError` (`E014`) in `Any` columns and `load_json_doc`.
  - Enforced `optional=true` parent skip propagation to `children` in `ShredRule` (preventing phantom child rows) and added iterative rule/expression node caps (`4096`) in `validate_shred_spec`.
  - Fixed `to_str` live `max_string_bytes` budget check, `str_split_set(s, "")` lone-surrogate preservation, and `ZoneMap` float `-0.0`/boundary comparisons.

### Measured `v0.2.0` (`9b7b169`) Snapshot & Operational Notes

- **Bare-engine Wasm size (`--release --strip`, full public API probe)**:
  - `wasm-gc`: **514.6 KB raw / 190.8 KB gzip** (`514,642 B` / `190,771 B`)
  - `wasm`: **618.9 KB raw / 261.0 KB gzip** (`618,875 B` / `261,043 B`)
- **Key benchmarks (`moon bench --release`, `wasm-gc` / `js` / `wasm` / `native`)**:
  - `B2b` (Skewed Hub Andersen 500 objs): **7.35 ms** / **10.99 ms** / **16.60 ms** / **10.97 ms** (4.8×–7.8× faster than `v0.1.0`)
  - `B5-rowview` vs `B5-typed` (1,000 rows): **4.8×** / **7.4×** / **5.6×** / **4.2×** faster
  - `B7-widen / narrow / thresh-narrow` (50 vars): **181 µs / 244 µs / 304 µs** (`wasm-gc`)
- **Operational best practices**:
  1. Use **`Engine::fork()`** for transient What-If simulations; in long-lived streaming services that churn unique values across many `clear_derived()` cycles, periodically call **`Engine::reset()`** to reclaim monotonic `ValTable` pools.
  2. JSON exports replace lone UTF-16 surrogates with `U+FFFD`; use **`RowView::get_str`** or **`Engine::query`** when raw lossless lone surrogates are required.
  3. `E006` guarantees evaluation-order confluence over the **error-free value domain**; runtime errors such as `BoolOr` short-circuit `v || (1 / 0 == 0)` (`E010`) or `Min<Int>` `INT64_MAX + 1` (`E011`) remain intentionally fail-fast.

---

## [0.1.1] - 2026-12-16 *(merged to `main`, superseded by `0.2.0` on `mooncakes.io`)*

### Added

- `Show` implementation and `Value::to_string()` for `Value`.
- `validate_program_with(source, custom_lattices?, custom_fns?)` for static validation of programs referencing custom lattices/functions without runtime closures.
- Read-only JSON-keyed APIs with zero `ValTable` allocation: `Engine::explain_json`, `Engine::explain_json_str`, `Engine::retract_key_json`, `Engine::retract_key_json_str`.
- `Engine::fork()`: full deep-copy snapshot cloning all mutable `ValTable` pools, paged `Table` arrays, `EdbStore`, `FlatHashIndex`, `StratumState`, `ProofArena`, budgets, and registries (raises `E018 EngineAborted` when aborted).
- Repository Dogfooding CI gate `self-audit-dogfood` (`tools/ci_audit/` + `scripts/ci_self_audit.py`), using `wehhew/latticelog` itself to verify dependency purity, `.mbti` freeze, and module boundaries.

### Fixed

- Added cross-page shrinking to `Table::remove_tid` so deleted rows release pages and reclaim budget accurately.
- Removed duplicate `E006: E006:` prefix in non-monotone lattice diagnostics.
- Split monolithic source files cleanly into cohesive internal modules (`value_ops.mbt`, `row_view.mbt`, `builtins.mbt`, `check_types.mbt`, `e006.mbt`, `ingest.mbt`, `exec.mbt`, `json_codec.mbt`, `json_rows.mbt`, `json_shred.mbt`) with zero behavioral or `.mbti` changes.

---

## [0.1.0] - 2026-12-16

### Added

- Initial public release of `wehhew/latticelog` and standalone `wehhew/latticelog/lattice` on `mooncakes.io` (zero third-party dependencies; deterministic across `wasm-gc`, `wasm`, `js`, and `native`).
- 9 uniformly lifted standard lattices (`MinInt`, `MaxInt`, `MinFloat`, `MaxFloat`, `BoolOr`, `BoolAnd`, `Flat[T]`, `Interval` with `UInt64` saturating arithmetic & Cousot widening, `ValSet[T]`), custom `LatticeOps`, and algebraic law checkers.
- Runtime DSL compiler with `^~~~` caret diagnostics (`E001`–`E019`), two-pass order-independent type unification, domain-indexed `ValTone` `E006` monotonicity stratification, stratified `not`, acyclic `let`, stratified `agg` (`count`/`sum`/`min`/`max`), and 34 built-in functions.
- Columnar paged SoA `Table`, `FlatHashIndex`, `EpochWindow` semi-naive fixpoint engine, 128-bit exact `Int` sum, PK-ordered `Float` sum, `RowView`/`FromRow` zero-JSON typed reads, 6 Wasm32 hard budgets, and `aborted` transaction lock recovery.
- Opt-in Why-Provenance `ProofArena` with Mark-and-Compact GC and iterative flat JSON Proof DAG export (`explain()`), plus RFC 8259 exact `Int64` JSON bridge (`load_json[_str]_rows`, `query_json`, `query_typed`, `ShredSpec`, 4-table `load_json[_str]_doc`).
- Bilingual documentation site (English & 简体中文) deployed via GitHub Pages.
