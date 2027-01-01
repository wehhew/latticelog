import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

import * as core from "../dist/index.js";
import * as wasmGc from "../dist/wasm-node.js";
import * as wasmLinear from "../dist/wasm-linear-node.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DIST_WASM_PATH = path.resolve(__dirname, "..", "dist", "latticelog_universal.wasm");
const STANDALONE_WASM_PATH = path.resolve(
  __dirname,
  "..",
  "..",
  "wasm-universal",
  "dist",
  "latticelog-universal.wasm",
);

test("universal linear Wasm module has zero host imports and fits <= 235 KB gz9 budget", () => {
  assert.ok(fs.existsSync(DIST_WASM_PATH), `Missing built universal wasm at ${DIST_WASM_PATH}`);
  const bytes = fs.readFileSync(DIST_WASM_PATH);
  const mod = new WebAssembly.Module(bytes);
  const imports = WebAssembly.Module.imports(mod);
  assert.deepEqual(imports, [], `Expected 0 host imports, got: ${JSON.stringify(imports)}`);

  const exportNames = new Set(WebAssembly.Module.exports(mod).map((e) => e.name));
  for (const req of ["memory", "ll_abi_version", "ll_alloc", "ll_free", "ll_exec"]) {
    assert.ok(exportNames.has(req), `Missing required linear Wasm export: ${req}`);
  }

  const gzBytes = zlib.gzipSync(bytes, { level: 9 }).length;
  assert.ok(
    gzBytes <= 235_000,
    `Linear Wasm gz9 size ${gzBytes} B exceeds 235,000 B cap (raw=${bytes.length} B)`,
  );

  if (process.env.LATTICELOG_VERIFY_STANDALONE_WASM === "1") {
    assert.ok(fs.existsSync(STANDALONE_WASM_PATH), `Missing standalone wasm at ${STANDALONE_WASM_PATH}`);
    assert.deepEqual(
      fs.readFileSync(STANDALONE_WASM_PATH),
      bytes,
      "Standalone bindings/wasm-universal/dist/latticelog-universal.wasm must match dist/latticelog_universal.wasm",
    );
  }
});

