# Contributing to `latticelog`

Thank you for your interest in contributing to **latticelog**!

## 1. Branching & Local Hook Workflow

- `main`: release-ready baseline.
- `dev`: active integration branch.
- Cut feature/fix branches from `dev`:
  ```bash
  git checkout -b feat/<topic> dev
  ```
- Activate the repository's local branch-protection hook (blocks accidental direct pushes to `main`/`dev`):
  ```bash
  git config core.hooksPath .githooks
  ```

## 2. Engineering & MoonBit 1.0 Invariants

All changes must preserve these non-negotiable guarantees:

1. **Zero external dependencies (Sans-IO)**: `datalog` and `datalog/lattice` depend only on `moonbitlang/core` and must stay pure across `wasm-gc`, `wasm`, `js`, and `native`.
2. **Perceus-safe flat arenas**: Avoid cyclic reference graphs; use integer handles (`ValId`, row indices, proof node IDs).
3. **4-target determinism**: Never rely on randomized `Hash::hash` seeds, shortlex `String::compare`, or unchecked trapping arithmetic (`/ 0`, `% 0`, `MIN_VALUE / -1`, `NaN`).
4. **Test separation & readability**: Never mix inline `test { ... }` blocks into production `.mbt` files. Place all blackbox, regression, ground-truth, and benchmark suites in the dedicated workspace module [`test/`](test/); keep `*_wbtest.mbt` in `datalog/` strictly for tests requiring package-private (`priv`) access (e.g., `ValTable` internals and the whitebox `RefOracle`).
5. **Public `.mbti` discipline**: Run `moon -C datalog info && moon fmt` and inspect every diff in `pkg.generated.mbti`. Promote trait methods explicitly in `extends.mbt` (`+implicit_impl_as_method`).
6. **File encoding & hygiene**: UTF-8 without BOM, Unix LF (`\n`) for all non-`.ps1` files, zero committed `_build/`, `*.wasm`, `.env`, secrets, or host paths.

## 3. Local Verification Gate

Install optional Python tooling used by workflow / docs contract tests (PyYAML):

```bash
python3 -m pip install -r requirements-dev.txt
```

Run all of the following before opening a PR against `dev`:

```bash
moon fmt
moon -C datalog info
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check --deny-warn
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native
python3 scripts/check_repo_hygiene.py
python3 scripts/check_version_sync.py
moon -C tools/ci_audit build --target js
python3 scripts/ci_self_audit.py
python3 scripts/prepare_docs_site.py
python3 -m unittest discover -s tests -p "test_*.py" -v
```

## 4. License

By contributing to `latticelog`, you agree that your contributions are licensed under the **Apache License 2.0** (see [`LICENSE`](LICENSE)).
