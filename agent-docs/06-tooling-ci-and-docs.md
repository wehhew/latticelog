# Handbook 06: Tooling Modules, Scripts, CI Workflows & Bilingual Docs

## 1. Scope & Owned Files

Covers standalone MoonBit modules under `tools/`, `playground/`, and `bindings/js/`, automation scripts under `scripts/`, VS Code grammar under `editors/vscode/`, bilingual MkDocs documentation (`docs/`, `docs/zh/`, `mkdocs.yml`), git hooks, and GitHub Actions workflows.

| Path | Responsibility |
| :--- | :--- |
| `tools/ci_audit/` (`audit.mbt`, `audit_test.mbt`) | Dogfooded Lattice Datalog CI auditor (JS `foreign_library` exporting `run_ci_audit`) enforcing 9 blocking + 5 advisory rules. |
| `tools/souffle_diff/` (`eval.mbt`, `eval_test.mbt`) | Isolated JSON eval bridge (JS `foreign_library` exporting `eval_program`) for `lattice_diff.py` and `souffle_diff.py`. |
| `tools/analysis_kit/` (`templates.mbt`, `analysis_wbtest.mbt`) | Standalone static-analysis rule templates (taint `SetUnion`, constant propagation `Flat<Int>`, bounded loop `Interval` with narrowing). |
| `tools/codegen/` (`codegen.mbt`, `codegen_ts.mbt`, `codegen_wbtest.mbt`) | Deterministic MoonBit (`#derive(Eq, @debug.Debug)`, `FromRow`, `add_*`, `retract_key_*`, `query_*`, `explain_*`) and strict TypeScript (`ValSet`, `IntervalValue`, object-arg wrappers) generator consuming `@latticelog.validate_program_with`. |
| `tools/cli/` (`main.mbt`, `commands.mbt`, `serve_jsonl.mbt`, `formatters.mbt`, `npm/cli/`) | Isolated zero-third-party-dep native CLI (`wehhew/latticelog_cli`: `check`, `eval` + SARIF 2.1.0, `test`, `explain` json/mermaid/tree, `gen --lang moonbit\|ts --check`, `serve-jsonl`) + optional 4-platform `@latticelog/cli` launcher. |
| `tools/lsp/` (`tools/lsp/src/`, `tools/lsp/test/lsp.test.mjs`) | Zero-dependency in-process JSON-RPC 2.0 LSP (`@latticelog/lsp`) powered by `@latticelog/core` `validateProgramDiagnostics` (live `E001–E019` diagnostics, UTF-16 `Span.offset` mapping, hover, 51-builtin completion, definition, range-filtered quick-fixes, `-32601`). |
| `playground/` (`bridge.mbt`, `web/`) | Standalone browser Offline SBOM Auditor & Lattice Datalog Playground (`wehhew/latticelog_playground`, Wasm-GC + JS ESM `foreign_library`, zero CDN deps). |
| `bindings/js/` (`bridge/`, `src/`, `test/`, `templates/`) | Standalone zero-runtime-dep npm package `@latticelog/core` (`wehhew/latticelog_js_bridge` 23-export handle-table bridge + sync JS ESM, `/proof`, `/sarif` OASIS SARIF 2.1.0 exporter, tree-shakable `/wasm` & `/wasm-linear` SDK, and 4 production templates with `--sarif` CLIs). |
| `bindings/wasm-universal/`, `wit/latticelog.wit` | Isolated zero-import (`imports: []`) linear Wasm ABI (`wehhew/latticelog_wasm_universal`, `ll_abi_version`/`ll_alloc`/`ll_free`/`ll_exec` over pinned buffers, `<= 235 KB` gz9, 23 opcodes) and draft WIT contract. |
| `scripts/build_playground.mjs` | Builds `playground/` Wasm-GC + JS ESM release targets, minifies JS via pinned `esbuild@0.28.2`, reports raw/gzip-9 sizes, and runs `--smoke` / `--require-wasm` parity checks. |
| `scripts/build_wasm_universal.mjs` | Checks/tests/builds `bindings/wasm-universal/` (`--target wasm --release --strip`), verifies 0 imports & `<= 235 KB` gz9, and emits gitignored `dist/latticelog-universal.wasm` + `.sha256`. |
| `scripts/build_npm_core.mjs`, `scripts/package_npm_cli.mjs`, `scripts/build_vscode_vsix.mjs` | Bundles `@latticelog/core` (7 entries via `esbuild@0.28.2`, pure `ES2022` `.d.ts` via `typescript@5.9.3`), stages 4-platform `@latticelog/cli` packages, and typechecks/bundles/packages zero-dep `tools/lsp` & `editors/vscode` `.vsix` + E2E tests. |
| `scripts/ci_self_audit.py` | Fact extractor (`FILE_LAYER_RANKS`, manifest/import/symbol/doc-link scanner with source line side-maps) driving `run_ci_audit.mjs`, Markdown summary, and zero-dep OASIS SARIF 2.1.0 (`--sarif`). |
| `scripts/run_ci_audit.mjs` | Node ESM runner invoking compiled `tools/ci_audit` `run_ci_audit`. |
| `scripts/check_repo_hygiene.py` | Enforces UTF-8 without BOM, Unix LF (`\n`), and zero stray artifacts (including `playground/web/dist/*`, `bindings/js/dist/*`, `bindings/wasm-universal/dist/*`, `tools/{cli,lsp}/dist/*`, `editors/vscode/dist/*`, `node_modules/*`, `*.tgz`, `*.vsix`, `*.tsbuildinfo`) across tracked files. |
| `scripts/check_version_sync.py` | Locks all MoonBit modules (including `bindings/wasm-universal/moon.mod`, `tools/cli/moon.mod`), `tools/cli/npm/cli/package.json`, `tools/lsp/package.json`, `editors/vscode/package.json`, & `EXPECTED_VERSION` to `datalog/moon.mod`, plus `@latticelog/core` 3-way patch lock. |
| `scripts/check_doc_codeblocks.py` | Live-validates all Markdown `datalog`/`dl` blocks via built `@latticelog/core` `validateProgram()` (`expect-error`, `skip`). |
| `scripts/check_pr_governance.py` | SOP v2.2 Risk Tier (`0`/`1`/`2`) classifier and PR contract docs-drift hard gate + non-blocking soft reminder. |
| `scripts/prepare_docs_site.py` | Stages bilingual docs and `.mbti` reference pages into `_build/docs_src` for `mkdocs build --strict`. |
| `scripts/measure_wasm_size.py` | Reproducible `--release --strip` `.wasm` raw + gzip-9 size probe with optional `--max-wasm-gc-{raw,gz}-kb` budgets. |
| `scripts/verify_codegen.py` | Live `moon check --deny-warn --target wasm-gc` + optional `--verify-ts` (`tsc --noEmit --strict`) gate for `tools/codegen` across all 17 ecosystem + 113-keyword torture DSLs. |
| `scripts/lattice_diff.py`, `scripts/souffle_diff.py`, `scripts/run_latticelog_eval.mjs` | Pure-Python heterogeneous lattice/Proof-DAG verifier, 64-bit Souffle cross-engine harness, and Node runner. |
| `scripts/verify_mutations.py` | Clean-worktree directed semantic mutation verifier with isolated `--target-dir` and byte-exact restoration. |
| `tests/test_playground_build.py`, `tests/test_js_binding.py`, `tests/test_cli.py`, `tests/test_lsp_vscode.py` | CI contract & E2E suites for Playground (`docs-pages.yml`), `@latticelog/core`, standalone `tools/cli/`, and zero-dep `tools/lsp/` + `editors/vscode/` (51-builtin parity, zero runtime deps, release/CI workflow checks). |
| `tests/test_version_sync.py`, `tests/test_doc_codeblocks.py`, `tests/test_pr_governance.py`, `tests/test_measure_wasm_size.py`, `tests/test_verify_codegen.py` | Unit tests for version lock, doc-block directives, SOP v2.2 PR governance, Wasm-GC budget thresholds, and `tools/codegen` 113-keyword + live compiler failure detection. |
| `editors/vscode/` | Zero-dep in-process VS Code / Open VSX extension (`src/extension.ts`, TextMate grammar `syntaxes/latticelog.tmLanguage.json`, `language-configuration.json`, `package.json`, `README.md`). |
| `docs/`, `docs/zh/`, `mkdocs.yml` | Bilingual guides (`docs/01-getting-started.md`, `docs/02-dsl-and-lattices.md`, `docs/03-e006-and-diagnostics.md`, `docs/04-provenance-json-rowview.md`, `docs/05-cookbook.md`, `docs/06-architecture-and-budgets.md`, `docs/07-ecosystem-overview.md`, `docs/08-glossary-and-cheatsheet.md` + `docs/zh/` mirrors) and MkDocs Material config. |
| `.githooks/pre-push`, `.github/workflows/` | Local pre-push hook and GitHub Actions workflows (`ci.yml`, `docs-pages.yml`, `release.yml`, `verify-mutations.yml`, `cursor-agent-grok.yml`). |