test("wasm-linear passes 100% byte-exact parity against JS ESM (and Wasm-GC when supported) across all 23 operations", async () => {
  assert.equal(wasmLinear.supportsWasmLinearRuntime(), true);
  const linRt = await wasmLinear.loadWasmLinearRuntime();
  assert.equal(linRt.backend, "wasm-linear");
  assert.equal(linRt.abiVersion(), 1);
  assert.equal(linRt.version(), core.version());

  const dsl = `
    rel Edge(a: Str, b: Str, w: Int).
    rel Row(id: Str, score: Int, meta: Any).
    rel Block(n: Str).
    lat Dist(n: Str; d: Min<Int>).
    lat Tags(n: Str; t: SetUnion).
    Dist("a"; 0).
    @rule("dist.step")
    Dist(b; d + w) :- Dist(a; d), Edge(a, b, w), not Block(b).
    Tags(n; set[n]) :- Dist(n; _).
  `;

  assert.deepEqual(linRt.validateProgram(dsl), core.validateProgram(dsl));
  assert.deepEqual(
    linRt.validateProgramDiagnostics(dsl),
    core.validateProgramDiagnostics(dsl),
  );
  const badDiagDsl = `rel A(x: Str). rel B(x: Int). B(x) :- A(x). C(x) :- A(x).`;
  assert.deepEqual(
    linRt.validateProgramDiagnostics(badDiagDsl),
    core.validateProgramDiagnostics(badDiagDsl),
  );
  const customDsl = `
    lat Cust(k: Str; v: MyLat).
    rel Out(k: Str, y: Any).
    Out(k, y) :- Cust(k; v), let y = my_fn(v).
  `;
  const valOpts = {
    customLattices: ["MyLat"],
    customFns: [{ name: "my_fn", arity: 1, isMonotone: true }],
  };
  assert.deepEqual(
    linRt.validateProgramWith(customDsl, valOpts),
    core.validateProgramWith(customDsl, valOpts),
  );
  assert.deepEqual(
    linRt.validateProgramDiagnostics(customDsl, valOpts),
    core.validateProgramDiagnostics(customDsl, valOpts),
  );

  function runFullMatrix(eng) {
    eng.loadProgram(dsl);
    const added1 = eng.addFact("Edge", ["a", "b", 3]);
    const addedBatch = eng.addFacts("Edge", [
      ["b", "c", 4],
      ["a", "c", 10],
    ]);
    const loadedRows = eng.loadJsonRows(
      "Row",
      [
        { id: "r1", score: "9007199254740993", meta: 1.5 },
        { id: "r2", score: -42, meta: "bad\uD800surrogate\uDC00end" },
      ],
      { strictKeys: true },
    );
    eng.addFact("Row", ["r3", 7, core.float(1.0)]);
    const shredded = eng.loadJsonShred(
      { items: [{ a: "c", b: "d", w: 2 }] },
      core.shredSpec([
        core.shredRule({
          rel: "Edge",
          path: [core.shredStep.field("items"), core.shredStep.eachElem()],
          cols: [
            core.shredExpr.field("a"),
            core.shredExpr.field("b"),
            core.shredExpr.field("w"),
          ],
        }),
      ]),
    );
    const docRoot = eng.loadJsonDoc({ k: [1, true, "hello"] }, { prefix: "Doc", maxDepth: 16 });
    const run1 = eng.run();
    const distRows = eng.query("Dist", { intEncoding: "string" });
    const distRaw = eng.queryJsonRaw("Dist", { intEncoding: "string" });
    const rowTagged = eng.query("Row", {
      intEncoding: "string",
      colEncodings: { score: "string", meta: "tagged" },
    });
    const proofC = eng.explain("Dist", ["c"]);
    const plan = eng.explainPlan();
    const stats = eng.stats();
    const abortedBefore = eng.isAborted();

    const forkOut = eng.withFork((child) => {
      child.addFact("Edge", ["a", "c", 1]);
      child.run();
      return {
        dist: child.query("Dist", { intEncoding: "string" }),
        proof: child.explain("Dist", ["c"]),
      };
    });

    const retractedExact = eng.retract("Edge", ["c", "d", 2]);
    const retractedKey = eng.retractKey("Row", ["r1", 9007199254740993n, 1.5]);
    eng.clearDerived();
    const run2 = eng.run();
    const afterRetractDist = eng.query("Dist", { intEncoding: "string" });
    const afterRetractRows = eng.query("Row", { intEncoding: "string" });
    eng.reset();
    const abortedAfter = eng.isAborted();

    return JSON.stringify({
      added1,
      addedBatch,
      loadedRows,
      shredded,
      docRoot,
      run1,
      distRows,
      distRaw,
      rowTagged,
      proofC,
      plan,
      stats,
      abortedBefore,
      forkOut,
      retractedExact,
      retractedKey,
      run2,
      afterRetractDist,
      afterRetractRows,
      abortedAfter,
    });
  }

  const jsEng = new core.Engine({ enableProvenance: true });
  const linEng = linRt.createEngine({ enableProvenance: true });
  let jsJson;
  let linJson;
  try {
    assert.ok(linEng instanceof core.Engine, "wasm-linear engine must be instanceof Engine");
    jsJson = runFullMatrix(jsEng);
    linJson = runFullMatrix(linEng);
  } finally {
    jsEng.dispose();
    linEng.dispose();
  }
  assert.equal(linJson, jsJson, "JS ESM vs wasm-linear parity mismatch!");

  if (wasmGc.supportsWasmRuntime()) {
    const gcRt = await wasmGc.loadWasmRuntime();
    const gcEng = gcRt.createEngine({ enableProvenance: true });
    try {
      const gcJson = runFullMatrix(gcEng);
      assert.equal(linJson, gcJson, "Wasm-GC vs wasm-linear parity mismatch!");
    } finally {
      gcEng.dispose();
    }
  }
});

