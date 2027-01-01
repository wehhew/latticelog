# `@latticelog/cli`

Standalone native CLI and persistent JSONL daemon (`serve-jsonl`) for [`wehhew/latticelog`](https://github.com/wehhew/latticelog).

## Supported Native Platforms

- `linux-x64` (`@latticelog/cli-linux-x64`)
- `linux-arm64` (`@latticelog/cli-linux-arm64`)
- `darwin-arm64` (`@latticelog/cli-darwin-arm64`)
- `win32-x64` (`@latticelog/cli-win32-x64`)

> **Why native binaries (not WASI)?** MoonBit's `moonbitlang/core/async` filesystem/stdio runtime relies on native host syscalls rather than standalone WASI imports. For zero-import WebAssembly embedding in browsers, Cloudflare Workers, or non-JS hosts, use [`@latticelog/core/wasm-linear`](https://github.com/wehhew/latticelog/tree/main/bindings/js) (`latticelog-universal.wasm`).

## Subcommands

```bash
latticelog check <file.dl> [--format text|json]
latticelog eval <file.dl> [--facts <json|jsonl>] [--shred <spec.json>] [--query <Rel>] [--format json|table|sarif]
latticelog test <spec.json|dir> [--format text|json]
latticelog explain <file.dl> --rel <Rel> --key <json> [--format json|mermaid|tree]
latticelog gen <file.dl> --lang moonbit|ts [--out <path>] [--check]
latticelog serve-jsonl
```