## 2. Core Workflows & Architecture

### Dogfood CI Self-Audit (`scripts/ci_self_audit.py` -> `tools/ci_audit/audit.mbt`)

Extracts repository facts into JSON and evaluates them inside `wehhew/latticelog`:

- **9 blocking rules** (non-zero exit):
  1. `ForbiddenProdDep` — production imports in `datalog/` or `datalog/lattice/` (or any non-core dep in `datalog/moon.mod`) pulling external deps or forbidden `core/bigint`, `core/bench`, `core/quickcheck`.
  2. `LatticePurityViolation` — `datalog/lattice/` depending on root `wehhew/latticelog`.
  3. `PublishManifestViolation` — `PublishFile` entries from `moon -C datalog package --list` matching `ForbiddenPublishPrefix` (`_build/`, `target/`, `.mooncakes/`, `docs/`, `tools/`, `tests/`, `scripts/`, `.github/`, `../`, `.env`) or `ForbiddenPublishSubstr` (`/_build/`, `/target/`, `/.mooncakes/`, `/../`, `.wasm`, `.exe`, `.zip`).
  4. `UnexpectedLayerViolation` — `datalog/*.mbt` `FnCall` referencing a symbol in a strictly higher `FILE_LAYER_RANKS` rank not exempted by `AllowedLayerException` (currently empty; `engine.mbt` <-> `provenance.mbt` passes because `provenance.mbt` has no `FnCall` edge to `engine.mbt`).
  5. `UnexpectedFileCycle` — mutual dependency cycle among `datalog/*.mbt` files outside `AllowedFileCycle`.
  6. `BrokenDocLink` — broken relative Markdown link in `README*.md`, `CONTRIBUTING.md`, `datalog/README.md`, `datalog/lattice/README.md`, `docs/`, or `docs/zh/`.
  7. `OrphanDoc` — documentation page not transitively reachable (`DocReach`) via valid `DocLink`s from `DocHome` (`README.md`, `README.zh-CN.md`) or `DocEntry` (`mkdocs.yml` `nav`).
  8. `BrokenPackageReadmeLink` — relative link inside `datalog/README.md` or `datalog/lattice/README.md` escaping `datalog/`.
  9. `BilingualDrift` — missing EN/ZH counterpart across classified pairs (`README.md`/`README.zh-CN.md`, `CONTRIBUTING.md`/`docs/zh/contributing.md`, `datalog/README.md`/`docs/zh/datalog-reference.md`, `datalog/lattice/README.md`/`docs/zh/lattice-reference.md`, and `docs/*.md`/`docs/zh/*.md`).
