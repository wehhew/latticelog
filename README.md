# latticelog

**English** | [简体中文](README.zh-CN.md)

> A pure **MoonBit 1.0** **Lattice Datalog** rule engine — zero third-party dependencies and identical results across `wasm-gc`, `wasm`, `js`, and `native`. Write declarative rules over graphs, policies, or JSON data; let the engine merge shortest paths, sets, and intervals automatically across cycles, catch unsafe recursive logic early (`E006`), and explain any result step-by-step with `explain()`.

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Docs](https://img.shields.io/badge/Docs-GitHub_Pages-2563EB)](https://wehhew.github.io/latticelog/)
[![MoonBit 1.0](https://img.shields.io/badge/Toolchain-MoonBit_1.0_(moonc_v1.0.0--rc1+)-7B61FF)](https://www.moonbitlang.com/)
[![Targets](https://img.shields.io/badge/Targets-wasm--gc_%7C_wasm_%7C_js_%7C_native-0EA5E9)](#verification)

See [`datalog/README.md`](datalog/README.md) for the `mooncakes.io` API reference, DSL quick reference, 10-lattice & 51-builtin tables, and [`datalog/lattice/README.md`](datalog/lattice/README.md) for using the standalone math lattices. Full Chinese guides live in [`docs/zh/`](docs/zh/01-getting-started.md) and on the [bilingual GitHub Pages site](https://wehhew.github.io/latticelog/).

## Documentation Map

| Guide | Topic | 中文版 |
| :--- | :--- | :--- |
| [01. Getting Started](docs/01-getting-started.md) | 10-minute mental model (`rel` vs `lat`, missing key = `Bottom`), first program, `validate_program` CI check | [01. 快速上手](docs/zh/01-getting-started.md) |
| [02. DSL & 10-Lattice Handbook](docs/02-dsl-and-lattices.md) | Choosing among 9 built-in merge rules, custom `LatticeOps` & law checking, `agg`, `let`, `Skip` rules | [02. 语法与格选型](docs/zh/02-dsl-and-lattices.md) |
| [03. E006 & Diagnostics](docs/03-e006-and-diagnostics.md) | `E001`–`E019` lookup table + 6 common `^~~~` error patterns and direct fixes | [03. E006 与排错](docs/zh/03-e006-and-diagnostics.md) |
| [04. Provenance, JSON & `FromRow`](docs/04-provenance-json-rowview.md) | Step-by-step `explain()` JSON graph, `ShredSpec`, 4-table `load_json_doc`, exact `Int64`, zero-JSON `RowView` | [04. 溯源与 JSON](docs/zh/04-provenance-json-rowview.md) |
| [05. Industrial Cookbook](docs/05-cookbook.md) | Complete recipes: Enterprise RBAC, CycloneDX SBOM CVE/license audit, microservice failover, SSA + loop bounds | [05. 实战范例](docs/zh/05-cookbook.md) |
| [06. Architecture & Budgets](docs/06-architecture-and-budgets.md) | Engine internals, tuning the 6 Wasm32 memory/loop limits, and recovering from `aborted` locks | [06. 架构与预算](docs/zh/06-architecture-and-budgets.md) |
| [`datalog/lattice/README.md`](datalog/lattice/README.md) | Standalone `wehhew/latticelog/lattice` subpackage guide | [独立格包指南](docs/zh/lattice-reference.md) |

---

## Release 0.1.0 Milestone Status

| Stage | Scope | Status |
| :--- | :--- | :---: |
| **Stage 1 (`datalog/lattice`)** | `Lattice` / `BoundedLattice` / `WideningLattice` traits, 9 uniformly lifted lattices (`MinInt`, `MaxInt`, `MinFloat`, `MaxFloat`, `BoolOr`, `BoolAnd`, `Flat[T]`, `Interval` with saturating arithmetic & Cousot widening, `ValSet[T]`), algebraic law verifier, 300U QuickCheck, `laws.mbtp` formal pilot (`proof-enabled`) | **Done** |
| **Stage 2 (Runtime Substrate)** | Canonical 32-bit `ValId` (29-bit inline signed ints), hash-consed `ValTable` with CSR `Set` & parallel `Interval` pools, fixed-seed deterministic `UInt32` hash mixer, 4-target checked `Int64`/`Double` arithmetic, structured `DatalogError` diagnostics | **Done** |
| **Stage 3 + 3.5 (DSL Frontend & E006 Checker)** | Zero-copy lexer & depth-guarded parser (`rel`/`lat`, `;` separation, 0-arity/0-key, `not`, `let` DAG, `agg`, `set[...]`), order-independent two-pass `ExprType` unification, domain-indexed `ValTone` two-pass E006 monotonicity stratification, 34 built-in functions | **Done** |
| **Stage 3.5+ (Clean-Room Oracle Suite)** | Zero-sharing Naive Jacobi `RefOracle`, textbook & SQLite CTE ground-truth calibration, 100U VbC + `queryFuzz` metamorphic suite, 8 approved golden semantic snapshots | **Done** |
| **Stage 4 (Execution Kernel)** | Unified SoA `Table` (`PagedU32`/`PagedI32`), `FlatHashIndex`, half-open `EpochWindow` semi-naive fixpoint, linear `PlanOp` executor, 128-bit exact `Int` sum & PK-ordered `Float` sum, incremental `add_fact` & stratum `retract`, `RowView`/`FromRow`, 6 Wasm32 hard budgets, 100U Oracle diff + M1–M14 mutation verification | **Done** |
| **Stage 5 (Why-Provenance & JSON Bridge)** | Append-only `ProofArena` with reserve-before-read Mark-and-Compact GC & iterative flat JSON DAG `explain()`, RFC 8259 exact `Int64` codec, unified `$` sentinels, `load_json[_str]_rows`, `query_json`, `query_typed` (`col_encodings`), iterative `ShredSpec`, 4-table anti-collapse `load_json[_str]_doc`, 100U dual-path parity + 20-round leak gate + PM1–PM6/JM1–JM6 mutations | **Done** |
| **Stage 6 (T01–T15, B1–B5, & 0.1.0 Release Polish)** | Unified `UnknownRelation` typo hints across all 10 runtime APIs, T01–T15 killer scenarios blackbox suite, B1–B5 4-target release benchmarks, `mooncakes.io` packaging & full documentation | **Done** |

---

## Quick Start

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
ignore(eng.run())
let dists = eng.query("Dist")
let dag = eng.explain("Dist", [Str("s"), Str("t")])
```

---

## Measured Cross-Target Benchmarks (B1–B5) & Wasm Size

Measured with `moon bench --release` on **Intel Core i5-12500H, Windows 11, `moonc v1.0.0-rc1+3c0520448`**:

| Benchmark | Workload | `wasm-gc` | `js` | `wasm` | `native` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **B1a / B1b** | 35-node cyclic SSSP: Semi-Naive `Engine` vs Naive `RefOracle` | **1.05 ms** vs 80.74 ms (**76.9×**) | **1.69 ms** vs 122.49 ms (**72.5×**) | **2.98 ms** vs 268.67 ms (**90.2×**) | **3.05 ms** vs 263.45 ms (**86.4×**) |
| **B2a** | 80-node cyclic Transitive Closure (6,400 facts) | **1.93 ms** | 3.49 ms | 3.40 ms | 3.45 ms |
| **B2b** | Skewed Hub Andersen 3-way pointer analysis (500 objs) | **42.92 ms** | 67.48 ms | 78.92 ms | 85.64 ms |
| **B3a** | 50-var `Interval` widening convergence (`widen_delay=3`) | **134.12 µs** | 335.99 µs | 536.22 µs | 530.50 µs |
| **B3b-1 / 2 / 3** | 50-node 2-stratum SSSP: cold / inc shortcut / upper-stratum skip | 1.04 ms / 837 µs / **34.4 µs** | 1.98 ms / 1.21 ms / **51.0 µs** | 2.31 ms / 1.47 ms / **58.9 µs** | 2.73 ms / 1.85 ms / **29.5 µs** |
| **B4-off / on / explain** | 40-node SSSP + `SetUnion` (`prov=false` / `true` / 8-hop `explain`) | 722 µs / 897 µs / **5.85 µs** | 1.17 ms / 1.77 ms / **14.5 µs** | 1.52 ms / 2.09 ms / **22.7 µs** | 1.67 ms / 2.55 ms / **22.7 µs** |
| **B5-shred** | 200-component CycloneDX SBOM `load_json_str_shred` + fixpoint | **349.67 µs** | 724.89 µs | 990.85 µs | 916.32 µs |
| **B5-rowview / typed** | 1,000-row mixed `Int32`/`Int64`: `RowView` vs JSON `query_typed` | **77.3 µs** vs 326 µs (**4.2×**) | **134 µs** vs 861 µs (**6.4×**) | **226 µs** vs 1.17 ms (**5.2×**) | **315 µs** vs 1.15 ms (**3.6×**) |

> **Note on widening & incrementality**: non-widening strata perform true semi-naive incremental propagation and skip unaffected lower strata (`B3b-3`). Widenable recursive strata (`Interval` or custom `widen`) force stratum recomputation on upstream edits so `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` remains exact.

**Release Wasm binary size** (full engine + `validate_program` + `FromRow` + Why-Provenance + JSON Fact Bridge + `ShredSpec` + `load_json_doc`, 0 `BigInt`/`quickcheck` leakage):
- `wasm-gc --release --strip`: **405.8 KB raw / 152.3 KB gzip**
- `wasm --release --strip`: **480.1 KB raw / 202.0 KB gzip**

---

## Comparison with Existing MoonBit Datalog Packages

As of December 2026 on `mooncakes.io`, `wehhew/latticelog` is the first general-purpose **Lattice Datalog** engine in MoonBit (supporting Flix/Ascent-style lifted lattices, E006 monotonicity stratification, Why-Provenance DAGs, and 4-target deterministic compilation):

| Capability | `wehhew/latticelog` | `haol-05/moondatalog` | `icyaaaww/moondelta` |
| :--- | :--- | :--- | :--- |
| **Core model** | General **Lattice Datalog** (9 built-in lifted lattices + custom `LatticeOps` + Cousot widening) | Classic batch Datalog (sets only, no lattices) | Positive Datalog over string tuples |
| **Language & checking** | Runtime DSL + `^~~~` diagnostics, E006 monotonicity stratification, stratified `not`, acyclic `let`, `agg` (`count`/`count_distinct`/`sum`/`min`/`max`/`collect_set`), 51 builtins | Stratified `not`, basic arithmetic, `count`/`sum`/`min`/`max`/`avg`, `moon prove` helpers | Programmatic API (no DSL, `not`, arithmetic, `agg`, or dynamic rule updates) |
| **Incremental & deletion** | Semi-naive incremental `add_fact` (non-widening strata); affected-stratum transitive recomputation on `retract` and widening strata | Full batch recomputation | Fine-grained **DRed** (Delete-and-Rederive) for positive Datalog deletions |
| **Provenance & data bridge** | Flat JSON Why-Provenance DAG (`explain()` + Mark-and-Compact GC), zero-JSON `RowView`/`FromRow`, lossless RFC 8259 JSON (`ShredSpec` + `load_json_doc`) | None | None |
| **Targets & dependencies** | All 4 targets (`wasm-gc` / `wasm` / `js` / `native`), zero third-party deps | `wasm` preferred, depends on `moonbitlang/x` | `wasm-gc` |

> **Scope note**: for pure positive-Datalog fine-grained single-fact deletion, `icyaaaww/moondelta` implements dedicated DRed. `latticelog` v0.1.0 deliberately uses affected-stratum transitive recomputation on `retract` and widenable strata to preserve exact semantics across lattice widening, stratified negation, and aggregation; lattice-aware DRed is planned for v0.2.0.

---

## Workspace Layout

```text
.
├── moon.work                         # Multi-module MoonBit workspace (`./datalog`, `./test`)
├── datalog/                          # `wehhew/latticelog` publishable module (zero third-party deps)
│   ├── moon.mod / moon.pkg / LICENSE / README.md
│   ├── lattice/                      # Standalone `wehhew/latticelog/lattice` subpackage
│   │   ├── README.md / trait.mbt / builtins.mbt / laws.mbt / laws.mbtp / extends.mbt
│   ├── error.mbt / arith.mbt / config.mbt / value.mbt / value_ops.mbt / row_view.mbt
│   ├── ast.mbt / lexer.mbt / parser.mbt / builtins.mbt / check_types.mbt / e006.mbt / check.mbt
│   ├── table.mbt / index.mbt / plan.mbt / eval.mbt / engine.mbt / ingest.mbt / exec.mbt
│   ├── provenance.mbt / json_codec.mbt / json_rows.mbt / json_shred.mbt / lib.mbt / extends.mbt
│   ├── pkg.generated.mbti            # Frozen public ABI
│   └── *_wbtest.mbt                  # Whitebox ValTable, RefOracle, VbC, Stage 4/5 parity, B1 bench
├── docs/                             # 6 topic guides (`01-getting-started.md` .. `06-architecture-and-budgets.md`)
├── test/                             # Blackbox public-API test & benchmark suite (`wehhew/latticelog_test`)
│   ├── lattice_test.mbt / frontend_test.mbt / engine_test.mbt / stage5_test.mbt
│   ├── scenarios_test.mbt            # T01–T15 canonical killer scenarios cookbook
│   └── bench_test.mbt                # B2–B5 cross-target release benchmarks
├── tests/                            # Python unit tests (SQLite recursive CTE oracle & CI runner)
├── scripts/check_repo_hygiene.py     # UTF-8/LF, artifact, and secret/path leak gate
└── .github/workflows/ci.yml          # Linux & Windows 4-target CI, --deny-warn, package check, hygiene
```

---

## Verification

```bash
# Strict 0-warning check across all 3 packages + publish manifest dry-run
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check --deny-warn
moon check --package-path test --deny-warn
moon -C datalog package --list

# 4-target full test suite (94 tests: whitebox Oracle/VbC/parity + blackbox T01-T15 + 11 mbt check doc-tests)
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native

# 4-target release benchmarks (B1-B5)
moon bench --release --target wasm-gc
moon bench --release --target js
moon bench --release --target wasm
moon bench --release --target native

# Python oracle & CI tests + repository hygiene gate
python -m unittest tests/test_oracle_sqlite.py tests/test_cursor_grok_runner.py -v
python scripts/check_repo_hygiene.py
```

---

## License

Licensed under the **Apache License 2.0** (see [`LICENSE`](LICENSE)).
