# Handbook 06: Tooling Modules, Scripts, CI Workflows & Bilingual Docs

## 1. Scope & Owned Files

Covers standalone MoonBit modules under `tools/`, automation scripts under `scripts/`, VS Code grammar under `editors/vscode/`, bilingual MkDocs documentation (`docs/`, `docs/zh/`, `mkdocs.yml`), git hooks, and GitHub Actions workflows.

| Path | Responsibility |
| :--- | :--- |
| `tools/ci_audit/` (`audit.mbt`, `audit_test.mbt`) | Dogfooded Lattice Datalog CI auditor (JS `foreign_library` exporting `run_ci_audit`) enforcing 9 blocking + 5 advisory rules. |
| `tools/souffle_diff/` (`eval.mbt`, `eval_test.mbt`) | Isolated JSON eval bridge (JS `foreign_library` exporting `eval_program`) for `lattice_diff.py` and `souffle_diff.py`. |
| `tools/analysis_kit/` (`templates.mbt`, `analysis_wbtest.mbt`) | Standalone static-analysis rule templates (taint `SetUnion`, constant propagation `Flat<Int>`, bounded loop `Interval` with narrowing). |
| `tools/codegen/` (`codegen.mbt`, `codegen_wbtest.mbt`) | Deterministic MoonBit `FromRow` struct and typed engine-wrapper generator consuming `@latticelog.validate_program_with`. |
| `scripts/ci_self_audit.py` | Fact extractor (`FILE_LAYER_RANKS`, manifest/import/symbol/doc-link scanner) driving `run_ci_audit.mjs`. |
| `scripts/run_ci_audit.mjs` | Node ESM runner invoking compiled `tools/ci_audit` `run_ci_audit`. |
| `scripts/check_repo_hygiene.py` | Enforces UTF-8 without BOM, Unix LF (`\n`), and zero stray artifacts across tracked files. |
| `scripts/prepare_docs_site.py` | Stages bilingual docs and `.mbti` reference pages into `_build/docs_src` for `mkdocs build --strict`. |
| `scripts/measure_wasm_size.py` | Reproducible `--release --strip` `.wasm` raw + deterministic gzip-9 size probe (`probe_with_typed` & `probe_no_i64_fromjson`). |
| `scripts/lattice_diff.py`, `scripts/souffle_diff.py`, `scripts/run_latticelog_eval.mjs` | Pure-Python heterogeneous lattice/Proof-DAG verifier, 64-bit Souffle cross-engine harness, and Node runner. |
| `scripts/verify_mutations.py` | Clean-worktree directed semantic mutation verifier with isolated `--target-dir` and byte-exact restoration. |
| `editors/vscode/` | Static TextMate grammar (`editors/vscode/syntaxes/latticelog.tmLanguage.json`), `language-configuration.json`, `package.json`, `README.md`. |
| `docs/`, `docs/zh/`, `mkdocs.yml` | Bilingual user guides (`01`–`06` + Chinese reference mirrors) and MkDocs Material site config. |
| `.githooks/pre-push`, `.github/workflows/` | Local pre-push hook and GitHub Actions workflows (`ci.yml`, `docs-pages.yml`, `verify-mutations.yml`, `cursor-agent-grok.yml`). |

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
- **`.github/workflows/ci.yml`** (7 jobs; `tools/analysis_kit` and `tools/codegen` are standalone and run locally rather than in `ci.yml`):
  - `verify-linux` / `verify-windows`: strict `moon check --package-path ... --deny-warn` (`datalog/lattice`, `datalog`, `test`), `moon -C datalog package --list`, sequential 4-target `moon test` (`wasm-gc`, `wasm`, `js`, `native`), plus `wasm-gc`/`wasm` `--release` builds on Linux.
  - `lint-and-hygiene`: `scripts/check_repo_hygiene.py`, installs `pyyaml`, and runs all `tests/test_*.py` suites via `unittest discover`.
  - `self-audit-dogfood`: builds/tests `tools/ci_audit` and runs `scripts/ci_self_audit.py`.
  - `lattice-diff` / `souffle-diff`: builds/tests `tools/souffle_diff`, runs `scripts/lattice_diff.py` and real 64-bit Souffle `scripts/souffle_diff.py`.
  - `prove-pilot`: `workflow_dispatch`-only (`continue-on-error: true`) pilot for `datalog/lattice/laws.mbtp`.
- **Other workflows**: `docs-pages.yml` (`mkdocs build --strict` on PRs, GitHub Pages deploy on `main`), `verify-mutations.yml` (`workflow_dispatch` mutation report), `cursor-agent-grok.yml` + `.github/scripts/cursor_grok_runner.py` (allowlisted automation).

## 3. Hard Invariants & Subtle Pitfalls

- **Standalone `tools/*` isolation**: every `tools/*` module maintains its own `moon.mod`, `moon.work`, and `moon.pkg` outside root `moon.work` so dev/CI dependencies never pollute `datalog/moon.mod` or `moon -C datalog package --list`.
- **Never place extra `.md` files in `docs/` or `datalog/`**: untracked/unlisted docs under `docs/` trigger blocking `OrphanDoc` and `BilingualDrift`; any file under `datalog/` leaks into the `mooncakes.io` release archive.
- **VS Code grammar parity (`tests/test_vscode_grammar.py`)**: `editors/vscode/syntaxes/latticelog.tmLanguage.json` must list every builtin returned by `all_builtin_fn_names()` (`datalog/builtins.mbt`), sorted longest-first so shorter prefixes (e.g., `iv`) never shadow longer names (`iv_meet`).
- **Local pre-push hook (`.githooks/pre-push`)**: opt-in local branch-protection hook (`git config core.hooksPath .githooks`, see `CONTRIBUTING.md`) blocking direct pushes, force-pushes, and deletions targeting `refs/heads/main` or `refs/heads/dev`.

## 4. Cross-Module Coupling

- Adding or renaming any production `datalog/*.mbt` file MUST update `FILE_LAYER_RANKS` in `scripts/ci_self_audit.py`.
- Editing `datalog/README.md`, `datalog/lattice/README.md`, `docs/`, `docs/zh/`, or `mkdocs.yml` requires running both `python3 scripts/ci_self_audit.py` and `python3 scripts/prepare_docs_site.py`.
- `tools/ci_audit` and `tools/souffle_diff` compile to JS ESM (`"format": "esm"`); rebuild with `moon -C tools/<name> build --target js` after editing `datalog/` before running `ci_self_audit.py` or `lattice_diff.py`.

## 5. Targeted Verification Commands

```bash
python3 scripts/check_repo_hygiene.py
moon -C datalog package --list
moon -C tools/ci_audit build --target js && moon -C tools/ci_audit test --target js
python3 scripts/ci_self_audit.py
moon -C tools/analysis_kit test --target wasm-gc && moon -C tools/codegen test --target wasm-gc
python3 scripts/prepare_docs_site.py
python3 scripts/measure_wasm_size.py
python3 -m unittest discover -s tests -p "test_*.py" -v
```
