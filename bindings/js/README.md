# `@latticelog/core`

Zero-runtime-dependency **Lattice Datalog** engine for Node.js, Bun, Deno, Cloudflare Workers, and browsers—compiled from pure MoonBit 1.0 (`wehhew/latticelog`).

- **Monotone fixed-point evaluation** over 9 built-in lattices (`Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`, `BoolAnd`, `SetUnion`, `Flat<T>`, `Interval` with threshold widening & bounded narrowing) + stratified `not` and aggregates.
- **Static `E006` loop-safety** at program load time (`validateProgram` / `loadProgram`).
- **Why-Provenance DAGs** (`explain()`) with all 6 proof node kinds (`EdbFact`, `RuleDerivation`, `LatticeJoin`, `Widened`, `Narrowed`, `NegatedAbsence`).
- **Isolated counterfactual What-If** via deep `fork()`.
- **Synchronous zero-setup JS ESM default** (`@latticelog/core`) + **optional Wasm-GC acceleration** (`@latticelog/core/wasm`).

## Quick Start (Synchronous JS ESM)

Works immediately in Node.js 18+, Bun, Deno, Cloudflare Workers, and all browsers—zero async init, zero runtime dependencies:

```ts
import { LatticeEngine, validateProgram } from '@latticelog/core';

const dsl = `
  rel Edge(src: Str, dst: Str, ms: Int).
  lat Shortest(node: Str; best: Min<Int>).
  Shortest("gateway"; 0).
  Shortest(dst; d + ms) :- Shortest(src; d), Edge(src, dst, ms).
`;

const plan = validateProgram(dsl);
console.log(plan.strata);

const engine = new LatticeEngine({ enableProvenance: true });
try {
  engine.loadProgram(dsl);
  engine.loadJsonRows('Edge', [
    { src: 'gateway', dst: 'auth', ms: 12 },
    { src: 'auth', dst: 'db', ms: 18 },
    { src: 'gateway', dst: 'db', ms: 50 },
  ]);
  const stats = engine.run();
  const rows = engine.query<{ node: string; best: number }>('Shortest', {
    intEncoding: 'number',
  });
  const proof = engine.explain('Shortest', ['db']);
  console.log({ stats, rows, rootProof: proof?.root });
} finally {
  engine.close();
}
```

## Optional Wasm-GC Backend (`@latticelog/core/wasm`)

On runtimes supporting Wasm-GC + `wasm:js-string` builtins (Node.js 24+, Chrome 130+, Firefox 134+, Edge 130+), you can opt into the ~181 KB gzip (453.5 KB raw) Wasm-GC module with identical semantics:

```ts
import { isWasmGcSupported, createWasmEngine } from '@latticelog/core/wasm';
import { LatticeEngine } from '@latticelog/core';

const engine = (await isWasmGcSupported())
  ? await createWasmEngine({ enableProvenance: true })
  : new LatticeEngine({ enableProvenance: true });
```

For Cloudflare Workers or custom bundlers, pass a pre-loaded `ArrayBuffer`, `Uint8Array`, or `WebAssembly.Module` (compiled with `WASM_COMPILE_OPTIONS`) directly to `loadWasmRuntime(source)` / `createWasmEngine(config, source)`.

## Selective JSON Shredding (`@latticelog/core/shred`)

Project arbitrary nested JSON documents (CycloneDX SBOMs, Kubernetes manifests, lockfiles) directly into Datalog tables without writing glue loops:

```ts
import { shredSpec, shredRule, step, expr } from '@latticelog/core/shred';

const spec = shredSpec([
  shredRule()
    .path(step.field('components'), step.eachElem())
    .bind('ref', expr.field('bom-ref'))
    .child(
      shredRule()
        .path(step.field('licenses'), step.eachElem())
        .rel('PkgLic')
        .cols(
          expr.ctx('ref'),
          expr.coalesce(
            expr.path('license', 'id'),
            expr.path('license', 'name'),
            expr.const('NOASSERTION'),
          ),
        )
        .optional(),
    ),
]);
```

## Resource Management & Counterfactual `fork()`

Every `LatticeEngine` holds a monotonic handle in the engine handle table. Always release handles with `try { ... } finally { engine.close(); }` or TypeScript 5.2+ Explicit Resource Management (`using engine = new LatticeEngine()`). A `FinalizationRegistry` acts as a GC safety net.

```ts
const branch = engine.fork();
try {
  branch.retractKey('Edge', ['gateway', 'auth', 12]);
  branch.run();
  // Parent `engine` tables & proofs are untouched!
} finally {
  branch.close();
}
```

## Included Runnable Templates (`examples/`)

1. **`examples/sbom-gate/index.mjs`** — CycloneDX 1.5 JSON shredding → transitive CVE & copyleft license gate + `explain()` Proof DAG + `fork()` What-If VEX exemption.
2. **`examples/rbac-middleware/index.mjs`** — Web-standard `Request` RBAC policy evaluator (transitive role inheritance + stratified `not ExplicitDeny` + proof audit).
3. **`examples/agent-tool-guard/index.mjs`** — Deterministic `PreToolUse`-style JSON event guardrail catching 2-hop symlink secret escapes and transitive release-package blast radius.

## Links

- Documentation: https://wehhew.github.io/latticelog/
- Live Browser Playground: https://wehhew.github.io/latticelog/playground/
- Core MoonBit Repository: https://github.com/wehhew/latticelog