test("wasm-linear supports precompiled WebAssembly.Module (CSP), createWasmLinearEngine cache, and defensive ABI errors", async () => {
  const bytes = fs.readFileSync(DIST_WASM_PATH);
  const precompiled = new WebAssembly.Module(bytes);
  const eng1 = await wasmLinear.createWasmLinearEngine({ enableProvenance: false }, precompiled);
  const eng2 = await wasmLinear.createWasmLinearEngine();
  try {
    eng1.loadProgram("rel P(x: Int).");
    eng1.addFact("P", [7]);
    eng1.run();
    assert.deepEqual(eng1.query("P", { intEncoding: "number" }), [{ x: 7 }]);

    eng2.loadProgram("rel Q(s: Str).");
    eng2.addFact("Q", ["ok"]);
    eng2.run();
    assert.deepEqual(eng2.query("Q"), [{ s: "ok" }]);
  } finally {
    eng1.dispose();
    eng2.dispose();
  }

  // Raw ABI safety: bad op, bad pointer, truncated buffer must return clean JSON errors (never trap)
  const inst = new WebAssembly.Instance(precompiled, {});
  const { memory, ll_alloc, ll_free, ll_exec } = inst.exports;
  const decodeRes = (packed) => {
    const u = BigInt.asUintN(64, packed);
    const outPtr = Number(u >> 32n);
    const outLen = Number(u & 0xffffffffn);
    const text = new TextDecoder().decode(new Uint8Array(memory.buffer, outPtr, outLen));
    ll_free(outPtr, outLen);
    return JSON.parse(text);
  };
  assert.equal(ll_alloc(-1), 0);
  assert.equal(ll_alloc(0), 0);
  const badOp = decodeRes(ll_exec(999, 0, 0, 0));
  assert.equal(badOp.ok, false);
  assert.equal(badOp.code, "E015");
  const badPtr = decodeRes(ll_exec(1, 0, 12345678, 10));
  assert.equal(badPtr.ok, false);
  assert.equal(badPtr.code, "E015");
  ll_free(0, 0);
  ll_free(12345678, 0);
});

test("wasm-linear sustains 1,000 create/load/run/fork/explain/dispose cycles with 0 B linear memory growth", async () => {
  const rt = await wasmLinear.loadWasmLinearRuntime();
  const dsl = `
    rel Edge(a: Str, b: Str).
    rel Reach(a: Str, b: Str).
    Reach(a, b) :- Edge(a, b).
    Reach(a, c) :- Reach(a, b), Edge(b, c).
  `;
  const runCycle = (i) => {
    const eng = rt.createEngine({ enableProvenance: true });
    try {
      eng.loadProgram(dsl);
      eng.addFacts("Edge", [
        [`n${i}_0`, `n${i}_1`],
        [`n${i}_1`, `n${i}_2`],
        [`n${i}_2`, `n${i}_3`],
      ]);
      eng.run();
      const rows = eng.query("Reach");
      assert.equal(rows.length, 6);
      const proof = eng.explain("Reach", [`n${i}_0`, `n${i}_3`]);
      assert.ok(proof !== null);
      eng.withFork((child) => {
        child.addFact("Edge", [`n${i}_3`, `n${i}_4`]);
        child.run();
        assert.equal(child.query("Reach").length, 10);
      });
    } finally {
      eng.dispose();
    }
  };

  // Warmup steady-state heap
  for (let i = 0; i < 20; i += 1) runCycle(i);
  const memAtStart = rt.memoryByteLength();
  for (let i = 0; i < 1000; i += 1) {
    runCycle(i + 100);
  }
  const memAtEnd = rt.memoryByteLength();
  assert.equal(
    memAtEnd - memAtStart,
    0,
    `Linear Wasm memory grew across 1,000 cycles: start=${memAtStart} B, end=${memAtEnd} B`,
  );
});

