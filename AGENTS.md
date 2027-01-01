# AGENTS.md — Maintenance Guide for `wehhew/latticelog`

`wehhew/latticelog` is a pure MoonBit 1.0 Lattice Datalog engine with monotone fixed-point evaluation, static E006 loop-safety checking, why-provenance (`explain()`), and a strict RFC 8259 JSON / `RowView` bridge.

## 1. Workspace Topology

Root workspace (`moon.work`) has two members:

- `datalog/` — publishable module (`wehhew/latticelog`) containing the root engine package and standalone subpackage `datalog/lattice/` (`wehhew/latticelog/lattice`).
  - Public ABI sources of truth (do not duplicate signatures in prose): [datalog/pkg.generated.mbti](datalog/pkg.generated.mbti) and [datalog/lattice/pkg.generated.mbti](datalog/lattice/pkg.generated.mbti).
  - User-facing guides live in [docs/](docs/) and [docs/zh/](docs/zh/).
- `test/` — blackbox test suite importing only exported symbols from `wehhew/latticelog` and `wehhew/latticelog/lattice`.

Standalone modules and support directories (outside root `moon.work`, never bundled into `datalog/`):

- `tools/ci_audit/` — dogfooded Lattice Datalog architecture & doc CI auditor (JS `foreign_library`).
- `tools/souffle_diff/` — JSON evaluation bridge for 64-bit Souffle and pure-Python lattice differential testing.
- `tools/analysis_kit/` — standalone static-analysis rule templates (taint, constant propagation, interval bounds).
- `tools/codegen/` — deterministic MoonBit `FromRow` struct and wrapper generator consuming `validate_program_with`.
- `playground/` — standalone browser Offline SBOM Auditor & Lattice Datalog Playground (Wasm-GC + minified JS ESM `foreign_library`; `playground/web/dist/` is gitignored and built by `scripts/build_playground.mjs`).
- `bindings/js/` — zero-runtime-dependency npm package `@latticelog/core` (MoonBit `bindings/js/bridge/` 23-export handle-table `foreign_library` + sync JS ESM, `/proof`, `/sarif`, & tree-shakable `/wasm` & `/wasm-linear` TypeScript SDK + 4 production templates; `bindings/js/dist/` and `bindings/js/node_modules/` are gitignored and built by `scripts/build_npm_core.mjs`).
- `tools/lsp/` & `editors/vscode/` — zero-dependency in-process JSON-RPC 2.0 LSP (`@latticelog/lsp`) and VS Code / Open VSX extension + TextMate grammar (`scripts/build_vscode_vsix.mjs`; `dist/`, `node_modules/`, `*.vsix` gitignored).
- `scripts/` — Python/Node CI gates, hygiene, MkDocs site assembly, Playground, JS binding, CLI, and VSIX builders, Wasm size probe, mutation & diff harnesses.
- `tests/` — Python `unittest` suites covering scripts, SQLite ground truth, Playground/JS binding/CLI/LSP CI contracts, and VS Code grammar parity.
- `docs/`, `docs/zh/`, `mkdocs.yml` — bilingual user guides assembled into MkDocs Material.

## 2. Non-Negotiable Repository Invariants

- **Zero external dependencies in `datalog/`**:
  - `datalog/moon.mod` declares zero external dependencies (`moonbitlang/core/*` imports live in `datalog/moon.pkg` and `datalog/lattice/moon.pkg`); any non-core dependency triggers `ForbiddenProdDep`.
  - Production code in `datalog/` and `datalog/lattice/` must NEVER import `moonbitlang/core/bigint`, `moonbitlang/core/bench`, or `moonbitlang/core/quickcheck` (`ForbiddenProdDep`; allowed only in `for "wbtest"` / `test/`).
  - `datalog/lattice/` must NEVER depend on root `wehhew/latticelog` (`LatticePurityViolation`).
