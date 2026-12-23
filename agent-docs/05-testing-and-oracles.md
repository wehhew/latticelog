# Handbook 05: Testing Strategy, Whitebox Oracles & Differential Verification

## 1. Scope & Owned Files

Covers blackbox public-API suites (`test/`), internal whitebox & clean-room oracle suites (`datalog/*_wbtest.mbt`), Python verification suites (`tests/`), and external differential/mutation harnesses (`scripts/`).

| Directory / File | Responsibility |
| :--- | :--- |
| `test/lattice_test.mbt` | Standalone `wehhew/latticelog/lattice` algebraic law and `Interval` tests. |
| `test/frontend_test.mbt` | Blackbox parser, type-unification, stratification (`E003`), and `E006` diagnostic tests. |
| `test/engine_test.mbt` | Core public-API `Engine` lifecycle, `add_fact`, `retract`, `RowView`/`FromRow`, and custom lattice tests. |
| `test/stage5_test.mbt` | Blackbox why-provenance `explain()` and JSON bridge (`load_json_*`, `query_json`, `query_typed`, `ShredSpec`) tests. |
| `test/stage7b_test.mbt` | Ergonomics API (`version()`, `Show for Value`, `validate_program_with`, `explain_json*`, `retract_key_json*`, `fork()`). |
| `test/stage8_test.mbt` | End-to-end Stage 8 optimizer (`DedupCut`, `ProbeIntersectMin`, Zone Map) and provenance-parity tests. |
| `test/stage9_test.mbt` | Interval built-ins (`iv_meet`/`iv_join`/`iv_le`/`iv_ge`/`iv_lt`/`iv_gt`), `widen_thresholds`, `narrow_iterations`, `Narrowed` proofs. |
| `test/stage10_test.mbt` | `#non_exhaustive` vs exhaustive `Value`/`JsonIntEncoding`, `is_subset` laws, `to_str`, `ShredExpr::Coalesce`, string builtins. |
| `test/scenarios_test.mbt` | Canonical industrial scenarios (`T01`–`T15`) serving as regression tests and cookbook examples. |
| `test/hardening_test.mbt` | Public-API Popperian falsification hardening regressions across all 4 targets. |
| `test/state_machine_fuzz_test.mbt` | Deterministic multi-feature 4-target randomized blackbox state-machine fuzzer. |
| `test/v030_prep_test.mbt` | Incremental `retract` / `retract_key` / `SetUnion` semantic oracle suite (with provenance verification). |
| `test/bench_test.mbt`, `test/v030_prep_bench_test.mbt` | Blackbox microbenchmarks (`moon bench --release`). |
| `datalog/oracle_wbtest.mbt` | Clean-room Naive Jacobi `RefOracle` (zero shared engine runtime). |
| `datalog/oracle_groundtruth_wbtest.mbt` | Floyd-Warshall + golden datasets calibrating `RefOracle` (mirrored in `tests/test_oracle_sqlite.py`). |
| `datalog/oracle_vbc_wbtest.mbt` | Valid-by-Construction (VbC) randomized program generator, fixpoint self-check, `queryFuzz` metamorphic rewriter. |
| `datalog/engine_oracle_wbtest.mbt` | `Engine` vs `RefOracle` VbC differential, adversarial error parity, 6 Wasm32 budget & leak gates. |
| `datalog/value_wbtest.mbt`, `datalog/hardening_wbtest.mbt`, `datalog/bench_wbtest.mbt` | `ValId`/`ValTable` & `rollback_to` tests, internal hardening regressions, `Engine` vs `RefOracle` benchmark. |
| `datalog/stage5_wbtest.mbt`, `datalog/stage7b_wbtest.mbt`, `datalog/stage8_wbtest.mbt`, `datalog/stage9_wbtest.mbt`, `datalog/stage10_wbtest.mbt` | Internal whitebox invariant suites: reserve-before-read GC, `fork()` zero-aliasing, `PlanOp` optimizer, narrowing parity, Stage 10 P0s. |
| `tests/test_oracle_sqlite.py` | Heterogeneous SQLite recursive-CTE ground-truth calibration mirroring `oracle_groundtruth_wbtest.mbt`. |
| `tests/test_lattice_diff.py`, `tests/test_souffle_diff.py`, `tests/test_verify_mutations.py` | Offline pure-Python unit tests for differential and mutation scripts. |
| `tests/test_ci_self_audit.py`, `tests/test_prepare_docs_site.py`, `tests/test_vscode_grammar.py`, `tests/test_agent_docs.py`, `tests/test_cursor_grok_runner.py` | Unit and drift-guard tests for CI self-audit, MkDocs staging, VS Code grammar, agent docs, and runner script. |

## 2. Core Testing Architecture & Multi-Layer Verification Stack

Testing is layered across independent implementations so shared-code bugs cannot mask each other:

