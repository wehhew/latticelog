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
4. **Public `.mbti` discipline**: Run `moon -C datalog info && moon -C datalog fmt` and inspect every diff in `pkg.generated.mbti`. Promote trait methods explicitly in `extends.mbt` (`+implicit_impl_as_method`).
5. **File encoding & hygiene**: UTF-8 without BOM, Unix LF (`\n`) for all non-`.ps1` files, zero committed `_build/`, `*.wasm`, `.env`, secrets, or host paths.

## 3. Local Verification Gate

Run all of the following before opening a PR against `dev`:

```bash
moon -C datalog fmt
moon -C datalog info
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check
moon -C datalog test --target wasm-gc
moon -C datalog test --target wasm
moon -C datalog test --target js
moon -C datalog test --target native
python scripts/check_repo_hygiene.py
```

## 4. License

By contributing to `latticelog`, you agree that your contributions are licensed under the **Apache License 2.0** (see [`LICENSE`](LICENSE)).
