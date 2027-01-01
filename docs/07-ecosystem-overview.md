# Ecosystem Overview: One Kernel, Three Shells

This guide demystifies how the pure MoonBit 1.0 rule kernel (`datalog/`) powers every surface in the `latticelog` ecosystem — the browser Playground, the zero-dependency `@latticelog/core` npm SDK, the external `wehhew/latticelog-mcp` agent guardrail server, and the in-repo `tools/*` utilities — without adding a single third-party dependency to `datalog/`.

---

## 1. "One Kernel, Three Shells" Architecture

```mermaid
flowchart TB
  K["datalog/ (wehhew/latticelog@0.3.0) — Zero-dep MoonBit 1.0 Kernel (wasm-gc | wasm | js | native)"]

  S1["Shell 1: playground/ — Offline Browser SBOM Auditor (Wasm-GC + JS ESM + SVG Proof DAG)"]
  S2["Shell 2: bindings/js/ (@latticelog/core) — 23-export bridge + sync JS ESM + /wasm, /wasm-linear, /proof, /sarif + 4 templates"]
  S3["Shell 3: wehhew/latticelog-mcp (separate repo) — Stdio MCP Server + SEP-1865 UI + Snapshot Guard & audit_diff"]
  T["In-Repo tools/* & editors/vscode — cli | lsp | ci_audit | souffle_diff | analysis_kit | codegen"]

  K --> S1
  K --> S2
  K --> S3
  K --> T
```

- **Single source of semantics**: Every surface compiles the exact same MoonBit engine (`datalog/` + `datalog/lattice/`). Fixed-seed hashing, canonical output sorting, overflow checks, and static `E006` monotonicity stratification guarantee identical answers and Proof DAGs across all four compilation targets.
- **Zero upstream contamination**: `playground/`, `bindings/js/bridge/`, and every directory under `tools/*` owns an independent `moon.work` and `moon.mod` outside the root `moon.work`. Dev/bundler/CI tooling never enters `datalog/moon.mod` or `moon -C datalog package --list`.

---

## 2. Choosing the Right Integration Surface