| Layer | Location | Independence / What It Proves |
| :--- | :--- | :--- |
| **Blackbox Public API** | `test/*_test.mbt` | Imports only public `.mbti` across `wasm-gc`, `wasm`, `js`, `native`. |
| **Clean-Room `RefOracle`** | `datalog/oracle_wbtest.mbt` | Naive Jacobi evaluator using only `ProgramAst`, public `Value`, `@lattice.*`, `@bigint.BigInt`; zero shared engine runtime. |
| **Ground-Truth Calibration** | `datalog/oracle_groundtruth_wbtest.mbt` + `tests/test_oracle_sqlite.py` | Independent Floyd-Warshall and Python `sqlite3` recursive CTEs calibrating `RefOracle`. |
| **VbC & State-Machine Fuzzing** | `datalog/oracle_vbc_wbtest.mbt`, `datalog/engine_oracle_wbtest.mbt`, `test/state_machine_fuzz_test.mbt` | Randomized programs + multi-step hot-load/retract/`fork()`/aborted-recovery sequences asserting provenance parity, fresh equivalence, and `run()` idempotence. |
| **External Diff Oracles** | `scripts/lattice_diff.py`, `scripts/souffle_diff.py` | Pure-Python arbitrary-precision lattice + Proof DAG math verifier (`tools/souffle_diff` via `run_latticelog_eval.mjs`) and 64-bit Souffle cross-engine harness. |
| **Directed Mutation Gate** | `scripts/verify_mutations.py` | Curated catalog of non-equivalent semantic mutants in isolated `--target-dir` verifying tests genuinely kill regressions. |

### Independent JSON Proof DAG Verification (`scripts/lattice_diff.py`)

`scripts/lattice_diff.py` independently verifies every exported `explain()` DAG without sharing MoonBit code: topological ordering (`0 <= child < parent`), `EdbFact` membership, recomputed `LatticeJoin` merges, `Widened` extensiveness, `Narrowed` sandwich law (`rhs <= narrowed <= prior`), and `NegatedAbsence` 3-state consistency.

## 3. Hard Invariants & Subtle Pitfalls

- **Choosing blackbox (`test/`) vs whitebox (`datalog/*_wbtest.mbt`)**:
  - Default to **`test/*_test.mbt`** for every user-visible feature, bug fix, or public API contract.
  - Use **`datalog/*_wbtest.mbt`** ONLY when asserting `priv` internals (`ValTable::rollback_to`, `Table` pages/Zone Maps, `PlanOp::DedupCut`/`ProbeIntersectMin`, `ProofArena` compaction, `Engine::fork()` physical zero-aliasing, or `RefOracle` differentials).
  - **NEVER** place inline `test { ... }` blocks inside production `datalog/*.mbt` files.
- **`RefOracle` clean-room contract**:
  - NEVER import or call `ValTable`, `arith.mbt`, `eval.mbt`, or `plan.mbt` helpers from `oracle_wbtest.mbt`; sharing runtime helpers invalidates differential independence.
- **No test-only core deps in production**:
  - `datalog/moon.pkg` confines `core/bench`, `core/bigint`, `core/quickcheck/splitmix`, and `wehhew/latticelog/lattice` to `for "wbtest"`. Moving any of them into the main `import` fails `ForbiddenProdDep`.
- **4-target determinism**:
  - Never depend on platform-specific float formatting or `Map` iteration order in tests; assert against canonical `query` / `query_json` outputs.
- **Clean worktree for mutation verification**:
  - `scripts/verify_mutations.py` refuses to run on a dirty worktree, wipes `<target>/debug/test` before every mutant, runs an unmutated baseline first (preventing false 100% kills on a broken `HEAD`), and restores exact bytes on exit or signal.

## 4. Cross-Module Coupling

- Adding a DSL builtin requires updating `datalog/oracle_wbtest.mbt` alongside `datalog/builtins.mbt` and `datalog/eval.mbt`.
- Changing JSON `explain()` output or `Value` encoding requires updating `tools/souffle_diff/eval.mbt` and `scripts/lattice_diff.py`.
- Modifying ground-truth datasets in `datalog/oracle_groundtruth_wbtest.mbt` must preserve parity with `tests/test_oracle_sqlite.py`.

## 5. Targeted Verification Commands

```bash
# Full 4-target MoonBit test matrix
moon test --target wasm-gc && moon test --target wasm && moon test --target js && moon test --target native

# All Python unit & heterogeneous SQLite ground-truth tests
python3 -m unittest discover -s tests -p "test_*.py" -v

# Pure-Python heterogeneous Lattice & Proof DAG differential oracle
moon -C tools/souffle_diff build --target js
python3 scripts/lattice_diff.py --seed 42 --rounds 200

# Directed semantic mutation suite (clean worktree) & benchmarks
python3 scripts/verify_mutations.py --target wasm-gc
moon bench --release --target native test/bench_test.mbt
```
