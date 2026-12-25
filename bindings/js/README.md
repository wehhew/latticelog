# `@latticelog/core`

Zero-runtime-dependency **Lattice Datalog** engine for Node.js, Bun, Deno, Cloudflare Workers, and browsers — compiled from pure MoonBit 1.0 (`wehhew/latticelog@0.2.2`).

- **Monotone fixed-point evaluation** over 9 built-in lattices (`Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`, `BoolAnd`, `SetUnion`, `Flat<T>`, `Interval` with threshold widening & bounded narrowing), stratified `not`, and 6 aggregates.
- **Static `E006` loop-safety checking** at program load time (`validateProgram` / `engine.loadProgram`).
- **Why-Provenance DAGs** (`engine.explain()`) with all 6 proof node kinds (`EdbFact`, `RuleDerivation`, `LatticeJoin`, `Widened`, `Narrowed`, `NegatedAbsence`) plus zero-dep tree/summary helpers (`@latticelog/core/proof`).
- **Isolated counterfactual What-If** via `engine.withFork(...)` / `engine.withForkAsync(...)` / `engine.fork()`.
- **Synchronous zero-setup JS ESM default** (`@latticelog/core`, including Node `>= 20.19` sync `require()` with zero top-level `await`) + **tree-shakable optional Wasm-GC acceleration** (`@latticelog/core/wasm`).

---

## Subpath Exports & Bundle Sizes

Measured on `v0.2.2` (`moonc v1.0.0-rc3`, `esbuild@0.28.2`, pure `ES2022` `.d.ts` with `types: []` and `skipLibCheck: false`):

| Entrypoint | Purpose | Measured Output Size | Tree-Shakes `bridge-js.js`? |
| :--- | :--- | :--- | :---: |
| `@latticelog/core` | Default synchronous JS ESM engine (`Engine`, `validateProgram`, value helpers, `ShredSpec` builders) | `dist/bridge-js.js` `601,906 B` (`587.8 KiB`) raw / **`154.9 KiB` gz9** | Uses JS bridge |
| `@latticelog/core/wasm` | Optional Wasm-GC runtime (`supportsWasmRuntime`, `loadWasmRuntime`, `createWasmEngine`, shared `Engine` class) | `dist/latticelog_core.wasm` `472,979 B` (`461.9 KiB`) raw / **`184.4 KiB` gz9** + `~15–19.5 KB` JS wrapper | **Yes** (`0 B` of `bridge-js.js` in esbuild, Vite, Webpack 5) |
| `@latticelog/core/proof` | Pure JS Proof DAG traversal, leaf extraction, and tree/summary formatters | `~2.6–3.5 KB` bundled | **Yes** (`0 B` of `bridge-js.js`) |
| `@latticelog/core/latticelog.wasm` | Raw `.wasm` asset export for custom bundler / Workers static Wasm imports | `472,979 B` (`461.9 KiB`) | Asset only |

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
| **Cloudflare Workers (`workerd`)** | Supported | Supported via static `.wasm` `WebAssembly.Module` import |

```ts
import { Engine } from "@latticelog/core";
import { loadWasmRuntime, supportsWasmRuntime } from "@latticelog/core/wasm";

const engine = supportsWasmRuntime()
  ? (await loadWasmRuntime()).createEngine({ enableProvenance: true })
  : new Engine({ enableProvenance: true });
```

On browsers or Cloudflare Workers (where the `browser` / `workerd` export condition resolves to `dist/wasm-browser.js` with zero `node:*` imports), pass a `URL`, `Response`, `ArrayBuffer`, `Uint8Array`, or pre-compiled `WebAssembly.Module` to `loadWasmRuntime(source)`.

---

## Selective JSON Shredding (`shredSpec` / `loadJsonShred`)

Project nested JSON documents (CycloneDX SBOMs, manifests, lockfiles) directly into Datalog tables inside the engine:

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
]);
```

---

## Lossless Numeric & Value Helpers

- **`int(n)` / `BigInt`**: strict RFC 8259 exact `Int64` (out-of-range unsafe floats like `9007199254740992.0` throw `DatalogError("E014")` instead of silently rounding).
- **`float(n)`**: disambiguates exact JS numbers (`float(42)`) as Datalog `Float` (rejected on `Int` columns with `E004`; large `BigInt` values exceeding `±(2^53 - 1)` on `Float` columns throw `E014`).
- **`interval(lo, hi)`**, **`intervalEmpty()`**, **`valSet([...])`**, **`top()`**, **`custom(tag, hex)`**: lossless round-trip across `addFact`, `addFacts`, and `query`.
- **`query(rel, { intEncoding: "bigint" | "string" | "number", colEncodings })`**: per-column `Int64` decoding with safe-integer checks.

---

## Included Production Templates (`templates/`)

All 4 templates live under [`bindings/js/templates/`](https://github.com/wehhew/latticelog/tree/main/bindings/js/templates) with runnable `node --test` suites:

1. **`templates/01-github-action-sbom/`** — `package-lock.json` v2/v3 normalizer (`link: true` workspaces, `peerDependenciesMeta.optional`, SPDX `OR`/`AND`/`WITH`) via `loadJsonRows`, CycloneDX 1.4/1.5 via `loadJsonShred`, OSV advisories, `withFork` VEX What-If simulation, and GitHub Step Summary Markdown output.
2. **`templates/02-edge-rbac-middleware/`** — Dual-engine Edge RBAC + ABAC middleware (`hotBase` with `enableProvenance: false` + `auditBase` with `enableProvenance: true`), positive `Deny` derivation yielding non-empty 403 Proof DAGs with `NegatedAbsence` (zero `E019`), and `withFork` ABAC overrides.
3. **`templates/03-agent-tool-guard/`** — `SnapshotGuardSession` with manifest write-invalidation (explicitly disposing superseded bases), backslash/POSIX/control-char/case-variant secret path checks, 2-hop symlink escape & transitive release blast radius rules, `withFork` remediation hints, and honest L1b `toctou_protected: false` disclosure.
4. **`templates/04-ts-code-audit/`** — Direct `.ts`/`.js` AST static analyzer (peer dependency: `typescript`):
   - **Tier A (`tier_a_arch.mjs`)**: pure `ts.createSourceFile()` AST traversal (never `ts.preProcessFile()`), JSONC `tsconfig.json` `paths` via `ts.readConfigFile` + `ts.parseJsonConfigFileContent`, `.js -> .ts` & `index.ts` resolution, strict exclusion of `import type` / all-type named imports / `export type`, catching layer violations and cycles with `explain()` Proof DAGs.
   - **Tier B (`tier_b_taint.mjs`)**: independent DSL extending `tools/analysis_kit` to label-specific 2-ary `Sanitized(var, label)`, syntactic AST SSA (`<file>::<fn>#<var>#<ver>`) preventing post-sink laundering (`let q = req.body.q; db.exec(q); q = escapeSql(q)`), destructuring/template/inter-procedural `CallArg` flow, exact sink line numbers, and `withFork` sanitizer What-If.

---

## Links

- Documentation: https://wehhew.github.io/latticelog/
- Live Browser Playground: https://wehhew.github.io/latticelog/playground/
- Core MoonBit Repository: https://github.com/wehhew/latticelog