- **4-target determinism (`wasm-gc`, `wasm`, `js`, `native`)**:
  - Every internal hash table uses fixed-seed deterministic hashing (`HASH_SEED` in `datalog/arith.mbt`); every user-visible output sorts canonically (`lexical_compare` and `ValTable::semantic_compare_memo`).
  - All arithmetic uses explicit overflow/non-finite checks (`datalog/arith.mbt`, `Int128Acc`).
  - All internal graphs (`ValTable`, `Table`, `FlatHashIndex`, `ProofArena`) link via integer indices (`UInt32`/`Int32`), preventing Perceus RC cycles on `wasm`/`native`.
- **Kernel layer ranks & cycle whitelist**:
  - Every production `datalog/*.mbt` file has a numeric rank (`0`–`11`) in `FILE_LAYER_RANKS` (`scripts/ci_self_audit.py`); unlisted files default to rank `99` (so any lower-ranked file calling into them triggers `UnexpectedLayerViolation`).
  - Cross-file `FnCall` dependencies may point only to equal or lower ranks (`UnexpectedLayerViolation`, governed by `AllowedLayerException`, currently empty). Only two mutual file cycles are whitelisted in `AllowedFileCycle` (`tools/ci_audit/audit.mbt`):
    1. `index.mbt` <-> `table.mbt` (`Table` stores `FlatHashIndex` and `FlatHashIndex` probes `Table`).
    2. `engine.mbt` <-> `provenance.mbt` (`Engine` writes and exports `ProofArena`).
- **Test separation**:
  - NEVER place inline `test { ... }` blocks inside production `datalog/*.mbt` files.
  - Put public-API tests in `test/*_test.mbt`; put `priv`-only invariant and `RefOracle` tests in `datalog/*_wbtest.mbt`.
- **Public ABI discipline**:
  - `datalog/moon.mod` sets `implicit_impl_as_method`; trait methods exposed to callers are declared in `datalog/extends.mbt` and `datalog/lattice/extends.mbt`.
  - Six evolving enums in `datalog/pkg.generated.mbti` are `#non_exhaustive`: `AggOp`, `ColType`, `ErrorKind`, `LatticeKind`, `ShredExpr`, `ShredStep`.
  - `Value` (9 variants) and `JsonIntEncoding` (2 variants) remain exhaustive.
- **Branching, encoding & packaging hygiene**:
  - Open PRs against `dev` (see [CONTRIBUTING.md](CONTRIBUTING.md)); promote `dev -> main` via regular merge commit (never squash).
  - Keep all tracked text files UTF-8 without BOM and Unix LF (`\n`, except `*.ps1` scripts), verified by `scripts/check_repo_hygiene.py`.
  - Keep `datalog/` free of extra files or build artifacts so `moon -C datalog package --list` stays clean (`PublishManifestViolation` blocks forbidden publish prefixes/substrings).

## 3. Task-to-Handbook Routing

| If you are modifying... | Read first | Key coupling / also check | Fast verification |
| :--- | :--- | :--- | :--- |
| Built-in lattices, `Interval` math, `laws.mbt`, `laws.mbtp` | [01-lattice.md](agent-docs/01-lattice.md) | `datalog/value_ops.mbt`, `datalog/arith.mbt`, `datalog/lattice/extends.mbt` | `moon test test/lattice_test.mbt --target wasm-gc` |
| Lexer, parser, AST, builtins, type checker, E006 | [02-frontend-checker.md](agent-docs/02-frontend-checker.md) | `datalog/eval.mbt`, `editors/vscode/`, `tools/lsp/`, `tests/test_vscode_grammar.py` | `moon test test/frontend_test.mbt --target wasm-gc` |
| `ValId`/`ValTable`, SoA `Table`, Zone Map, `FlatHashIndex`, `PlanOp`, `eval.mbt` | [03-storage-index-plan.md](agent-docs/03-storage-index-plan.md) | `datalog/exec.mbt`, `datalog/engine.mbt`, `datalog/stage8_wbtest.mbt` | `moon test datalog/value_wbtest.mbt --target wasm-gc` |
| `Engine`, `fork()`, `EpochWindow`, `narrow.mbt`, `ProofArena`, JSON bridge, `.mbti` | [04-engine-exec-provenance-json.md](agent-docs/04-engine-exec-provenance-json.md) | `datalog/extends.mbt`, `test/stage5_test.mbt`, `test/stage9_test.mbt` | `moon test test/engine_test.mbt --target wasm-gc` |
| Blackbox/whitebox tests, `RefOracle`, fuzzing, diff oracles | [05-testing-and-oracles.md](agent-docs/05-testing-and-oracles.md) | `scripts/lattice_diff.py`, `scripts/souffle_diff.py`, `scripts/verify_mutations.py` | `moon test --target wasm-gc` |
| `tools/*`, `playground/*`, `bindings/js/*`, `scripts/*`, CI workflows, MkDocs, VS Code / LSP | [06-tooling-ci-and-docs.md](agent-docs/06-tooling-ci-and-docs.md) | `mkdocs.yml`, `docs/` <-> `docs/zh/`, `tests/test_*.py` | `python3 scripts/ci_self_audit.py` |