| Surface | Best For | Runtime | Measured Size & Dependencies | Trust & Operational Boundary |
| :--- | :--- | :--- | :--- | :--- |
| **MoonBit Kernel (`datalog/`)** | Embedding directly in MoonBit apps, compilers, or host-enforced `PreToolUse` hooks | `wasm-gc`, `wasm`, `js`, `native` | Bare `wasm-gc --release --strip` (`v0.3.0`, `moonc v1.0.0-rc3+59b6157b9`): `474.8 KB` raw / `182.4 KB` gz9 (`probe_with_typed`); **0 external deps** | Deterministic PDP kernel; host owns I/O, sandboxing, and execution enforcement |
| **Browser Playground** ([Open Online](https://wehhew.github.io/latticelog/playground/?lang=en)) | Zero-install learning, interactive `package-lock.json` / CycloneDX SBOM auditing, SVG `explain()` inspection | Any modern browser (100% client-side, zero upload) | Wasm-GC `452.8 KB` raw / `182.7 KB` gz9 (`v0.3.0`), zero-network probe fallback to minified JS ESM `585.1 KB` raw / `158.1 KB` gz9; **0 CDN requests** | Interactive inspection & counterfactual What-If only |
| **JS/TS SDK (`@latticelog/core`)** ([@latticelog/core@0.3.0](https://www.npmjs.com/package/@latticelog/core) · [`bindings/js/`](https://github.com/wehhew/latticelog/tree/main/bindings/js)) | GitHub Actions SBOM gates, Edge/Workers RBAC middleware, JS/TS agent guards, `.ts`/`.js` AST auditing (`npm install @latticelog/core`) | Node `>= 20.19` (ESM & sync `require`), Bun, Deno, Workers, browsers | Sync JS ESM `601,906 B` raw / `154.9 KiB` gz9; tree-shakable `/wasm` `472,979 B` raw / `184.4 KiB` gz9 (`0 B` of JS bridge in esbuild/Vite/Webpack 5); **0 runtime deps** | JS-layer L1b decision engine (`toctou_protected: false` in guard template); pair with OS/container sandbox for kernel enforcement |
| **MCP Guardrail Server** ([`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp) · [`wehhew/latticelog_mcp@0.2.1`](https://mooncakes.io/docs/wehhew/latticelog_mcp)) | AI coding agents (Claude Desktop, Cursor, OpenSeek `2026-07-28`, Antigravity SEP-1865 UI panel) | Native binary or Wasm via `moonx wehhew/latticelog_mcp@0.2.1` (stdio NDJSON) | `v0.2.1` unstripped `wasm --release` (`moonc v1.0.0-rc3`, `a067213`): `1,845.6 KB` raw / `~557.4 KB` gz9 (incl. `341.9 KB` pure-SVG UI HTML); **0 third-party MoonBit deps** (`wehhew/latticelog@0.2.2` + `moonbitlang/core`) | Default advisory MCP audit & What-If layer (L1a/L1b + post-execution L3 `audit_diff`); hard blocking requires host PEP hook |

---

## 3. Anti-Black-Box Anatomy of Each Shell

### Why `datalog/` Stays Clean

The repository enforces its own invariants using itself (`tools/ci_audit/audit.mbt` + `scripts/ci_self_audit.py`):

- `ForbiddenProdDep` blocks any non-core dependency (and blocks `bigint`/`bench`/`quickcheck` in production `datalog/` code).
- `LatticePurityViolation` guarantees `datalog/lattice/` never imports the root engine.
- `PublishManifestViolation` scans `moon -C datalog package --list` to reject build outputs or sibling directories from leaking into `mooncakes.io` archives.
- `UnexpectedLayerViolation` and `UnexpectedFileCycle` enforce the 0–11 file rank DAG across `datalog/*.mbt`.

### Inside `@latticelog/core` (`bindings/js/`)

1. **Thin 23-export MoonBit bridge (`bindings/js/bridge/`)**: stores live `@latticelog.Engine` instances in a monotonic `Int32` handle map starting at `1` (preventing Wasm `ToInt32(undefined) == 0` collisions and failing with `E017` at handle exhaustion), including `validateProgramDiagnostics` returning multi-diagnostics, optional `plan`, and `decl_spans`.
2. **Strict numeric & JSON round-trip**: `addFacts` normalizes entire batches against the relation schema and calls `load_json_rows` atomically once. Unsafe floats on integer columns (`9007199254740992.0`) and overflowing `BigInt` values on float columns raise `E014`; `float(42)` on an `Int` column raises `E004`; queries encode `Int64` and `Float` losslessly with per-column `colEncodings`, and unpaired UTF-16 surrogates sanitize to `U+FFFD`.
3. **Tree-shakable bundling**: `scripts/build_npm_core.mjs` runs single-pass `esbuild --splitting` across `index`, `proof`, `sarif`, `wasm-node`, `wasm-browser`, `wasm-linear-node`, and `wasm-linear-browser` with `"sideEffects": ["./dist/index.js"]`. Consumers importing `@latticelog/core` get automatic default bridge registration in esbuild, Vite, and Webpack 5, while consumers importing `@latticelog/core/wasm`, `@latticelog/core/wasm-linear`, `@latticelog/core/proof`, or `@latticelog/core/sarif` pull **0 bytes** of `bridge-js.js`. Before fetching or reading Wasm-GC `.wasm`, `assertWasmRuntimeSupported()` runs a 50-byte zero-network probe and rejects unsupported runtimes (such as Node 22 or Safari) with `E_WASM_UNSUPPORTED`.
4. **Universal Zero-Import Linear Wasm (`bindings/wasm-universal/` & `@latticelog/core/wasm-linear`)**: compiles `--target wasm --release --strip` with **`imports: []`** (zero host imports) exporting linear `memory`, `ll_abi_version`, `ll_alloc`, `ll_free`, and `ll_exec` over Perceus-RC-safe pinned `FixedArray[Byte]` / `Bytes` slots and length-prefixed UTF-8 framing (`<= 235 KB` gz9, `0 B` steady-state growth across 1,000 cycles, byte-exact 23-operation parity across JS ESM, Wasm-GC, and Wasm-Linear) — unlocking Node 20/22/24, Cloudflare Workers (`workerd`), Safari, Bun, Deno, and non-JS Wasm hosts alongside draft [`wit/latticelog.wit`](https://github.com/wehhew/latticelog/blob/main/wit/latticelog.wit).
5. **OASIS SARIF 2.1.0 Code Scanning (`@latticelog/core/sarif` & `ci_self_audit.py --sarif`)**: converts `explain()` Proof DAGs into bounded multi-location `codeFlows` (strict OASIS SARIF 2.1.0 §3.38.8 `threadFlowLocation.kinds`, per-hop file/line resolvers, deterministic SHA-256 `partialFingerprints`, and opt-in `includeRawProofDag: false` by default). Wired into `templates/01-github-action-sbom/cli.mjs`, `templates/04-ts-code-audit/cli.mjs`, and `scripts/ci_self_audit.py --sarif` with `FnDef`/`FnCall`/`DocLink` source line side-maps and CI validation against the official OASIS `sarif-schema-2.1.0.json`.
6. **Standalone `latticelog` CLI & Typed Codegen (`tools/cli/` & `tools/codegen/`)**: zero-third-party-dep native CLI (`check`, `eval --format json|table|sarif`, declarative `test`, `explain --format json|mermaid|tree`, `gen --lang moonbit|ts --check`, and persistent `serve-jsonl` stdio JSON-RPC daemon with `fork()` isolation) built for 4 native platforms (`linux-x64`, `linux-arm64`, `darwin-arm64`, `win32-x64` — avoiding async WASI binaries) alongside `moonx` and optional `@latticelog/cli`. `tools/codegen` emits `#derive(Eq, @debug.Debug)` + `retract_key_*` + `explain_*` for MoonBit and strict ES2022 `ValSet`/`IntervalValue` wrappers for TypeScript (both live-compiled in CI across all 17 ecosystem + torture DSLs).
7. **Zero-Dep In-Process LSP & VS Code / Open VSX Extension (`tools/lsp/` & `editors/vscode/`)**: powered directly by `@latticelog/core`'s `validateProgramDiagnostics()`, delivering live `E001–E019` diagnostics with exact UTF-16 `Span.offset` mapping (0 drift on astral emoji), schema/builtin hover (retaining last-known-good `PlanSummary` during mid-edit syntax errors), completion across all 51 builtins and lattice kinds, comment/string-aware go-to-definition, range-filtered token-safe `quickfix` code actions, and spec-compliant JSON-RPC `-32601 MethodNotFound`. Packaged into a deterministic `.vsix` by `scripts/build_vscode_vsix.mjs --test` with zero external runtime dependencies.

### Inside `04-ts-code-audit` (Direct `.ts`/`.js` AST Analysis)

- **Tier A (`tier_a_arch.mjs`)** parses TypeScript/JavaScript directly with `ts.createSourceFile()` (never `ts.preProcessFile()`), loads JSONC `tsconfig.json` `paths` via `ts.readConfigFile` + `ts.parseJsonConfigFileContent`, resolves `.js` → `.ts` and `index.ts`, and excludes `import type`, all-type named imports, and `export type` before emitting `Imports` facts for layer-rank and cycle checking.
- **Tier B (`tier_b_taint.mjs`)** is an independent Datalog program mirroring `tools/analysis_kit`'s label-specific 2-ary `Sanitized(var, label)` so sanitizing `xss` (`escapeHtml`) never suppresses `sqli` alerts. Variables are SSA-versioned per statement (`<file>::<fn>#<var>#<ver>`), preventing post-sink laundering (`let q = req.body.q; db.exec(q); q = escapeSql(q)` still flags `q#0`). *Boundary*: this is single-pass syntactic AST SSA — it does not construct CFG phi-nodes, mutable heap alias graphs, or dynamic dispatch resolution.

### PDP vs. Host PEP in `wehhew/latticelog-mcp`

`latticelog` is a **Policy Decision Point (PDP)**: given structured facts (workspace manifests, symlinks, git state, or diffs), it computes deterministic multi-hop verdicts, minimal Proof DAGs, and isolated `fork()` counterfactuals. Enforcement belongs to the **Policy Enforcement Point (PEP)** — an OS sandbox, container, or host `PreToolUse` hook (as benchmarked in [`wehhew/openseek-guard-bench`](https://github.com/wehhew/openseek-guard-bench)) plus post-execution diff verification (`audit_diff`, L3).

---

## 4. One Shared Datalog Program Across All Surfaces

The exact same policy program validates and runs identically in MoonBit (`Engine::load_program`), the browser Playground, `@latticelog/core` (JS ESM & Wasm-GC), and `latticelog-mcp` — and is live-checked in CI by `scripts/check_doc_codeblocks.py`:

```datalog
rel Dep(consumer: Str, pkg: Str).
rel PublicRelease(pkg: Str).
rel EditedPkg(pkg: Str).
rel ExemptPkg(pkg: Str).

lat BlastHops(edited: Str, pkg: Str; hops: Min<Int>).
rel ReleaseAlert(edited: Str, release_pkg: Str, hops: Int).

BlastHops(p, p; 0) :- EditedPkg(p).
BlastHops(edited, consumer; h + 1) :- BlastHops(edited, dep; h), Dep(consumer, dep).

ReleaseAlert(edited, rel_pkg, h) :-
  BlastHops(edited, rel_pkg; h),
  PublicRelease(rel_pkg),
  not ExemptPkg(edited).
```

- Adding `ExemptPkg("core")` inside `fork()` / `withFork()` tests whether a scoped exemption clears `ReleaseAlert` without mutating the parent engine.
- Calling `explain("ReleaseAlert", ...)` returns the complete causal Proof DAG from `EditedPkg` through every `Dep` hop and the `NegatedAbsence` of `ExemptPkg`.

---

## 5. 15-Minute Codebase Tour

Read these 5 entry files in order to build a complete mental model of the repository:

1. [`datalog/pkg.generated.mbti`](https://github.com/wehhew/latticelog/blob/main/datalog/pkg.generated.mbti) — Frozen public ABI of `wehhew/latticelog` (all types, `Engine` methods, `#non_exhaustive` enums).
2. [`datalog/engine.mbt`](https://github.com/wehhew/latticelog/blob/main/datalog/engine.mbt) — `Engine` state ownership (`ValTable`, tables, epochs, `ProofArena`, `fork()`, `clear_derived()`, `reset()`).
3. [`datalog/e006.mbt`](https://github.com/wehhew/latticelog/blob/main/datalog/e006.mbt) — Static two-pass monotonicity & stratification checker preventing non-confluent recursive lattice reads.
4. [`bindings/js/bridge/bridge.mbt`](https://github.com/wehhew/latticelog/blob/main/bindings/js/bridge/bridge.mbt) — Canonical example of wrapping `wehhew/latticelog` as a zero-dep `foreign_library` for JS ESM + Wasm-GC.
5. [`tools/ci_audit/audit.mbt`](https://github.com/wehhew/latticelog/blob/main/tools/ci_audit/audit.mbt) — Dogfooded Lattice Datalog program enforcing repository architecture, package purity, and bilingual doc parity.

### Non-Negotiable Repository Invariants

- **Zero external dependencies in `datalog/`** and zero coupling from `datalog/lattice/` back to root `datalog/`.
- **4-target determinism**: fixed-seed hashing, canonical sorting, integer-indexed arenas (no Perceus RC cycles).
- **Strict verification parity**: every PR validates 4 targets (`wasm-gc`, `wasm`, `js`, `native`), dual-backend JS/Wasm-GC SDK parity, 64-bit Soufflé + pure-Python lattice differential oracles, live `.dl` doc codeblocks, version sync, and Wasm-GC binary size budgets.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md) *(you are here)*
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