- **5 advisory outputs**: `doc_depth` (`DocDepth`), `file_stats` (`FileStats`), `fn_fan_out` (`FnFanOut`), `pub_can_abort` (`PubCanAbort`), `known_cycles` (`FileMutualCycle`).

### Kernel `FILE_LAYER_RANKS` (`scripts/ci_self_audit.py`) & `AllowedFileCycle`

| Rank | Production Files in `datalog/` |
| :---: | :--- |
| `0` | `error.mbt`, `ast.mbt`, `config.mbt` |
| `1` | `arith.mbt`, `builtins.mbt` |
| `2` | `lexer.mbt`, `value.mbt`, `check_types.mbt` |
| `3` | `parser.mbt`, `value_ops.mbt`, `e006.mbt`, `json_codec.mbt` |
| `4` | `check.mbt`, `row_view.mbt` |
| `5` | `table.mbt`, `index.mbt` *(whitelisted mutual cycle)* |
| `6` | `plan.mbt`, `eval.mbt` |
| `7` | `provenance.mbt` *(whitelisted mutual cycle with `engine.mbt`)* |
| `8` | `engine.mbt` |
| `9` | `ingest.mbt`, `narrow.mbt`, `exec.mbt` |
| `10` | `json_shred.mbt`, `json_rows.mbt` |
| `11` | `lib.mbt`, `extends.mbt` |

