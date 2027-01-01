# LatticeLog VS Code Extension (In-Process LSP + TextMate Grammar)

Zero-dependency **in-process Language Server (LSP)** powered by `@latticelog/core` plus static TextMate syntax highlighting for [`wehhew/latticelog`](https://github.com/wehhew/latticelog) Lattice Datalog files (`.llog`, `.latticelog`, `.dl`).

## Features

- **Live `E001–E019` diagnostics**: real-time syntax, type, stratification (`E003`), unknown relation (`E005`), and static loop-monotonicity (`E006`) diagnostics with hints and exact UTF-16 spans (0 drift after multi-byte Unicode / emoji).
- **Schema & builtin hover**: hover over declared relations/lattices for full signatures and stratum/recursion info (retained across mid-edit syntax errors via last-known-good `PlanSummary`), or hover any of the 51 built-in functions for signatures and E006 monotonicity rules.
- **Completion**: declared relations, lattices, column names, all 51 built-in functions, 7 column types, lattice constructors (`Min<Int>`, `SetUnion`, `Interval`, `Flat<T>`, etc.), aggregation operators, and `@rule`.
- **Go-to-definition**: powered by compiler `decl_spans` with a comment-aware and string-aware fallback scanner.
- **Range-filtered, token-safe quick-fixes**: fixes common type typos (`String` -> `Str`, `Boolean` -> `Bool`, `Int64` -> `Int`), `=` -> `==` in rule bodies, and missing `E005` relation declarations without touching unrelated spans or string literals.
- **TextMate syntax highlighting**: full coverage of declarations, `@rule("id")`, all 7 types, 10 lattice families, 6 aggregations, and all 51 built-in functions.

## Settings

- `latticelog.lsp.enable` (boolean, default `true`): toggle the built-in zero-dependency in-process language server.

## Building `.vsix` Locally

```bash
node scripts/build_npm_core.mjs
node scripts/build_vscode_vsix.mjs --test
```

The packaged extension is written to `editors/vscode/dist/latticelog-vscode-0.3.0.vsix` (with SHA-256 checksum) and can be installed via `code --install-extension editors/vscode/dist/latticelog-vscode-0.3.0.vsix`.
