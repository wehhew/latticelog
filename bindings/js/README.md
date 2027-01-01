# `@latticelog/core`

Zero-runtime-dependency **Lattice Datalog** engine for Node.js, Bun, Deno, Cloudflare Workers, and browsers — package `0.3.0` (`VERSION`) compiled from pure MoonBit 1.0 kernel `wehhew/latticelog@0.3.0` (`version()`).

- **Monotone fixed-point evaluation** over 9 built-in lattices (`Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`, `BoolAnd`, `SetUnion`, `Flat<T>`, `Interval` with threshold widening & bounded narrowing), stratified `not`, and 6 aggregates.
- **Static `E006` loop-safety & multi-diagnostic checking** at program load time (`validateProgram` / `validateProgramWith` / `validateProgramDiagnostics` / `engine.loadProgram`).
- **Why-Provenance DAGs** (`engine.explain()`) with all 6 proof node kinds (`EdbFact`, `RuleDerivation`, `LatticeJoin`, `Widened`, `Narrowed`, `NegatedAbsence`) plus zero-dep tree/summary helpers (`@latticelog/core/proof`).
- **Isolated counterfactual What-If** via `engine.withFork(...)` / `engine.withForkAsync(...)` / `engine.fork()`.
- **Synchronous zero-setup JS ESM default** (`@latticelog/core`, including Node `>= 20.19` sync `require()` with zero top-level `await`) + **tree-shakable optional Wasm-GC acceleration** (`@latticelog/core/wasm`).

---

## Subpath Exports & Bundle Sizes

Measured on `@latticelog/core@0.2.4` / `wehhew/latticelog@0.2.2` (`moonc v1.0.0-rc3`, `esbuild@0.28.2`, pure `ES2022` `.d.ts` with `types: []` and `skipLibCheck: false`):

| Entrypoint | Purpose | Measured Output Size | Tree-Shakes `bridge-js.js`? |
| :--- | :--- | :--- | :---: |
| `@latticelog/core` | Default synchronous JS ESM engine (`Engine`, `validateProgram`, `validateProgramDiagnostics`, value helpers, `ShredSpec` builders) | `dist/bridge-js.js` `~619 KiB` raw / **`~164 KiB` gz9** | Uses JS bridge |
| `@latticelog/core/wasm` | Optional Wasm-GC runtime (`supportsWasmRuntime`, `loadWasmRuntime`, `createWasmEngine`, shared `Engine` class) | `dist/latticelog_core.wasm` `~475 KiB` raw / **`~189 KiB` gz9** + `~15–21 KiB` JS wrapper | **Yes** (`0 B` of `bridge-js.js` in esbuild, Vite, Webpack 5) |
| `@latticelog/core/wasm-linear` | Universal zero-import linear Wasm 1.0 MVP runtime (`supportsWasmLinearRuntime`, `loadWasmLinearRuntime`, `createWasmLinearEngine`) for Node 20/22/24, Cloudflare Workers, Safari, Bun, Deno | `dist/latticelog_universal.wasm` `<= 235 KB` gz9 (`imports: []`, 23 opcodes) | **Yes** (`0 B` of `bridge-js.js` in esbuild, Vite, Webpack 5) |
| `@latticelog/core/proof` | Pure JS Proof DAG traversal, leaf extraction, and tree/summary formatters | `~2.7–3.6 KB` bundled | **Yes** (`0 B` of `bridge-js.js`) |
| `@latticelog/core/sarif` | Zero-dep OASIS SARIF 2.1.0 exporter mapping bounded `ProofDag`s to multi-location `codeFlows` (strict §3.38.8 `kinds`, SHA-256 `partialFingerprints`, opt-in raw `proofDag`) | `~14.6–20.9 KB` bundled | **Yes** (`0 B` of `bridge-js.js`) |
| `@latticelog/core/latticelog.wasm` | Raw Wasm-GC `.wasm` asset export for custom bundlers or explicit byte loading (`ArrayBuffer` / `Response` / `URL`; see Workers caveat below) | `~473–485 KB` raw | Asset only |
| `@latticelog/core/latticelog-universal.wasm` | Zero-import (`imports: []`) linear Wasm 1.0 asset export (`ll_abi_version` / `ll_alloc` / `ll_free` / `ll_exec`) for Cloudflare Workers, Safari, Python (`wasmtime`), Go (`wazero`), and Rust | `<= 235 KB` gz9 | Asset only |

---

## Install

```bash
npm install @latticelog/core
```

---

## Quick Start (Synchronous JS ESM)

