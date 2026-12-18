## Summary

<!-- Briefly describe what this PR changes and why. -->

## Contribution Type

- [ ] Engine / Compiler / Lattice Feature (`feat/`)
- [ ] Bug Fix / Semantics Hardening (`fix/`)
- [ ] Verification / Tests / Benchmarks (`test/`)
- [ ] Documentation / Repo Config (`docs/` or `chore/`)

## Pre-Submission Checklist

- [ ] Base branch is **`dev`** (never target `main` directly unless cutting a release).
- [ ] All modified text files use **UTF-8 without BOM** and **Unix LF (`\n`)** line endings (CRLF only for `*.ps1`).
- [ ] Zero `_build/`, `*.wasm`, `.env`, secrets, or local absolute paths committed.
- [ ] Public `.mbti` interface diff reviewed via `moon -C datalog info` and `moon -C datalog fmt`.
- [ ] Local verification passed:
  - [ ] `moon check --package-path datalog/lattice --deny-warn`
  - [ ] `moon -C datalog test --target wasm-gc` / `wasm` / `js` / `native`
  - [ ] `python3 scripts/check_repo_hygiene.py`