## 4. High-Risk Cross-File Coupling Matrix

| When you change... | You MUST also update / check... |
| :--- | :--- |
| Add, rename, or move a `datalog/*.mbt` prod file | Update `FILE_LAYER_RANKS` in `scripts/ci_self_audit.py` and re-run `python3 scripts/ci_self_audit.py`. |
| Add or rename a DSL builtin in `datalog/builtins.mbt` | Update `all_builtin_fn_names()`, `datalog/e006.mbt`, `datalog/eval.mbt`, `datalog/oracle_wbtest.mbt`, `editors/vscode/syntaxes/latticelog.tmLanguage.json` (longest-first; `tests/test_vscode_grammar.py`), and `tools/lsp/src/builtins.ts` (`tests/test_lsp_vscode.py`). |
| Add a `Skip`-producing builtin | Update `expr_can_skip` (`datalog/builtins.mbt`), Kleene 3VL checks in `datalog/e006.mbt`, and error/noalloc predicates in `datalog/plan.mbt`. |
| Add mutable state to `Engine`, `Table`, `ValTable`, `FlatHashIndex`, or `ProofArena` | Update `Engine::fork()` / `::clone()`, `Engine::clear_derived()`, `Engine::reset()`, `ValTable::snapshot()` / `rollback_to()`, and verify `datalog/stage7b_wbtest.mbt`. |
| Change `Interval` semantics in `datalog/lattice/builtins.mbt` | Mirror exact behavior in `datalog/arith.mbt`, `datalog/value_ops.mbt`, `datalog/oracle_wbtest.mbt`, and `scripts/lattice_diff.py`. |
| Change `Value` variants or JSON codec sentinels | Update `datalog/value.mbt`, `datalog/value_ops.mbt`, `datalog/json_codec.mbt`, `datalog/provenance.mbt`, `tools/souffle_diff/eval.mbt`, and `scripts/lattice_diff.py`. |
| Change `ProofNode` / `ProofAggregate` JSON export in `datalog/provenance.mbt` | Update `bindings/js/src/types.ts`, `bindings/js/src/proof.ts`, `bindings/js/test/core.test.mjs`, and isolated `tsc` assertions in `scripts/build_npm_core.mjs`. |
| Change `PlanOp` or join/optimizer behavior | Update `datalog/plan.mbt`, `datalog/exec.mbt`, `datalog/stage8_wbtest.mbt`, and `test/stage8_test.mbt`. |
| Change public APIs or trait `extend`s | Update `datalog/extends.mbt` / `datalog/lattice/extends.mbt`, regenerate `.mbti` via `moon -C datalog info`, and run `moon check --deny-warn`. |
| Change `bindings/js/bridge/` (`bridge.mbt`, `value_codec.mbt`, `shred_codec.mbt`) or `bindings/wasm-universal/abi.mbt` | Keep `bindings/wasm-universal/` and `tools/cli/` byte-identical on `value_codec.mbt`/`shred_codec.mbt`, mirror all 23 `ll_*` <-> `op_*` opcodes in `abi.mbt` & `wasm-linear-shared.ts`, update `wit/latticelog.wit` & docs, and run `tests/test_js_binding.py`, `tests/test_cli.py`, and `tests/test_pr_governance.py`. |
| Bump `wehhew/latticelog` or `@latticelog/core` version | Synchronize all MoonBit `moon.mod` files (`playground/`, `bindings/js/bridge/`, `bindings/wasm-universal/`, `tools/*/`), `tools/cli/npm/cli/package.json`, `tools/lsp/package.json`, `editors/vscode/package.json`, and `EXPECTED_VERSION` in `scripts/build_playground.mjs` & `scripts/build_npm_core.mjs` to `datalog/moon.mod`; keep `@latticelog/core` (`bindings/js/package.json`, `bindings/js/src/index.ts` `VERSION`, and `scripts/build_npm_core.mjs` `EXPECTED_PACKAGE_VERSION`) 3-way equal with same `major.minor` and `js_patch >= core_patch` (`scripts/check_version_sync.py`). |
| Edit `docs/`, `docs/zh/`, `README*.md`, or `datalog/*/README.md` | Keep EN/ZH doc parity (`BilingualDrift`), reachability from home/`mkdocs.yml` nav (`OrphanDoc`), and `scripts/prepare_docs_site.py`. Never put relative links escaping `datalog/` in `datalog/README.md` or `datalog/lattice/README.md` (`BrokenPackageReadmeLink`), and always use absolute HTTPS URLs for the GitHub Pages Playground. |