Unlisted `datalog/*.mbt` files default to rank `99` (any lower-ranked caller fails `UnexpectedLayerViolation`). Only `("index.mbt", "table.mbt", ...)` and `("engine.mbt", "provenance.mbt", ...)` are whitelisted in `AllowedFileCycle` (`tools/ci_audit/audit.mbt`).

### Bilingual MkDocs Assembly & GitHub Actions Workflows

- **`scripts/prepare_docs_site.py` + `mkdocs.yml`**: stages `README.md`, `README.zh-CN.md`, `CONTRIBUTING.md`, `docs/*.md`, `docs/zh/*.md`, `datalog/README.md`, `datalog/lattice/README.md`, and wrapped `.mbti` snapshots into `_build/docs_src/` (gitignored), rewriting GitHub package README URLs to local site links for `mkdocs build --strict`.
- **`.github/workflows/ci.yml`** (12 jobs):
  - `verify-linux` / `verify-windows`: strict `moon check --package-path ... --deny-warn`, `moon -C datalog package --list`, 4-target `moon test`, plus Wasm `--release` builds on Linux.
  - `lint-and-hygiene`: `scripts/check_repo_hygiene.py`, `scripts/check_version_sync.py`, PyYAML + all `tests/test_*.py` suites.
  - `self-audit-dogfood`: builds/tests `tools/ci_audit` and runs `scripts/ci_self_audit.py`.
  - `lattice-diff` / `souffle-diff`: builds/tests `tools/souffle_diff`, runs `scripts/lattice_diff.py` and 64-bit Souffle `scripts/souffle_diff.py`.
  - `js-sdk` / `js-sdk-node22`: Node 24 (`build_npm_core.mjs --test --require-wasm --templates --verify-pack` + `check_doc_codeblocks.py` + `verify_codegen.py --verify-ts` + `build_vscode_vsix.mjs --test`) and Node 22 graceful JS ESM fallback.
  - `standalone-tools-and-size`: `tools/analysis_kit` + `tools/codegen` (`verify_codegen.py`) + `tools/cli` (native+wasm checks/tests + `tests/test_cli.py`) + `build_wasm_universal.mjs` (`<= 235 KB` gz9) + `measure_wasm_size.py` (`<= 200 KB` gz9).
  - `windows-js-smoke`: Windows Node 24 `build_playground.mjs --smoke --require-wasm` + `build_npm_core.mjs --test --require-wasm`.
  - `pr-governance`: PR-only (`fetch-depth: 0`) SOP v2.2 Risk Tier classifier & contract docs-drift gate (`scripts/check_pr_governance.py`).
  - `prove`: blocking Linux + Z3 formal verification (`moon -C datalog prove lattice`) over `datalog/lattice/laws.mbtp`.
- **Other workflows**:
  - `.github/workflows/docs-pages.yml`: runs MoonBit + Node 24 + pinned `esbuild@0.28.2` (`moon -C playground check --deny-warn`, `node scripts/build_playground.mjs --smoke --require-wasm`), builds MkDocs (`mkdocs build --strict`), then copies `playground/web/` into `_build/site/playground/` before uploading the Pages artifact (PRs use `pages-pr-<number>` concurrency so PR builds never block `main` deploys).
  - `.github/workflows/release.yml`: tag-triggered (`v*`) and `workflow_dispatch` release builder validating `datalog/moon.mod` version parity, building `latticelog-universal.wasm`, 4-platform native `latticelog` CLI archives, and `latticelog-vscode-*.vsix`, attaching all assets + checksums to a draft GitHub Release, plus secret-gated VS Code Marketplace (`VSCE_PAT`) & Open VSX (`OVSX_PAT`) publish on non-prerelease tags.
  - `verify-mutations.yml` (`workflow_dispatch` mutation report), `cursor-agent-grok.yml` + `.github/scripts/cursor_grok_runner.py` (allowlisted automation).

## 3. Hard Invariants & Subtle Pitfalls