test("wasm-linear transfers 124 KB JSON payload in a single boundary crossing (< 0.5 ms pure FFI copy overhead)", async () => {
  const bytes = fs.readFileSync(DIST_WASM_PATH);
  const inst = new WebAssembly.Instance(new WebAssembly.Module(bytes), {});
  const { memory, ll_alloc, ll_free } = inst.exports;

  // Build >= 124 KB JSON payload
  const rows = [];
  for (let i = 0; i < 2800; i += 1) {
    rows.push({
      id: `pkg-${String(i).padStart(4, "0")}`,
      dep: `lib-${String(i + 1).padStart(4, "0")}`,
      weight: (i % 17) + 1,
    });
  }
  const payload = JSON.stringify(rows);
  assert.ok(payload.length >= 124_000, `Expected >= 124 KB payload, got ${payload.length}`);
  const encoded = new TextEncoder().encode(payload);

  // Warmup bulk linear memory alloc + copy + free
  for (let i = 0; i < 5; i += 1) {
    const p = ll_alloc(encoded.length);
    new Uint8Array(memory.buffer, p, encoded.length).set(encoded);
    ll_free(p, encoded.length);
  }

  const samples = [];
  for (let i = 0; i < 20; i += 1) {
    const t0 = performance.now();
    const p = ll_alloc(encoded.length);
    new Uint8Array(memory.buffer, p, encoded.length).set(encoded);
    ll_free(p, encoded.length);
    samples.push(performance.now() - t0);
  }
  samples.sort((a, b) => a - b);
  const medianMs = samples[Math.floor(samples.length / 2)];
  assert.ok(
    medianMs < 0.5,
    `124 KB bulk linear-memory FFI median overhead too high: ${medianMs.toFixed(3)} ms (>= 0.5 ms)`,
  );

  // Also measure full `ll_exec(OP_ENGINE_LOAD_PROGRAM=5, invalidHandle=999, >=124KB)` ABI round-trip
  // including framing, linear-memory copy, guest UTF-8 decode, and response unpinning.
  const totalFrameLen = 4 + encoded.length;
  const runExecRoundTrip = () => {
    const p = ll_alloc(totalFrameLen) >>> 0;
    new DataView(memory.buffer, p, totalFrameLen).setInt32(0, encoded.length, true);
    new Uint8Array(memory.buffer, p + 4, encoded.length).set(encoded);
    const packed = BigInt.asUintN(64, inst.exports.ll_exec(5, 999, p, totalFrameLen));
    ll_free(p, totalFrameLen);
    const outPtr = Number(packed >> 32n);
    const outLen = Number(packed & 0xffffffffn);
    const respText = new TextDecoder().decode(new Uint8Array(memory.buffer, outPtr, outLen));
    ll_free(outPtr, outLen);
    return respText;
  };
  for (let i = 0; i < 5; i += 1) {
    const r = JSON.parse(runExecRoundTrip());
    assert.equal(r.ok, false);
    assert.equal(r.code, "E_DISPOSED");
  }
  const execSamples = [];
  for (let i = 0; i < 20; i += 1) {
    const t0 = performance.now();
    runExecRoundTrip();
    execSamples.push(performance.now() - t0);
  }
  execSamples.sort((a, b) => a - b);
  const execMedianMs = execSamples[Math.floor(execSamples.length / 2)];
  assert.ok(
    execMedianMs < 0.5,
    `124 KB full ll_exec round-trip median overhead too high: ${execMedianMs.toFixed(3)} ms (>= 0.5 ms)`,
  );

  // Also verify full E2E ingestion of the >= 124 KB JSON payload through loadJsonRows
  const rt = await wasmLinear.loadWasmLinearRuntime();
  const eng = rt.createEngine();
  try {
    eng.loadProgram("rel Dep(id: Str, dep: Str, weight: Int).");
    const added = eng.loadJsonRows("Dep", rows, { strictKeys: true });
    assert.equal(added, 2800);
    eng.run();
    assert.equal(eng.query("Dep").length, 2800);
  } finally {
    eng.dispose();
  }
});