## 5. Standard Local Verification Gate

Run before opening a PR to `dev` (mirrors [CONTRIBUTING.md](CONTRIBUTING.md) and `.github/workflows/ci.yml`):

```bash
# 1. Hygiene, version sync, package purity, and 4-target warning-free check
python3 scripts/check_repo_hygiene.py
python3 scripts/check_version_sync.py
moon -C datalog package --list
moon check --deny-warn --target wasm-gc
moon check --deny-warn --target wasm
moon check --deny-warn --target js
moon check --deny-warn --target native

# 2. Full 4-target MoonBit test matrix
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native

# 3. Playground, JS binding, doc-tests, dogfood CI self-audit, standalone tools, docs assembly, and Python suites
moon -C playground check --target wasm-gc --deny-warn
moon -C playground check --target js --deny-warn
node scripts/build_playground.mjs --smoke
node scripts/build_npm_core.mjs --test --require-wasm --templates --verify-pack
python3 scripts/check_doc_codeblocks.py
moon -C tools/ci_audit build --target js
python3 scripts/ci_self_audit.py
moon -C tools/analysis_kit test --target wasm-gc
moon -C tools/codegen test --target wasm-gc
python3 scripts/prepare_docs_site.py
python3 -m unittest discover -s tests -p "test_*.py" -v
```

Deep verification gates (run when changing semantics, lattices, optimizer, or provenance):

```bash
# Pure-Python heterogeneous lattice & Proof DAG verifier
moon -C tools/souffle_diff build --target js
python3 scripts/lattice_diff.py --seed 42 --rounds 200

# Directed semantic mutation suite (requires clean git worktree)
python3 scripts/verify_mutations.py --target wasm-gc

# Release Wasm binary size probe & budget check
python3 scripts/measure_wasm_size.py --max-wasm-gc-raw-kb 550 --max-wasm-gc-gz-kb 200
```

## 6. Reference Pointers (Single Sources of Truth)

- Public engine ABI: [datalog/pkg.generated.mbti](datalog/pkg.generated.mbti)
- Public standalone lattice ABI: [datalog/lattice/pkg.generated.mbti](datalog/lattice/pkg.generated.mbti)
- Contributor workflow & release policy: [CONTRIBUTING.md](CONTRIBUTING.md)
- Engine internals, Wasm32 budgets & recovery guide: [docs/06-architecture-and-budgets.md](docs/06-architecture-and-budgets.md)
- Ecosystem overview & shell architecture: [docs/07-ecosystem-overview.md](docs/07-ecosystem-overview.md)
