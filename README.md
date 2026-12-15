# latticelog

**English** | [简体中文](README.zh-CN.md)

> A modern **Lattice Datalog** engine in pure **MoonBit 1.0** — zero external dependencies, 4-target deterministic (`wasm-gc` / `wasm` / `js` / `native`), featuring Flix/Ascent-style lifted lattices, domain-indexed E006 monotonicity stratification, why-provenance DAGs, and zero-JSON `RowView` + JSON fact integration.

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![MoonBit 1.0](https://img.shields.io/badge/Toolchain-MoonBit_1.0_(moonc_v1.0.0--rc1+)-7B61FF)](https://www.moonbitlang.com/)
[![Targets](https://img.shields.io/badge/Targets-wasm--gc_%7C_wasm_%7C_js_%7C_native-0EA5E9)](#verification)

---

## Current Status

| Stage | Scope | Status |
| :--- | :--- | :---: |
| **Stage 1 (`datalog/lattice`)** | `Lattice` / `BoundedLattice` / `WideningLattice` traits, 9 uniformly lifted lattices (`MinInt`, `MaxInt`, `MinFloat`, `MaxFloat`, `BoolOr`, `BoolAnd`, `Flat[T]`, `Interval` with saturating arithmetic & Cousot widening, `ValSet[T]`), algebraic law verifier, 300U QuickCheck, `laws.mbtp` formal pilot (`proof-enabled`) | **Done** |
| **Stage 2 (Runtime Substrate)** | Canonical 32-bit `ValId` (29-bit inline signed ints), hash-consed `ValTable` with CSR `Set` & parallel `Interval` pools, fixed-seed deterministic `UInt32` hash mixer, 4-target checked `Int64`/`Double` arithmetic, structured `DatalogError` diagnostics | **Done** |
| **Stage 3 + 3.5 (DSL Frontend & E006 Checker)** | Zero-copy lexer & depth-guarded parser (`rel`/`lat`, `;` separation, 0-arity/0-key, `not`, `let` DAG, `agg`, `set[...]`), order-independent two-pass `ExprType` unification, domain-indexed `ValTone` two-pass E006 monotonicity stratification | **Done** |
| **Stage 3.5+ (Clean-Room Oracle Suite)** | Zero-sharing Naive Jacobi `RefOracle`, textbook & SQLite CTE ground-truth calibration (incl. mutual SCC & non-associative Float sum), 100U VbC + `queryFuzz` metamorphic suite, 8 golden semantic snapshots | **Done** |
| **Stage 4 (Execution Kernel)** | Epoch-tagged `RelTable`/`LatTable` semi-naive fixpoint, `FlatHashIndex` (Option B-ZeroGroup), Unified Round 1 widening, incremental `add_fact` & honest stratum `retract`, 100U `RefOracle` differential gate | Next |
| **Stage 5 (Provenance, `RowView`, & JSON Bridge)** | Append-only `ProofNodeId` arena with subsumption replacement & Mark-and-Compact GC, `RowView`/`FromRow`, `ShredSpec` + `load_json_doc` | Planned |
| **Stage 6 (Verification Moat & Benchmarks)** | T01–T15 canonical suite, `queryFuzz` metamorphic tests, B1–B5 `moon bench` | Planned |

---

## Workspace Layout

```text
.
├── moon.work                       # Multi-module MoonBit workspace (`./datalog`, `./test`)
├── datalog/                        # `wehhew/latticelog` pure publishable module
│   ├── moon.mod                    # Zero third-party deps (moonbitlang/core only)
│   ├── lattice/                    # Pure `wehhew/latticelog/lattice` subpackage (0 test files)
│   │   ├── trait.mbt               # Lattice, BoundedLattice, WideningLattice
│   │   ├── builtins.mbt            # 9 lifted lattices + UInt64 saturating Interval ops
│   │   ├── laws.mbt                # Algebraic semilattice & widening law checkers
│   │   └── laws.mbtp               # Non-blocking `moon prove` lemma pilot
│   ├── error.mbt                   # Read-only `DatalogError`, `Span`, caret diagnostics
│   ├── arith.mbt                   # Fixed-seed hash mixer & checked 4-target arithmetic
│   ├── value.mbt                   # 32-bit `ValId` + hash-consed `ValTable`
│   ├── ast.mbt / lexer.mbt / parser.mbt
│   ├── check.mbt                   # Order-independent type checker + two-pass E006
│   ├── lib.mbt / extends.mbt       # Public entrypoints & explicit trait promotions
│   ├── value_wbtest.mbt            # Whitebox (`priv`) ValTable & CheckedProgram tests
│   └── oracle*_wbtest.mbt          # Clean-room RefOracle, ground truth, VbC/queryFuzz, & goldens
├── test/                           # Dedicated MoonBit blackbox & regression suite (`wehhew/latticelog_test`)
│   ├── lattice_test.mbt            # 300U QuickCheck law & monotonicity tests
│   └── frontend_test.mbt           # Blackbox frontend & E006 regression tests
├── tests/                          # Python unit tests (SQLite recursive CTE oracle & CI runner)
├── scripts/check_repo_hygiene.py   # UTF-8/LF, artifact, and secret/path leak gate
└── .github/workflows/ci.yml        # Linux & Windows 4-target CI + hygiene + manual prove pilot
```

---

## Verification

```bash
# Strict check on datalog/lattice (proof-enabled + 0 warnings)
moon check --package-path datalog/lattice --deny-warn

# 4-target workspace test suite (datalog whitebox + test/ blackbox & regressions)
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native

# Python oracle & CI tests + repository hygiene gate
python -m unittest tests/test_oracle_sqlite.py tests/test_cursor_grok_runner.py -v
python scripts/check_repo_hygiene.py
```

---

## License

Licensed under the **Apache License 2.0** (see [`LICENSE`](LICENSE)).