test("wasm-linear adversarial: structural WasmResponseLike, non-wasm MIME, body cancel, no double-compile, HTTP 404, foreign imports & WHATWG UTF-8", async () => {
  const bytes = fs.readFileSync(DIST_WASM_PATH);

  // 1. Structural WasmResponseLike lacking clone() succeeds without crashing instantiateStreaming
  const structuralRt = await wasmLinear.loadWasmLinearRuntime({
    ok: true,
    status: 200,
    async arrayBuffer() {
      return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    },
  });
  assert.equal(structuralRt.version(), core.version());

  // 2. Real Response with non-application/wasm content-type bypasses streaming cleanly
  const textMimeResp = new Response(bytes, {
    status: 200,
    headers: { "content-type": "text/plain" },
  });
  const textMimeRt = await wasmLinear.loadWasmLinearRuntime(textMimeResp);
  assert.equal(textMimeRt.version(), core.version());

  // 3. Streaming Response with application/wasm cancels cloned fallback.body on success
  const streamResp = new Response(bytes, {
    status: 200,
    headers: { "content-type": "application/wasm" },
  });
  let cancelledOnSuccess = false;
  const origClone = streamResp.clone.bind(streamResp);
  streamResp.clone = () => {
    const c = origClone();
    const origCancel = c.body.cancel.bind(c.body);
    c.body.cancel = async (...args) => {
      cancelledOnSuccess = true;
      return origCancel(...args);
    };
    return c;
  };
  const streamedRt = await wasmLinear.loadWasmLinearRuntime(streamResp);
  assert.equal(streamedRt.version(), core.version());
  assert.equal(cancelledOnSuccess, true, "cloned fallback Response.body must be cancelled on streaming success");

  // 4. Empty Wasm module in Response triggers DatalogError E015 once (NO double-compile, cancels fallback)
  const emptyWasm = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]);
  const emptyResp = new Response(emptyWasm, {
    status: 200,
    headers: { "content-type": "application/wasm" },
  });
  let fallbackAbCalls = 0;
  let cancelledOnErr = false;
  const origEmptyClone = emptyResp.clone.bind(emptyResp);
  emptyResp.clone = () => {
    const c = origEmptyClone();
    const origAb = c.arrayBuffer.bind(c);
    c.arrayBuffer = async () => {
      fallbackAbCalls += 1;
      return origAb();
    };
    const origCancel = c.body.cancel.bind(c.body);
    c.body.cancel = async (...args) => {
      cancelledOnErr = true;
      return origCancel(...args);
    };
    return c;
  };
  await assert.rejects(
    () => wasmLinear.loadWasmLinearRuntime(emptyResp),
    (err) => core.DatalogError.isDatalogError(err) && err.code === "E015" && err.kind === "DecodeError",
  );
  assert.equal(fallbackAbCalls, 0, "must not re-compile on DatalogError");
  assert.equal(cancelledOnErr, true, "must cancel fallback body on non-TypeError failure");

  // 5. HTTP 404 Response throws consistent E015 / DecodeError
  await assert.rejects(
    () => wasmLinear.loadWasmLinearRuntime({ ok: false, status: 404, async arrayBuffer() { return new ArrayBuffer(0); } }),
    (err) => core.DatalogError.isDatalogError(err) && err.code === "E015" && err.kind === "DecodeError",
  );

  // 6. Foreign precompiled WebAssembly.Module requiring host imports throws DatalogError E015/DecodeError
  const foreignImportBytes = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    0x02, 0x0b, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x03, 0x66, 0x6f, 0x6f, 0x00, 0x00,
  ]);
  const foreignMod = new WebAssembly.Module(foreignImportBytes);
  await assert.rejects(
    () => wasmLinear.loadWasmLinearRuntime(foreignMod),
    (err) => core.DatalogError.isDatalogError(err) && err.code === "E015" && err.kind === "DecodeError",
  );

  // 7. Raw ABI WHATWG maximal-subpart UTF-8 decoding matches TextDecoder
  const inst = new WebAssembly.Instance(new WebAssembly.Module(bytes), {});
  const { memory, ll_alloc, ll_free, ll_exec } = inst.exports;
  const runRawStr = (rawBytes) => {
    const total = 4 + rawBytes.length;
    const p = ll_alloc(total) >>> 0;
    const dv = new DataView(memory.buffer, p, total);
    dv.setInt32(0, rawBytes.length, true);
    new Uint8Array(memory.buffer, p + 4, rawBytes.length).set(rawBytes);
    const packed = BigInt.asUintN(64, ll_exec(1, 0, p, total));
    ll_free(p, total);
    const outPtr = Number(packed >> 32n);
    const outLen = Number(packed & 0xffffffffn);
    const out = JSON.parse(new TextDecoder().decode(new Uint8Array(memory.buffer, outPtr, outLen)));
    ll_free(outPtr, outLen);
    return out;
  };
  for (const seq of [
    [0xe2, 0x82],
    [0xe2, 0x82, 0x41],
    [0xf0, 0x9f, 0x98],
    [0xf0, 0x9f, 0x98, 0x41],
  ]) {
    const prefix = new TextEncoder().encode('rel P(x: Str). P("');
    const suffix = new TextEncoder().encode('").');
    const full = new Uint8Array(prefix.length + seq.length + suffix.length);
    full.set(prefix, 0);
    full.set(seq, prefix.length);
    full.set(suffix, prefix.length + seq.length);
    const res = runRawStr(full);
    assert.equal(res.ok, true);
    // Also verify maximal-subpart parity in error source string by injecting broken syntax
    const badFull = new Uint8Array(seq.length + 1);
    badFull.set(seq, 0);
    badFull[seq.length] = 0x21; // '!'
    const errRes = runRawStr(badFull);
    assert.equal(errRes.ok, false);
    assert.equal(errRes.source, new TextDecoder().decode(badFull));
  }
});