- **Standalone `tools/*`, `playground/`, `bindings/js/`, & `editors/vscode/` isolation**: every MoonBit tool module maintains its own `moon.mod`/`moon.work`/`moon.pkg` outside root `moon.work`; `playground/web/dist/`, `bindings/js/dist/`, `bindings/wasm-universal/dist/`, `tools/{cli,lsp}/dist/`, `editors/vscode/dist/`, `node_modules/`, `*.tgz`, `*.vsix`, and `*.tsbuildinfo` are gitignored and blocked by `scripts/check_repo_hygiene.py`.
- **Playground & JS link discipline**: `playground/web/` is copied into `_build/site/playground/` AFTER `mkdocs build --strict`, and `bindings/js/` stays outside `_build/docs_src/`, so all root Markdown files and `mkdocs.yml` MUST use absolute HTTPS URLs for Playground and `bindings/js/` links.
- **Never place extra `.md` files in `docs/` or `datalog/`**: untracked/unlisted docs under `docs/` trigger blocking `OrphanDoc` and `BilingualDrift`; any file under `datalog/` leaks into the `mooncakes.io` release archive.
- **VS Code & LSP builtin parity (`tests/test_vscode_grammar.py`, `tests/test_lsp_vscode.py`)**: `editors/vscode/syntaxes/latticelog.tmLanguage.json` (sorted longest-first) and `tools/lsp/src/builtins.ts` must list every builtin returned by `all_builtin_fn_names()` (`datalog/builtins.mbt`).
- **Local pre-push hook (`.githooks/pre-push`)**: opt-in local branch-protection hook (`git config core.hooksPath .githooks`, see `CONTRIBUTING.md`) blocking direct pushes, force-pushes, and deletions targeting `refs/heads/main` or `refs/heads/dev`.

## 4. Cross-Module Coupling

- Adding or renaming any production `datalog/*.mbt` file MUST update `FILE_LAYER_RANKS` in `scripts/ci_self_audit.py`.
- Bumping `wehhew/latticelog` or `@latticelog/core` version MUST keep all MoonBit `moon.mod` files, `tools/cli/npm/cli/package.json`, `tools/lsp/package.json`, `editors/vscode/package.json`, and `EXPECTED_VERSION` aligned to `datalog/moon.mod`, while keeping `bindings/js/package.json` `version`, `bindings/js/src/index.ts` `VERSION`, and `scripts/build_npm_core.mjs` `EXPECTED_PACKAGE_VERSION` 3-way equal with matching `major.minor` and `js_patch >= core_patch` (`scripts/check_version_sync.py`).
- Changing `ProofNode` / `ProofAggregate` JSON fields in `datalog/provenance.mbt` MUST update `bindings/js/src/types.ts`, `bindings/js/src/proof.ts`, `bindings/js/test/core.test.mjs`, and isolated `tsc` checks in `scripts/build_npm_core.mjs`.
- Editing `datalog/README.md`, `datalog/lattice/README.md`, `docs/`, `docs/zh/`, or `mkdocs.yml` requires running both `python3 scripts/ci_self_audit.py` and `python3 scripts/prepare_docs_site.py`.
- `tools/ci_audit` and `tools/souffle_diff` compile to JS ESM (`"format": "esm"`); rebuild with `moon -C tools/<name> build --target js` after editing `datalog/` before running `ci_self_audit.py` or `lattice_diff.py`.

## 5. Targeted Verification Commands

```bash
python3 scripts/check_repo_hygiene.py && python3 scripts/check_version_sync.py
moon -C datalog package --list
moon -C playground check --target wasm-gc --deny-warn && moon -C playground check --target js --deny-warn
node scripts/build_playground.mjs --smoke
node scripts/build_npm_core.mjs --test --require-wasm --templates --verify-pack
python3 scripts/check_doc_codeblocks.py
moon -C tools/ci_audit build --target js && moon -C tools/ci_audit test --target js
python3 scripts/ci_self_audit.py
moon -C tools/analysis_kit test --target wasm-gc && moon -C tools/codegen test --target wasm-gc
python3 scripts/prepare_docs_site.py
python3 scripts/measure_wasm_size.py --max-wasm-gc-raw-kb 550 --max-wasm-gc-gz-kb 200
python3 -m unittest discover -s tests -p "test_*.py" -v
```