Works immediately in Node.js `>= 20.19` (ESM or sync `createRequire`), Bun, Deno, Cloudflare Workers, and all modern browsers with **zero async initialization** and **zero runtime dependencies**:

```ts
import { Engine, validateProgram } from "@latticelog/core";
import { summarizeProofDag } from "@latticelog/core/proof";

const dsl = `
  rel Edge(src: Str, dst: Str, ms: Int).
  lat Shortest(node: Str; best: Min<Int>).
  Shortest("gateway"; 0).
  Shortest(dst; d + ms) :- Shortest(src; d), Edge(src, dst, ms).
`;

const plan = validateProgram(dsl);
console.log(plan.strata);

const engine = new Engine({ enableProvenance: true });
try {
  engine.loadProgram(dsl);
  engine.addFacts("Edge", [
    ["gateway", "auth", 12],
    ["auth", "db", 18],
    ["gateway", "db", 50],
  ]);
  const stats = engine.run();
  const rows = engine.query("Shortest", { intEncoding: "number" });
  const proof = engine.explain("Shortest", ["db"]);
  console.log({ stats, rows, summary: proof ? summarizeProofDag(proof) : null });
} finally {
  engine.dispose();
}
```

### Explicit Resource Management (`using`) & Counterfactual `withFork`

`Engine` implements `[Symbol.dispose]()` (compiling cleanly under TypeScript `lib: ["ES2022", "ESNext.Disposable"]`) alongside a `FinalizationRegistry` safety net:

```ts
import { Engine } from "@latticelog/core";

using base = new Engine({ enableProvenance: true });
base.loadProgram(`
  rel Edge(u: Str, v: Str, w: Int).
  lat Dist(n: Str; d: Min<Int>).
  Dist("a"; 0).
  Dist(v; d + w) :- Dist(u; d), Edge(u, v, w).
`);
base.addFacts("Edge", [["a", "b", 10], ["b", "c", 10]]);
base.run();

const whatIf = base.withFork((branch) => {
  branch.addFact("Edge", ["a", "c", 3]);
  branch.run();
  return branch.query("Dist", { intEncoding: "number" });
});
// `base` tables and proofs remain untouched!
```

---

## Optional Wasm-GC Backend (`@latticelog/core/wasm`)

`@latticelog/core/wasm` uses WebAssembly GC + `wasm:js-string` builtins and returns `Engine` instances sharing the exact same `Engine` prototype (`wasmEngine instanceof Engine === true`) with **100% byte-exact parity** against the JS ESM backend:

| Runtime | JS ESM (`@latticelog/core`) | Wasm-GC (`@latticelog/core/wasm`) |
| :--- | :---: | :---: |
| **Node.js 24+** | Supported (sync ESM & `require`) | **Supported** (`supportsWasmRuntime() === true`) |
| **Node.js 20.19 – 22.x** | Supported (sync ESM & `require`) | Graceful fallback (`supportsWasmRuntime() === false`) |
| **Chrome / Edge 130+** | Supported | **Supported** |
| **Firefox 134+** | Supported | **Supported** |
| **Safari / WebKit** | Supported | Probe returns `false` before network fetch (0 wasted `.wasm` bytes) |
| **Cloudflare Workers (`workerd`)** | **Supported** (zero Wasm-GC setup; recommended default) | Requires `js-string` builtins compile options (see caveat below) |

```ts
import { Engine } from "@latticelog/core";
import { loadWasmRuntime, supportsWasmRuntime } from "@latticelog/core/wasm";

const engine = supportsWasmRuntime()
  ? (await loadWasmRuntime()).createEngine({ enableProvenance: true })
  : new Engine({ enableProvenance: true });
```

On **Cloudflare Workers (`workerd`)**, the synchronous JS ESM default (`@latticelog/core`) works out-of-the-box with zero Wasm-GC setup and zero `node:*` imports.

On browsers or edge runtimes (where the `browser` / `workerd` export condition resolves to `dist/wasm-browser.js` with zero `node:*` imports), pass a `URL`, `Response`, `Promise<Response>`, `ArrayBuffer`, `Uint8Array`, or pre-compiled `WebAssembly.Module` to `loadWasmRuntime(source)`:

