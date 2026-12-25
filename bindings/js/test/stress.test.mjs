import assert from "node:assert/strict";
import test from "node:test";
import { performance } from "node:perf_hooks";

import { Engine } from "../dist/index.js";
import * as wasmMod from "../dist/wasm-node.js";

const REQUIRE_WASM = process.env.LATTICELOG_REQUIRE_WASM === "1";
const WASM_SUPPORTED = wasmMod.supportsWasmRuntime();
const MIB = 1024 * 1024;
const ITERATIONS = 1000;

const STRESS_DSL = `
  rel Edge(u: Str, v: Str, w: Int).
  lat Dist(n: Str; best: Min<Int>).
  rel Reach(u: Str, v: Str).

  Dist("root"; 0).
  Dist(v; d + w) :- Dist(u; d), Edge(u, v, w).
  Reach(u, v) :- Edge(u, v, _).
  Reach(u, w) :- Reach(u, v), Edge(v, w, _).
`;

const BASE_EDGES = [
  ["root", "a", 2],
  ["a", "b", 3],
  ["b", "c", 4],
  ["c", "d", 5],
  ["root", "c", 12],
];

const BACKENDS = [
  {
    label: "js-esm",
    createEngine: (cfg) => new Engine(cfg),
  },
];

if (WASM_SUPPORTED) {
  const rt = await wasmMod.loadWasmRuntime();
  BACKENDS.push({
    label: "wasm-gc",
    createEngine: (cfg) => rt.createEngine(cfg),
  });
} else if (REQUIRE_WASM) {
  throw new Error(
    `LATTICELOG_REQUIRE_WASM=1 set, but supportsWasmRuntime() is false on Node ${process.version}`,
  );
}

function sampleMemory() {
  if (typeof globalThis.gc === "function") {
    globalThis.gc();
  }
  const m = process.memoryUsage();
  return { rss: m.rss, heapUsed: m.heapUsed };
}

for (const b of BACKENDS) {
  test(`[${b.label}] Gate 5: 1,000x withFork() handle & memory steady-state stress`, () => {
    const base = b.createEngine({ enableProvenance: true });
    try {
      base.loadProgram(STRESS_DSL);
      base.addFacts("Edge", BASE_EDGES);
      base.run();

      const baselineStats = JSON.stringify(base.stats());
      const baselineDist = JSON.stringify(base.query("Dist", { intEncoding: "string" }));
      const baselineReach = JSON.stringify(base.query("Reach"));

      const samples = new Map();
      const t0 = performance.now();

      for (let i = 1; i <= ITERATIONS; i += 1) {
        const tmpNode = `n${i % 64}`;
        let lastChild = null;
        const derivedOk = base.withFork((child) => {
          lastChild = child;
          child.addFacts("Edge", [
            ["d", tmpNode, 1],
            ["root", tmpNode, 20],
          ]);
          child.run();
          const distRows = child.query("Dist", { intEncoding: "string" });
          const targetRow = distRows.find((r) => r.n === tmpNode);
          if (!targetRow || targetRow.best !== "15") {
            return false;
          }
          const proof = child.explain("Dist", [tmpNode]);
          return proof !== null && Object.keys(proof.nodes).length >= 3;
        });
        assert.equal(derivedOk, true, `iteration ${i} failed fork derivation/explain`);
        assert.equal(lastChild?.isDisposed, true, `iteration ${i} leaked undisposed fork handle`);

        if (i === 100 || i === 500 || i === ITERATIONS) {
          samples.set(i, sampleMemory());
        }
      }

      const elapsedMs = performance.now() - t0;

      // Parent engine state must be 100% unmutated after 1,000 forks
      assert.equal(JSON.stringify(base.stats()), baselineStats);
      assert.equal(JSON.stringify(base.query("Dist", { intEncoding: "string" })), baselineDist);
      assert.equal(JSON.stringify(base.query("Reach")), baselineReach);

      const s100 = samples.get(100);
      const s500 = samples.get(500);
      const s1000 = samples.get(ITERATIONS);
      const heapDeltaMib = (s1000.heapUsed - s500.heapUsed) / MIB;
      const rssDeltaMib = (s1000.rss - s500.rss) / MIB;
      const hasExposeGc = typeof globalThis.gc === "function";

      console.log(
        `  [stress:${b.label}] 1000x withFork in ${elapsedMs.toFixed(1)} ms (exposeGc=${hasExposeGc}) | ` +
          `#100 rss=${(s100.rss / MIB).toFixed(1)}MiB heap=${(s100.heapUsed / MIB).toFixed(1)}MiB | ` +
          `#500 rss=${(s500.rss / MIB).toFixed(1)}MiB heap=${(s500.heapUsed / MIB).toFixed(1)}MiB | ` +
          `#1000 rss=${(s1000.rss / MIB).toFixed(1)}MiB heap=${(s1000.heapUsed / MIB).toFixed(1)}MiB | ` +
          `delta(#500->#1000) heap=${heapDeltaMib.toFixed(2)}MiB rss=${rssDeltaMib.toFixed(2)}MiB`,
      );

      if (hasExposeGc) {
        assert.ok(
          heapDeltaMib < 16,
          `[${b.label}] heapUsed delta #500->#1000 (${heapDeltaMib.toFixed(2)} MiB) exceeded 16 MiB`,
        );
        assert.ok(
          rssDeltaMib < 32,
          `[${b.label}] rss delta #500->#1000 (${rssDeltaMib.toFixed(2)} MiB) exceeded 32 MiB`,
        );
      } else {
        assert.ok(
          heapDeltaMib < 64,
          `[${b.label}] heapUsed delta #500->#1000 (${heapDeltaMib.toFixed(2)} MiB) exceeded 64 MiB`,
        );
      }
    } finally {
      base.dispose();
    }
  });
}
