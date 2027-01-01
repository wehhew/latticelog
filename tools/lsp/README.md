# `@latticelog/lsp`

Zero-dependency JSON-RPC 2.0 Language Server (LSP 3.17) for [`wehhew/latticelog`](https://github.com/wehhew/latticelog) powered in-process by `@latticelog/core` (`validateProgramDiagnostics`).

## Capabilities

- `textDocument/publishDiagnostics` (live `E001–E019` multi-diagnostics with exact UTF-16 `Span.offset` conversion)
- `textDocument/hover` (relation/lattice schemas with stratum/recursion metadata + all 51 built-in functions)
- `textDocument/completion` (relations, columns, all 51 builtins, column types, lattice kinds, aggregations, keywords)
- `textDocument/definition` (compiler `decl_spans` + comment-aware and string-aware fallback scanner)
- `textDocument/codeAction` (strictly range-filtered, token-safe `quickfix` edits)
- Full and incremental `textDocument/didChange` synchronization, last-known-good `PlanSummary` retention during mid-edit syntax errors, and spec-compliant JSON-RPC `-32601 MethodNotFound` handling.

## Build & Verify

```bash
node scripts/build_npm_core.mjs
node scripts/build_vscode_vsix.mjs --test
node tools/lsp/dist/server.mjs
```