- Passing `ArrayBuffer`, `Uint8Array`, `Response`, `Promise<Response>`, or `URL` compiles the `.wasm` bytes with `{ builtins: ["js-string"], importedStringConstants: "_" }` automatically (using `WebAssembly.instantiateStreaming` for streamable `Response` objects with automatic `arrayBuffer()` fallback).
- `createWasmEngine(config)` caches the default compiled `WasmRuntime` when no explicit `source` is provided, avoiding repeated Wasm compilation across requests.
- **Strict-CSP & pre-compiled `WebAssembly.Module`**: passing a pre-compiled `WebAssembly.Module` bypasses the dynamic `supportsWasmRuntime()` probe (and CSP `CompileError`s never poison `cachedSupport`), enabling strict-CSP hosts without `'wasm-unsafe-eval'`. Pre-compiled modules must still have been compiled with `{ builtins: ["js-string"], importedStringConstants: "_" }`; otherwise `loadWasmRuntime()` rejects with `DatalogError` (`code: "E_WASM_UNSUPPORTED"`, `kind: "WasmUnsupported"`). Calling `new Engine()` from `@latticelog/core/wasm` without async initialization throws `code: "E_WASM_INIT_REQUIRED"` (`kind: "WasmInitRequired"`). Where static `.wasm` imports do not support `js-string` builtins (such as current Cloudflare Workers or Safari), use `@latticelog/core/wasm-linear` or the synchronous `@latticelog/core` JS ESM entrypoint.

## Universal Zero-Import Linear Wasm (`@latticelog/core/wasm-linear`)

`@latticelog/core/wasm-linear` runs standard WebAssembly 1.0 MVP (`imports: []`, compiled from `bindings/wasm-universal/` with `--target wasm --release --strip`, `<= 235 KB` gz9) — requiring **zero `js-string` builtins** and working identically across **Node.js 20/22/24, Cloudflare Workers (`workerd`), Safari, Chrome, Firefox, Bun, and Deno** with 100% byte-exact parity against JS ESM and Wasm-GC:

```ts
import { createWasmLinearEngine, loadWasmLinearRuntime } from "@latticelog/core/wasm-linear";

const engine = await createWasmLinearEngine({ enableProvenance: true });
try {
  engine.loadProgram("rel Edge(a: Str, b: Str). rel Reach(a: Str, b: Str). Reach(a, b) :- Edge(a, b). Reach(a, c) :- Reach(a, b), Edge(b, c).");
  engine.addFacts("Edge", [["a", "b"], ["b", "c"]]);
  engine.run();
  console.log(engine.query("Reach"));
} finally {
  engine.dispose();
}
```

On Cloudflare Workers or strict-CSP hosts, pass a static `WebAssembly.Module` import (`import wasmMod from "@latticelog/core/latticelog-universal.wasm"`) directly to `loadWasmLinearRuntime(wasmMod)` or `createWasmLinearEngine(config, wasmMod)`.

---

## Why-Provenance Inspection (`@latticelog/core/proof`)

`@latticelog/core/proof` is a standalone, pure-JS inspection and formatting toolkit (`0 B` of engine code) for `ProofDag` objects returned by `engine.explain()` across all 6 kernel node kinds (`EdbFact`, `RuleDerivation`, `LatticeJoin`, `Widened`, `Narrowed`, `NegatedAbsence`):

```text
engine.explain(rel, key) -> ProofDag { version, root, nodes }
  ├─ formatProofNodeLine(id, node)  -> single-line label for any of the 6 ProofNode variants
  ├─ formatProofTree(dag)           -> indented causal tree from dag.root to base EdbFact leaves
  ├─ summarizeProofDag(dag)         -> "<root line> (<N> nodes, <M> base facts)"
  └─ collectProofLeaves / findProofNodes / countProofNodesByType
```

```ts
import { Engine } from "@latticelog/core";
import {
  countProofNodesByType,
  formatProofTree,
  summarizeProofDag,
} from "@latticelog/core/proof";

using engine = new Engine({
  enableProvenance: true,
  widenDelay: 2,
  narrowIterations: 4,
  widenThresholds: [0, 64, 1024],
});
engine.loadProgram(`
  lat Bag(k: Str; s: SetUnion).
  lat Counter(name: Str; r: Interval).
  Bag("k"; set[1]).
  Bag("k"; set[2]).
  Counter("i"; iv(0, 0)).
  Counter("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Counter("i"; r).
`);
engine.run();

const bagDag = engine.explain("Bag", ["k"]);
const ctrDag = engine.explain("Counter", ["i"]);
if (bagDag && ctrDag) {
  console.log(summarizeProofDag(bagDag));      // #2 [LatticeJoin] Bag(k; {1, 2}) (3 nodes, 2 base facts)
  console.log(countProofNodesByType(ctrDag));  // { EdbFact, RuleDerivation, LatticeJoin, Widened, Narrowed }
  console.log(formatProofTree(ctrDag));        // #... [Narrowed] Counter(i): [0, 1024] -> [0, 100]
}
```

---

## Selective JSON Shredding (`shredSpec` / `loadJsonShred`)

Project nested JSON documents (CycloneDX SBOMs, manifests, lockfiles) directly into Datalog tables inside the engine using the **canonical `ShredSpec` v1 JSON wire schema** (shared verbatim with `wehhew/latticelog-mcp`):

- Builders (`shredStep`, `shredExpr`, `shredRule`, `shredSpec`) and `engine.loadJsonShred()` enforce strict keys, reject explicit `null` on optional typed fields (`E013`), validate `Int32` ranges (`E013`/`E014`), and harmonize depth/node caps with `datalog/` (`depth <= 64`, `rules <= 4,096`, per-expression nodes `<= 4,096`, spec-wide expression nodes `<= 65,536` -> `E017 ResourceLimitExceeded`).
- Full normative wire reference & `CYCLONEDX_SHRED_SPEC` golden fixture: [Provenance, JSON & FromRow Guide](https://wehhew.github.io/latticelog/guides/04-provenance-json-rowview/).

```ts
import { Engine, shredExpr, shredRule, shredSpec, shredStep } from "@latticelog/core";

const spec = shredSpec([
  shredRule({
    path: [shredStep.field("components"), shredStep.eachElem()],
    bind: [["ref", shredExpr.field("bom-ref")]],
    children: [
      shredRule({
        rel: "PkgLic",
        path: [shredStep.field("licenses"), shredStep.eachElem()],
        cols: [
          shredExpr.ctx("ref"),
          shredExpr.coalesce([
            shredExpr.field("expression"),
            shredExpr.path(["license", "id"]),
            shredExpr.constVal("UNKNOWN"),
          ]),
        ],
        optional: true,
      }),
    ],
    optional: true,
  }),
], 64);
```

---

## Lossless Numeric & Value Helpers

- **`int(n)` / `BigInt`**: strict RFC 8259 exact `Int64` (out-of-range unsafe floats like `9007199254740992.0` throw `DatalogError("E014")` instead of silently rounding).
- **`float(n)`**: disambiguates exact JS numbers (`float(42)`) as Datalog `Float` (rejected on `Int` columns with `E004`; large `BigInt` values exceeding `±(2^53 - 1)` on `Float` columns throw `E014`).
- **`interval(lo, hi)`**, **`intervalEmpty()`**, **`valSet([...])`**, **`top()`**, **`custom(tag, hex)`**: lossless round-trip across `addFact`, `addFacts`, and `query`.
- **`query(rel, { intEncoding: "bigint" | "string" | "number", colEncodings })`**: per-column `Int64` decoding with safe-integer checks.
- **`queryJsonRaw(rel, { intEncoding, colEncodings })`**: returns the raw RFC 8259 JSON array string directly from the bridge (defaulting to `'string'` integer encoding), skipping `JSON.parse()` and JS value hydration.
- **`validateProgramWith(src, { customLattices, customFns })`**: statically validates programs referencing custom lattices or custom functions without needing runtime closures.
- **`validateProgramDiagnostics(src, options?)`**: returns a multi-diagnostic `DiagnosticReport` (`diagnostics`, `decl_spans`, and optional `plan` when valid) for IDE/LSP and CI tooling across JS ESM, Wasm-GC, and Universal Linear Wasm.
- **Web Worker / `structuredClone` helpers**: use `err.toJSON()` + `DatalogError.fromJSON(raw)` to transport structured `DatalogError` fields (`code`, `kind`, `span`, `hint`, `diagnostic`) across `postMessage()`, and `reviveDatalogValue(raw)` to recursively restore all 5 `DatalogValue` symbol brands and `ValSet[Symbol.iterator]` after `structuredClone()`.

---

## OASIS SARIF 2.1.0 Export (`@latticelog/core/sarif`)

`@latticelog/core/sarif` is a zero-runtime-dependency, tree-shakable exporter (`0 B` of `bridge-js.js`) that maps Datalog findings and Why-Provenance `ProofDag`s into OASIS SARIF 2.1.0 reports ready for GitHub Code Scanning (`github/codeql-action/upload-sarif@v3`):

- **Strict OASIS SARIF 2.1.0 §3.38.8 `kinds`**: `threadFlowLocation.kinds` only ever emits the 22 standard vocabulary values (`acquire`, `branch`, `call`, `caution`, `danger`, `false`, `function`, `taint`, `value`, etc.); ad-hoc values are stripped automatically.
- **Per-hop file/line resolution**: pass a `resolveNodeLocation(node, nodeId, ctx)` callback to map every intermediate `EdbFact` / `RuleDerivation` / `NegatedAbsence` step to its own artifact URI and 1-based line number (return `null` to omit internal helper nodes).
- **Bounded `codeFlows` & opt-in raw `proofDag`**: `maxHops` (default `32`) and `maxFlows` (default `4`) prevent exponential blowup on diamond DAGs while preserving origin & sink endpoints; raw `properties.proofDag` defaults to **`false`** (`includeRawProofDag: false`) to prevent report bloat.
- **Deterministic `partialFingerprints`**: pure-JS SHA-256 over canonical length-prefixed key tuples (zero `node:crypto` dependency — works in browsers, Workers, and Node).

```ts
import { buildSarifReport, serializeSarifReport } from "@latticelog/core/sarif";

const sarif = buildSarifReport({
  tool: { name: "my-auditor", semanticVersion: "1.0.0" },
  findings: [
    {
      ruleId: "LL-SQLI",
      level: "error",
      message: "Unsanitized input reaches pool.query()",
      location: { uri: "src/db.ts", startLine: 22 },
      proofDag: dag,
      resolveNodeLocation: (node) =>
        node.type === "EdbFact" && node.rel === "Source"
          ? { uri: String(node.key[1]), startLine: Number(node.key[2]), kinds: ["taint", "acquire"] }
          : undefined,
    },
  ],
  maxHops: 32,
  maxFlows: 4,
  includeRawProofDag: false,
});
console.log(serializeSarifReport(sarif));
```

---

## Included Production Templates (`templates/`)

All 4 templates live under [`bindings/js/templates/`](https://github.com/wehhew/latticelog/tree/main/bindings/js/templates) with runnable `node --test` suites:

1. **`templates/01-github-action-sbom/`** — `package-lock.json` v2/v3 normalizer (`link: true` workspaces, `peerDependenciesMeta.optional`, SPDX `OR`/`AND`/`WITH`) via `loadJsonRows`, CycloneDX 1.4/1.5 via `loadJsonShred`, OSV advisories, `withFork` VEX What-If simulation, GitHub Step Summary Markdown, and **`cli.mjs --sarif`** outputting per-hop multi-manifest OASIS SARIF 2.1.0.
2. **`templates/02-edge-rbac-middleware/`** — Dual-engine Edge RBAC + ABAC middleware (`hotBase` with `enableProvenance: false` + `auditBase` with `enableProvenance: true`), positive `Deny` derivation yielding non-empty 403 Proof DAGs with `NegatedAbsence` (zero `E019`), and `withFork` ABAC overrides.
3. **`templates/03-agent-tool-guard/`** — `SnapshotGuardSession` with manifest write-invalidation (explicitly disposing superseded bases), backslash/POSIX/control-char/case-variant secret path checks, 2-hop symlink escape & transitive release blast radius rules, `withFork` remediation hints, and honest L1b `toctou_protected: false` disclosure.
4. **`templates/04-ts-code-audit/`** — Direct `.ts`/`.js` AST static analyzer (peer dependency: `typescript`) with **`cli.mjs --sarif`** emitting multi-file per-hop SARIF 2.1.0 `codeFlows`:
   - **Tier A (`tier_a_arch.mjs`)**: pure `ts.createSourceFile()` AST traversal (never `ts.preProcessFile()`), JSONC `tsconfig.json` `paths` via `ts.readConfigFile` + `ts.parseJsonConfigFileContent`, `.js -> .ts` & `index.ts` resolution, strict exclusion of `import type` / all-type named imports / `export type`, catching layer violations and cycles with `explain()` Proof DAGs.
   - **Tier B (`tier_b_taint.mjs`)**: independent DSL extending `tools/analysis_kit` to label-specific 2-ary `Sanitized(var, label)`, syntactic AST SSA (`<file>::<fn>#<var>#<ver>`) preventing post-sink laundering (`let q = req.body.q; db.exec(q); q = escapeSql(q)`), destructuring/template/inter-procedural `CallArg` flow, exact per-hop source file/line tracking, and `withFork` sanitizer What-If.

---

## Links

- npm Package: https://www.npmjs.com/package/@latticelog/core
- Documentation: https://wehhew.github.io/latticelog/
- Live Browser Playground: https://wehhew.github.io/latticelog/playground/
- Core MoonBit Repository: https://github.com/wehhew/latticelog
