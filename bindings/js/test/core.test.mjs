import assert from "node:assert/strict";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

import * as core from "../dist/index.js";
import * as proof from "../dist/proof.js";
import * as wasmMod from "../dist/wasm-node.js";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "..", "..", "..");
const DIST_DIR = path.resolve(__dirname, "..", "dist");
const WASM_PATH = path.join(DIST_DIR, "latticelog_core.wasm");
const EXPECTED_CORE_VERSION =
  fs
    .readFileSync(path.join(REPO_ROOT, "datalog", "moon.mod"), "utf8")
    .match(/^version\s*=\s*"([^"]+)"/m)?.[1] ?? "";
const EXPECTED_PKG_VERSION = JSON.parse(
  fs.readFileSync(path.resolve(__dirname, "..", "package.json"), "utf8"),
).version;

const {
  DatalogError,
  Engine,
  VERSION,
  custom,
  float,
  int,
  interval,
  intervalEmpty,
  isCustomValue,
  isFloatValue,
  isIntervalValue,
  isTopValue,
  isValSet,
  shredExpr,
  shredRule,
  shredSpec,
  shredStep,
  top,
  valSet,
  validateProgram,
  version,
} = core;

const REQUIRE_WASM = process.env.LATTICELOG_REQUIRE_WASM === "1";
const WASM_SUPPORTED = wasmMod.supportsWasmRuntime();

/** @type {Array<{ label: string, createEngine: (cfg?: any) => any, validate: (src: string) => any, getVersion: () => string }>} */
const BACKENDS = [
  {
    label: "js-esm",
    createEngine: (cfg) => new Engine(cfg),
    validate: (src) => validateProgram(src),
    getVersion: () => version(),
  },
];

let sharedWasmRuntime = null;
if (WASM_SUPPORTED) {
  sharedWasmRuntime = await wasmMod.loadWasmRuntime();
  BACKENDS.push({
    label: "wasm-gc",
    createEngine: (cfg) => sharedWasmRuntime.createEngine(cfg),
    validate: (src) => sharedWasmRuntime.validateProgram(src),
    getVersion: () => sharedWasmRuntime.version(),
  });
} else if (REQUIRE_WASM) {
  throw new Error(
    `LATTICELOG_REQUIRE_WASM=1 set, but supportsWasmRuntime() is false on Node ${process.version}`,
  );
}

function assertDatalogError(fn, expectedCode, expectedKind) {
  let caught = null;
  try {
    fn();
  } catch (err) {
    caught = err;
  }
  assert.ok(caught !== null, `expected DatalogError(${expectedCode}), but succeeded`);
  assert.equal(
    DatalogError.isDatalogError(caught),
    true,
    `expected DatalogError.isDatalogError(err) === true, got ${String(caught)}`,
  );
  assert.equal(caught.name, "DatalogError");
  assert.equal(caught.code, expectedCode, `got ${caught.code}: ${caught.message}`);
  if (expectedKind) {
    assert.equal(caught.kind, expectedKind);
  }
  return caught;
}

test("version, createRequire sync load, shared Engine class, and WasmSource variants", async () => {
  assert.equal(VERSION, EXPECTED_PKG_VERSION);
  assert.equal(version(), EXPECTED_CORE_VERSION);

  // Synchronous createRequire load (proves zero top-level await)
  const req = createRequire(import.meta.url);
  const syncCore = req(path.join(DIST_DIR, "index.js"));
  assert.equal(syncCore.VERSION, EXPECTED_PKG_VERSION);
  assert.equal(syncCore.version(), EXPECTED_CORE_VERSION);

  // Memoized supportsWasmRuntime()
  assert.equal(wasmMod.supportsWasmRuntime(), WASM_SUPPORTED);

  if (WASM_SUPPORTED && sharedWasmRuntime) {
    assert.equal(sharedWasmRuntime.backend, "wasm-gc");
    assert.equal(sharedWasmRuntime.version(), EXPECTED_CORE_VERSION);
    const we = sharedWasmRuntime.createEngine();
    assert.equal(we instanceof Engine, true, "wasmEng instanceof Engine must be true");
    assert.equal(we.backend, "wasm-gc");
    we.dispose();

    // Test every WasmSource variant: Uint8Array, ArrayBuffer, WebAssembly.Module, Response-like, URL, string path
    const rawBytes = fs.readFileSync(WASM_PATH);
    const u8 = new Uint8Array(rawBytes.buffer, rawBytes.byteOffset, rawBytes.byteLength);
    const ab = u8.slice().buffer;
    const mod = new WebAssembly.Module(u8, {
      builtins: ["js-string"],
      importedStringConstants: "_",
    });
    const respLike = { async arrayBuffer() { return ab.slice(0); } };
    const fileUrl = pathToFileURL(WASM_PATH);

    for (const src of [u8, ab, mod, respLike, fileUrl, WASM_PATH]) {
      const rt = await wasmMod.loadWasmRuntime(src);
      assert.equal(rt.version(), EXPECTED_CORE_VERSION);
      const eng = rt.createEngine();
      assert.equal(eng instanceof Engine, true);
      eng.dispose();
    }

    const convEng = await wasmMod.createWasmEngine({ enableProvenance: true });
    assert.equal(convEng instanceof Engine, true);
    convEng.dispose();
  } else {
    // Verify loadWasmRuntime rejects with E_WASM_UNSUPPORTED BEFORE attempting any network fetch or disk read
    const wasmBrowserMod = await import("../dist/wasm-browser.js");
    const origFetch = globalThis.fetch;
    let fetchCalled = false;
    globalThis.fetch = async () => {
      fetchCalled = true;
      throw new Error("unexpected fetch");
    };
    try {
      await assert.rejects(
        () => wasmBrowserMod.loadWasmRuntime(),
        (err) => err instanceof DatalogError && err.code === "E_WASM_UNSUPPORTED" && err.kind === "WasmUnsupported",
      );
      assert.equal(fetchCalled, false, "loadWasmRuntime must not fetch .wasm when unsupported");
      await assert.rejects(
        () => wasmMod.loadWasmRuntime(),
        (err) => err instanceof DatalogError && err.code === "E_WASM_UNSUPPORTED" && err.kind === "WasmUnsupported",
      );
    } finally {
      globalThis.fetch = origFetch;
    }
  }

  // Prototype-key column name (`toString`) must not collide with `Object.prototype` in Engine.query()
  const protoEng = new Engine();
  try {
    protoEng.loadProgram("rel Obj(id: Int, toString: Set).");
    protoEng.addFact("Obj", [1n, ["a"]]);
    protoEng.run();
    const rows = protoEng.query("Obj", {
      intEncoding: "string",
      colEncodings: { id: "bigint" },
    });
    assert.equal(rows.length, 1);
    assert.equal(rows[0].id, 1n);
    assert.equal(Array.isArray(rows[0].toString), true);
  } finally {
    protoEng.dispose();
  }
});

test("dual-backend 100% byte-exact parity across all 21 bridge primitives", () => {
  const dsl = `
    rel Edge(a: Str, b: Str, w: Int).
    rel Flag().
    lat Dist(n: Str; d: Min<Int>).
    lat Tags(n: Str; t: SetUnion).
    lat Bounds(n: Str; r: Interval).
    Dist("a"; 0).
    Dist(b; d + w) :- Dist(a; d), Edge(a, b, w).
    Tags(n; set[n]) :- Dist(n; _).
    Bounds(n; iv_point(d)) :- Dist(n; d).
  `;

  function runFullTranscript(b) {
    const planStatic = b.validate(dsl);
    const e = b.createEngine({
      enableProvenance: true,
      widenDelay: 2,
      narrowIterations: 2,
      widenThresholds: [0, 16n, "64"],
    });
    try {
      e.loadProgram(dsl);
      const planLive = e.explainPlan();
      const flagAdded = e.addFact("Flag", []);
      const flagDup = e.addFact("Flag", {});
      const edge1 = e.addFact("Edge", ["a", "b", 3]);
      const batchN = e.addFacts("Edge", [
        ["b", "c", 4],
        { a: "a", b: "c", w: 10 },
      ]);
      const rowsN = e.loadJsonRows(
        "Edge",
        [{ a: "c", b: "d", w: "2" }],
        { strictKeys: true },
      );
      const stats1 = e.run();
      const qDist = e.query("Dist", { intEncoding: "string" });
      const qFlag = e.query("Flag");
      const qTags = e.query("Tags", { intEncoding: "string" });
      const qBounds = e.query("Bounds", { intEncoding: "string" });
      const proofC = e.explain("Dist", ["c"]);
      const proofFlag = e.explain("Flag", []);
      const proofMissing = e.explain("Dist", ["zzz"]);
      const wfResult = e.withFork((child) => {
        child.addFact("Edge", ["a", "c", 1]);
        child.run();
        return child.query("Dist", { intEncoding: "string" });
      });
      const retExact = e.retract("Edge", ["a", "c", 10]);
      const retKey = e.retractKey("Edge", { a: "c", b: "d", w: 2 });
      const retFlag = e.retract("Flag", []);
      e.clearDerived();
      const stats2 = e.run();
      const statsSnap = e.stats();
      const aborted = e.isAborted();
      e.reset();
      const postResetRels = e.explainPlan().relations.length;
      const docRoot = e.loadJsonDoc({ k: [1, true, "hi"] }, { prefix: "J", maxDepth: 16 });
      e.loadProgram(dsl);
      const shredN = e.loadJsonShred(
        { items: [{ src: "x", dst: "y", w: 7 }] },
        shredSpec([
          shredRule({
            path: [shredStep.field("items"), shredStep.eachElem()],
            rel: "Edge",
            cols: [
              shredExpr.field("src"),
              shredExpr.field("dst"),
              shredExpr.field("w"),
            ],
          }),
        ]),
      );
      return JSON.stringify({
        ver: b.getVersion(),
        planStatic,
        planLive,
        flagAdded,
        flagDup,
        edge1,
        batchN,
        rowsN,
        stats1,
        qDist,
        qFlag,
        qTags,
        qBounds,
        proofC,
        proofFlag,
        proofMissing,
        wfResult,
        retExact,
        retKey,
        retFlag,
        stats2,
        statsSnap,
        aborted,
        postResetRels,
        docRoot,
        shredN,
      });
    } finally {
      e.dispose();
    }
  }

  const outputs = BACKENDS.map((b) => ({ label: b.label, out: runFullTranscript(b) }));
  if (outputs.length > 1) {
    assert.equal(outputs[1].out, outputs[0].out, "JS ESM vs Wasm-GC parity diff!");
  }
  const parsed = JSON.parse(outputs[0].out);
  assert.equal(parsed.ver, EXPECTED_CORE_VERSION);
  assert.equal(parsed.postResetRels, 0);
  assert.equal(parsed.flagAdded, true);
  assert.equal(parsed.flagDup, false);
  assert.deepEqual(parsed.qDist, [
    { n: "a", d: "0" },
    { n: "b", d: "3" },
    { n: "c", d: "7" },
    { n: "d", d: "9" },
  ]);
  assert.equal(parsed.proofMissing, null);
  assert.ok(parsed.proofC && parsed.proofC.nodes);
  assert.ok(proof.summarizeProofDag(parsed.proofC).includes("Dist"));
  assert.ok(proof.formatProofTree(parsed.proofC).includes("EdbFact"));
  assert.ok(proof.collectProofLeaves(parsed.proofC).length >= 2);
  assert.ok(proof.countProofNodesByType(parsed.proofC).EdbFact >= 2);
  assert.ok(proof.findProofNodes(parsed.proofC, (n) => n.type === "EdbFact").length >= 2);
  // Check snake_case PlanSummary matches MoonBit ToJson exactly
  const flagSchema = parsed.planStatic.relations.find((r) => r.name === "Flag");
  assert.deepEqual(flagSchema.key_cols, []);
  assert.equal("lattice" in flagSchema, false);
  const distSchema = parsed.planStatic.relations.find((r) => r.name === "Dist");
  assert.deepEqual(distSchema.lattice, ["d", "MinInt"]);
});

for (const b of BACKENDS) {
  test(`[${b.label}] addFacts 100% atomicity on E004 and E017`, () => {
    const e1 = b.createEngine();
    try {
      e1.loadProgram("rel R(k: Str, n: Int).");
      assertDatalogError(
        () =>
          e1.addFacts("R", [
            ["a", 1],
            ["b", 2],
            ["c", "not-an-int"],
          ]),
        "E004",
        "TypeMismatch",
      );
      e1.run();
      assert.deepEqual(e1.query("R"), [], "partial commit leaked on E004!");
    } finally {
      e1.dispose();
    }

    const e2 = b.createEngine({ maxFacts: 2 });
    try {
      e2.loadProgram("rel R(k: Str, n: Int).");
      assertDatalogError(
        () =>
          e2.addFacts("R", [
            ["a", 1],
            ["b", 2],
            ["c", 3],
          ]),
        "E017",
        "ResourceLimitExceeded",
      );
      assert.equal(e2.isAborted(), false);
      e2.run();
      assert.deepEqual(e2.query("R"), [], "partial commit leaked on E017!");
    } finally {
      e2.dispose();
    }
  });

  test(`[${b.label}] strict numeric precision, Int64/Float/Set/Any/Interval/Flat/Custom lossless round-trip`, () => {
    const e = b.createEngine({ enableProvenance: true });
    try {
      e.loadProgram(`
        rel IntRel(id: Int).
        rel FloatRel(x: Float).
        rel AnyRel(k: Str, v: Any).
        rel SetRel(k: Str, s: Set).
        lat FlatInt(k: Str; v: Flat<Int>).
        lat FlatFloat(k: Str; v: Flat<Float>).
        lat IvRel(k: Str; r: Interval).
      `);

      // 1. Unsafe JS number 9007199254740993 (=== 9007199254740992.0) MUST throw E014 on Int column
      const unsafeNum = 9007199254740993;
      assertDatalogError(() => e.addFact("IntRel", [unsafeNum]), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.addFacts("IntRel", [[unsafeNum]]), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.loadJsonRows("IntRel", [{ id: unsafeNum }]), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.retract("IntRel", [unsafeNum]), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.retractKey("IntRel", [unsafeNum]), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.explain("IntRel", [unsafeNum]), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.addFact("IvRel", ["k", { $interval: { lo: unsafeNum, hi: null } }]), "E014", "JsonPrecisionError");

      // 2. Explicit float(42) into Int column via addFact MUST throw E004
      assertDatalogError(() => e.addFact("IntRel", [float(42)]), "E004", "TypeMismatch");
      // Bare string into Int column via addFact/retract/explain MUST NOT AsString-fallback
      assertDatalogError(() => e.addFact("IntRel", ["42"]), "E004", "TypeMismatch");
      assertDatalogError(() => e.retract("IntRel", ["42"]), "E004", "TypeMismatch");
      assertDatalogError(() => e.explain("IntRel", ["42"]), "E004", "TypeMismatch");

      // 3. Exact bigint 9007199254740993n, INT64_MIN, INT64_MAX round-trip losslessly
      const big = 9007199254740993n;
      const iMin = -9223372036854775808n;
      const iMax = 9223372036854775807n;
      e.addFacts("IntRel", [[big], [iMin], [iMax]]);
      assertDatalogError(() => int(9223372036854775808n), "E014", "JsonPrecisionError");
      assertDatalogError(() => e.addFact("IntRel", [9223372036854775808n]), "E014", "JsonPrecisionError");

      // 4. BigInt into Float column MUST throw E014 (no silent double rounding)
      assertDatalogError(() => e.addFact("FloatRel", [big]), "E014", "JsonPrecisionError");
      // NaN / Infinity MUST throw E012; string "NaN" MUST throw E013 (not E012)
      assertDatalogError(() => e.addFact("FloatRel", [Number.NaN]), "E012", "FloatNonFinite");
      assertDatalogError(() => e.addFact("FloatRel", [Number.POSITIVE_INFINITY]), "E012", "FloatNonFinite");
      assertDatalogError(() => float(Number.NaN), "E012", "FloatNonFinite");
      assertDatalogError(() => e.addFact("FloatRel", ["NaN"]), "E013", "InvalidJson");
      e.addFacts("FloatRel", [[1.5], [float(42)], [0]]);

      // 5. Set([Int(1), Str("1"), Float(1.0)]) & Any integer-valued Float(1.0) round-trip 100% losslessly
      const customVal = custom(7, new Uint8Array([0xde, 0xad, 0xbe, 0xef]));
      e.addFacts("SetRel", [
        ["mixed", valSet([1n, "1", float(1), big])],
      ]);
      e.addFacts("AnyRel", [
        ["f1", float(1)],
        ["i1", 1n],
        ["s1", "1"],
        ["c7", customVal],
      ]);
      e.addFacts("FlatInt", [["a", 10n], ["a", 20n], ["t", top()]]);
      e.addFacts("FlatFloat", [["a", float(1)], ["t", top()]]);
      e.addFacts("IvRel", [
        ["r1", interval(iMin, big)],
        ["r2", intervalEmpty()],
      ]);
      e.run();

      // Query in default bigint/tagged mode
      const intRows = e.query("IntRel");
      assert.deepEqual(
        intRows.map((r) => r.id),
        [iMin, big, iMax],
      );
      // Number mode MUST fail loudly with E014 when > 2^53-1
      assertDatalogError(() => e.query("IntRel", { intEncoding: "number" }), "E014", "JsonPrecisionError");

      const setRows = e.query("SetRel", { intEncoding: "tagged" });
      assert.equal(isValSet(setRows[0].s), true);
      const elems = [...setRows[0].s];
      assert.equal(elems.includes(1n), true);
      assert.equal(elems.includes(big), true);
      assert.equal(elems.includes("1"), true);
      assert.equal(elems.some((x) => isFloatValue(x) && x.value === 1), true);

      const anyRows = e.query("AnyRel", { intEncoding: "bigint" });
      const byK = Object.fromEntries(anyRows.map((r) => [r.k, r.v]));
      assert.equal(isFloatValue(byK.f1) && byK.f1.value === 1, true);
      assert.equal(byK.i1, 1n);
      assert.equal(byK.s1, "1");
      assert.equal(isCustomValue(byK.c7) && byK.c7.tag === 7 && byK.c7.payload === "deadbeef", true);

      const flatIntRows = Object.fromEntries(e.query("FlatInt").map((r) => [r.k, r.v]));
      assert.equal(isTopValue(flatIntRows.a), true);
      assert.equal(isTopValue(flatIntRows.t), true);

      const ivRows = Object.fromEntries(e.query("IvRel").map((r) => [r.k, r.r]));
      assert.equal(isIntervalValue(ivRows.r1) && !ivRows.r1.empty && ivRows.r1.lo === iMin && ivRows.r1.hi === big, true);
      assert.equal(isIntervalValue(ivRows.r2) && ivRows.r2.empty, true);
    } finally {
      e.dispose();
    }
  });

  test(`[${b.label}] aborted recovery path, E_DISPOSED -> E018 -> E019 precedence, and empty-table colEncodings E015`, () => {
    // 1. E018 takes precedence over E019 when enableProvenance=false and aborted=true
    const e = b.createEngine({ enableProvenance: false });
    try {
      e.loadProgram(`
        rel Num(k: Str, d: Int).
        rel Out(k: Str, q: Int).
        Out(k, 10 / d) :- Num(k, d).
      `);
      // Empty-table unknown colEncodings must raise E015 deterministically (smallest unknown key)
      const errCol = assertDatalogError(
        () => e.query("Out", { colEncodings: { zeta: "number", alpha: "string" } }),
        "E015",
        "DecodeError",
      );
      assert.ok(errCol.message.includes("alpha"), `expected smallest key 'alpha', got: ${errCol.message}`);

      // Not aborted + prov=false -> E019
      assertDatalogError(() => e.explain("Out", ["x", 1]), "E019", "ProvenanceDisabled");

      // Trigger E010 DivisionByZero -> engine becomes aborted
      e.addFacts("Num", [
        ["ok", 2],
        ["bad", 0],
      ]);
      assertDatalogError(() => e.run(), "E010", "DivisionByZero");
      assert.equal(e.isAborted(), true);

      // While aborted: explain throws E018 (beats E019!), fork/query/run/addFact throw E018
      assertDatalogError(() => e.explain("Out", ["ok", 5]), "E018", "EngineAborted");
      assertDatalogError(() => e.fork(), "E018", "EngineAborted");
      assertDatalogError(() => e.query("Out"), "E018", "EngineAborted");
      assertDatalogError(() => e.addFact("Num", ["z", 1]), "E018", "EngineAborted");
      assertDatalogError(() => e.run(), "E018", "EngineAborted");

      // While aborted: stats, explainPlan, retract, retractKey ALL SUCCEED!
      assert.ok(e.stats().iterations >= 0);
      assert.ok(e.explainPlan().relations.length === 2);
      assert.equal(e.retract("Num", ["bad", 0]), true);

      // Recover via clearDerived() and run() cleanly
      e.clearDerived();
      assert.equal(e.isAborted(), false);
      e.run();
      assert.deepEqual(e.query("Out", { intEncoding: "number" }), [{ k: "ok", q: 5 }]);
    } finally {
      e.dispose();
    }

    // 2. E_DISPOSED takes precedence over everything; double dispose is idempotent
    e.dispose();
    assert.equal(e.isDisposed, true);
    assertDatalogError(() => e.explain("Out", ["ok", 5]), "E_DISPOSED", "EngineDisposed");
    assertDatalogError(() => e.isAborted(), "E_DISPOSED", "EngineDisposed");
    assertDatalogError(() => e.stats(), "E_DISPOSED", "EngineDisposed");
    assertDatalogError(() => e.fork(), "E_DISPOSED", "EngineDisposed");
  });

  test(`[${b.label}] EngineConfig strictness, lone UTF-16 surrogates, withFork/withForkAsync, and ShredSpec limits`, async () => {
    // Unknown config key, negative int, float int rejected
    assertDatalogError(() => b.createEngine({ unknownKey: 1 }), "E013", "InvalidJson");
    assertDatalogError(() => b.createEngine({ maxFacts: -1 }), "E013", "InvalidJson");
    assertDatalogError(() => b.createEngine({ maxFacts: 1.5 }), "E013", "InvalidJson");
    assertDatalogError(() => b.createEngine({ maxFacts: 3_000_000_000 }), "E014", "JsonPrecisionError");

    const e = b.createEngine({ enableProvenance: true });
    try {
      e.loadProgram(`
        rel Msg(id: Str, body: Str).
        rel Pair(a: Str, b: Str, tags: Set).
      `);
      // Lone UTF-16 surrogate in data and in error message safely becomes U+FFFD
      const lone = "bad\uD800surrogate\uDC00end";
      e.addFact("Msg", ["m1", lone]);
      e.run();
      const rows = e.query("Msg");
      assert.equal(rows[0].body, "bad\uFFFDsurrogate\uFFFDend");
      const badRelErr = assertDatalogError(
        () => e.query(`Missing\uD800Rel`),
        "E005",
        "UnknownRelation",
      );
      assert.equal(badRelErr.message.includes("\uFFFD"), true);

      // withFork rejects Promise/thenable at runtime and disposes child
      let leakedChild = null;
      assert.throws(() => {
        e.withFork((child) => {
          leakedChild = child;
          return Promise.resolve(42);
        });
      }, TypeError);
      assert.equal(leakedChild.isDisposed, true);

      // withForkAsync awaits and disposes child
      let asyncChild = null;
      const asyncVal = await e.withForkAsync(async (child) => {
        asyncChild = child;
        await Promise.resolve();
        child.addFact("Msg", ["m2", "ok"]);
        child.run();
        return child.query("Msg").length;
      });
      assert.equal(asyncVal, 2);
      assert.equal(asyncChild.isDisposed, true);
      assert.equal(e.query("Msg").length, 1);

      // ShredSpec: ordered bind + Const(Set) + Coalesce + EachEntry
      const added = e.loadJsonShred(
        {
          groups: {
            g1: [{ name: "n1" }, { alt: "n2" }],
          },
        },
        shredSpec([
          shredRule({
            path: [shredStep.field("groups"), shredStep.eachEntry("grp")],
            bind: [
              ["first", shredExpr.ctx("grp")],
              ["constSet", shredExpr.constVal(valSet([1n, "tag"]))],
            ],
            children: [
              shredRule({
                path: [shredStep.eachElem()],
                rel: "Pair",
                cols: [
                  shredExpr.ctx("first"),
                  shredExpr.coalesce([shredExpr.field("name"), shredExpr.field("alt")]),
                  shredExpr.ctx("constSet"),
                ],
              }),
            ],
          }),
        ]),
      );
      assert.equal(added, 2);
      e.run();
      const pairRows = e.query("Pair");
      assert.equal(pairRows.length, 2);
      assert.equal(isValSet(pairRows[0].tags), true);

      // ShredSpec depth > 64 rejected with E017
      let deepRule = { rel: "Msg", cols: [shredExpr.constVal("a"), shredExpr.constVal("b")] };
      for (let i = 0; i < 70; i += 1) {
        deepRule = { children: [deepRule] };
      }
      assertDatalogError(
        () => e.loadJsonShred({}, { rules: [deepRule] }),
        "E017",
        "ResourceLimitExceeded",
      );

      // Symbol.dispose support when present in runtime
      if (typeof Symbol.dispose === "symbol") {
        const tmp = b.createEngine();
        tmp[Symbol.dispose]();
        assert.equal(tmp.isDisposed, true);
      }
    } finally {
      e.dispose();
    }
  });

  test(`[${b.label}] Any column double retractKey is idempotent without cross-type collateral delete`, () => {
    const e = b.createEngine();
    try {
      e.loadProgram("rel Box(v: Any).");
      assert.equal(e.addFact("Box", [42n]), true);
      assert.equal(e.addFact("Box", ["42"]), true);
      e.run();
      assert.equal(e.query("Box", { intEncoding: "bigint" }).length, 2);

      // 1st retractKey removes Str("42"); 2nd MUST return false and NEVER touch Int(42n)
      assert.equal(e.retractKey("Box", ["42"]), true);
      assert.equal(e.retractKey("Box", ["42"]), false);
      e.run();

      const remaining = e.query("Box", { intEncoding: "bigint" });
      assert.deepEqual(remaining, [{ v: 42n }]);
    } finally {
      e.dispose();
    }
  });

  test(`[${b.label}] issue #92: canonical ShredSpec v1 CYCLONEDX_SHRED_SPEC golden fixture, strict validation & harmonized limits`, () => {
    // 1. Canonical CYCLONEDX_SHRED_SPEC golden JSON string — exact cross-repo parity
    //    with wehhew/latticelog-mcp#12 (server_wbtest.mbt & tests/test_mcp_e2e.py)
    const CYCLONEDX_SHRED_SPEC_JSON = JSON.stringify({
      maxDepth: 64,
      rules: [
        {
          rel: "CdxMetaRoot",
          path: [
            { op: "field", name: "metadata" },
            { op: "field", name: "component" },
          ],
          cols: [
            {
              op: "coalesce",
              exprs: [
                { op: "field", name: "bom-ref" },
                { op: "field", name: "purl" },
                { op: "field", name: "name" },
              ],
            },
          ],
          optional: true,
        },
        {
          path: [{ op: "field", name: "components" }, { op: "eachElem" }],
          bind: [
            [
              "pkg",
              {
                op: "coalesce",
                exprs: [
                  { op: "field", name: "bom-ref" },
                  { op: "field", name: "purl" },
                  { op: "field", name: "name" },
                ],
              },
            ],
          ],
          children: [
            {
              rel: "CdxRawLicense",
              path: [{ op: "field", name: "licenses" }, { op: "eachElem" }],
              cols: [
                { op: "ctx", name: "pkg" },
                {
                  op: "coalesce",
                  exprs: [
                    { op: "field", name: "expression" },
                    { op: "path", segments: ["license", "id"] },
                    { op: "path", segments: ["license", "name"] },
                    { op: "const", value: "UNKNOWN" },
                  ],
                },
              ],
              optional: true,
            },
          ],
          optional: true,
        },
        {
          path: [{ op: "field", name: "dependencies" }, { op: "eachElem" }],
          bind: [["parent", { op: "field", name: "ref" }]],
          children: [
            {
              rel: "Dep",
              path: [{ op: "field", name: "dependsOn" }, { op: "eachElem" }],
              cols: [{ op: "ctx", name: "parent" }, { op: "self" }],
              optional: true,
            },
          ],
          optional: true,
        },
      ],
    });

    const builtCdxSpec = shredSpec(
      [
        shredRule({
          rel: "CdxMetaRoot",
          path: [shredStep.field("metadata"), shredStep.field("component")],
          cols: [
            shredExpr.coalesce([
              shredExpr.field("bom-ref"),
              shredExpr.field("purl"),
              shredExpr.field("name"),
            ]),
          ],
          optional: true,
        }),
        shredRule({
          path: [shredStep.field("components"), shredStep.eachElem()],
          bind: [
            [
              "pkg",
              shredExpr.coalesce([
                shredExpr.field("bom-ref"),
                shredExpr.field("purl"),
                shredExpr.field("name"),
              ]),
            ],
          ],
          children: [
            shredRule({
              rel: "CdxRawLicense",
              path: [shredStep.field("licenses"), shredStep.eachElem()],
              cols: [
                shredExpr.ctx("pkg"),
                shredExpr.coalesce([
                  shredExpr.field("expression"),
                  shredExpr.path(["license", "id"]),
                  shredExpr.path(["license", "name"]),
                  shredExpr.constVal("UNKNOWN"),
                ]),
              ],
              optional: true,
            }),
          ],
          optional: true,
        }),
        shredRule({
          path: [shredStep.field("dependencies"), shredStep.eachElem()],
          bind: [["parent", shredExpr.field("ref")]],
          children: [
            shredRule({
              rel: "Dep",
              path: [shredStep.field("dependsOn"), shredStep.eachElem()],
              cols: [shredExpr.ctx("parent"), shredExpr.self()],
              optional: true,
            }),
          ],
          optional: true,
        }),
      ],
      64,
    );
    assert.deepEqual(builtCdxSpec, JSON.parse(CYCLONEDX_SHRED_SPEC_JSON));

    const cdxBom = {
      bomFormat: "CycloneDX",
      specVersion: "1.5",
      metadata: {
        component: { "bom-ref": "pkg:npm/acme-svc@1.0.0", name: "acme-svc" },
      },
      components: [
        {
          "bom-ref": "pkg:npm/acme-svc@1.0.0",
          name: "acme-svc",
          licenses: [{ license: { id: "Apache-2.0" } }],
        },
        {
          "bom-ref": "pkg:npm/xml-core@3.1.0",
          name: "xml-core",
          licenses: [{ expression: "MIT OR GPL-3.0-only" }],
        },
        {
          "bom-ref": "pkg:npm/strict-gpl@0.9.0",
          name: "strict-gpl",
          licenses: [{ license: { id: "GPL-3.0-only" } }],
        },
      ],
      dependencies: [
        { ref: "pkg:npm/acme-svc@1.0.0", dependsOn: ["pkg:npm/xml-core@3.1.0"] },
        { ref: "pkg:npm/xml-core@3.1.0", dependsOn: ["pkg:npm/strict-gpl@0.9.0"] },
      ],
    };

    const e = b.createEngine();
    try {
      e.loadProgram(`
        rel CdxMetaRoot(r: Str).
        rel CdxRawLicense(p: Str, l: Str).
        rel Dep(a: Str, b: Str).
        rel Msg(k: Str, v: Str).
        rel Box(k: Str, v: Any).
      `);
      // Both raw canonical JSON string and builder output produce identical 6 shredded facts
      assert.equal(e.loadJsonShred(JSON.stringify(cdxBom), CYCLONEDX_SHRED_SPEC_JSON), 6);
      e.run();
      const rawRoots = e.query("CdxMetaRoot");
      const rawLics = e.query("CdxRawLicense");
      const rawDeps = e.query("Dep");
      assert.deepEqual(rawRoots, [{ r: "pkg:npm/acme-svc@1.0.0" }]);
      assert.deepEqual(rawLics, [
        { p: "pkg:npm/acme-svc@1.0.0", l: "Apache-2.0" },
        { p: "pkg:npm/strict-gpl@0.9.0", l: "GPL-3.0-only" },
        { p: "pkg:npm/xml-core@3.1.0", l: "MIT OR GPL-3.0-only" },
      ]);
      assert.deepEqual(rawDeps, [
        { a: "pkg:npm/acme-svc@1.0.0", b: "pkg:npm/xml-core@3.1.0" },
        { a: "pkg:npm/xml-core@3.1.0", b: "pkg:npm/strict-gpl@0.9.0" },
      ]);

      // Verify builder output executes identically on a fresh engine fork
      e.withFork((e2) => {
        e2.reset();
        e2.loadProgram(`
          rel CdxMetaRoot(r: Str).
          rel CdxRawLicense(p: Str, l: Str).
          rel Dep(a: Str, b: Str).
        `);
        assert.equal(e2.loadJsonShred(cdxBom, builtCdxSpec), 6);
        e2.run();
        assert.deepEqual(e2.query("CdxMetaRoot"), rawRoots);
        assert.deepEqual(e2.query("CdxRawLicense"), rawLics);
        assert.deepEqual(e2.query("Dep"), rawDeps);
      });

      // Canonical AsString-encoded `$interval` bounds in ShredExpr(const) round-trip identically
      // with datalog/ and latticelog-mcp (high-precision Int64 > 2^53-1)
      assert.equal(
        e.loadJsonShred(
          {},
          shredSpec([
            shredRule({
              rel: "Box",
              cols: [
                shredExpr.constVal("iv_hi"),
                shredExpr.constVal({
                  $interval: { lo: "9007199254740993", hi: null },
                }),
              ],
            }),
          ]),
        ),
        1,
      );
      e.run();
      const ivRows = e.query("Box");
      assert.equal(ivRows.length, 1);
      assert.equal(isIntervalValue(ivRows[0].v), true);
      assert.equal(ivRows[0].v.lo, 9007199254740993n);
      assert.equal(ivRows[0].v.hi, null);

      // 2. Strict canonical ShredSpec v1 validation: reject explicit nulls, unknown keys & legacy MCP aliases
      for (const badSpec of [
        { rules: [], maxDepth: null },
        { rules: [], maxDepth: 0 },
        { rules: [], maxDepth: -1 },
        { rules: [], maxDepth: 1.5 },
        { rules: [], max_depth: 64 },
        { rules: [], unknownField: true },
        [{ rel: "Msg", cols: [{ op: "const", value: "a" }, { op: "const", value: "b" }] }],
        { rules: [{ rel: null }] },
        { rules: [{ path: null }] },
        { rules: [{ cols: null }] },
        { rules: [{ bind: null }] },
        { rules: [{ optional: null }] },
        { rules: [{ children: null }] },
        { rules: [{ rel: "Msg", extra: 1 }] },
        { rules: [{ path: [{ kind: "each_elem" }] }] },
        { rules: [{ path: [{ field: "components" }] }] },
        { rules: [{ bind: { pkg: { op: "self" } } }] },
        { rules: [{ rel: "Msg", cols: [{ op: "selfVal" }, { op: "const", value: "b" }] }] },
      ]) {
        assertDatalogError(
          () => e.loadJsonShred({}, badSpec),
          "E013",
          "InvalidJson",
        );
      }
      // maxDepth & index overflow > INT32_MAX (both <= 2^53-1 and >= 2^53) -> E014
      for (const overflowVal of [2_147_483_648, 9_007_199_254_740_992]) {
        assertDatalogError(
          () => e.loadJsonShred({}, { rules: [], maxDepth: overflowVal }),
          "E014",
          "JsonPrecisionError",
        );
        assertDatalogError(
          () =>
            e.loadJsonShred({}, {
              rules: [{ path: [{ op: "index", index: overflowVal }] }],
            }),
          "E014",
          "JsonPrecisionError",
        );
      }

      // 3. Harmonized exact depth & node boundaries with datalog/json_shred.mbt:
      //    Rule nesting depth 64 (65 levels) MUST PASS; depth 65 MUST FAIL with E017
      const makeNestedRule = (depth, leafCols = [shredExpr.constVal("k"), shredExpr.constVal("v")]) => {
        let cur = { rel: "Msg", cols: leafCols };
        for (let i = 0; i < depth; i += 1) {
          cur = { children: [cur] };
        }
        return cur;
      };
      const makeNestedCoalesce = (depth) => {
        let cur = { op: "const", value: "ok" };
        for (let i = 0; i < depth; i += 1) {
          cur = { op: "coalesce", exprs: [cur] };
        }
        return cur;
      };

      assert.equal(e.loadJsonShred({}, { rules: [makeNestedRule(64)] }), 1);
      // Combined depth-64 ShredRule + depth-64 Coalesce (~262 JSON levels) MUST PASS
      assert.equal(
        e.loadJsonShred({}, {
          rules: [makeNestedRule(64, [shredExpr.constVal("comb"), makeNestedCoalesce(64)])],
        }),
        1,
      );
      const ruleDepthErr = assertDatalogError(
        () => e.loadJsonShred({}, { rules: [makeNestedRule(65)] }),
        "E017",
        "ResourceLimitExceeded",
      );
      assert.match(ruleDepthErr.message, /ShredRule nesting exceeds depth limit/);

      //    Coalesce nesting depth 64 MUST PASS; depth 65 MUST FAIL with E017 from shred_codec
      assert.equal(
        e.loadJsonShred({}, {
          rules: [{ rel: "Msg", cols: [shredExpr.constVal("c"), makeNestedCoalesce(64)] }],
        }),
        1,
      );
      const coalDepthErr = assertDatalogError(
        () =>
          e.loadJsonShred({}, {
            rules: [{ rel: "Msg", cols: [shredExpr.constVal("c"), makeNestedCoalesce(65)] }],
          }),
        "E017",
        "ResourceLimitExceeded",
      );
      assert.match(coalDepthErr.message, /ShredExpr coalesce nesting exceeds depth limit/);

      //    Per-expression node cap: 4095 leaves (4096 total nodes) PASSES; 4096 leaves (4097 nodes) FAILS E017
      const maxValidCoalesce = {
        op: "coalesce",
        exprs: Array.from({ length: 4095 }, () => ({ op: "const", value: "x" })),
      };
      assert.equal(
        e.loadJsonShred({}, {
          rules: [{ rel: "Msg", cols: [shredExpr.constVal("h_ok"), maxValidCoalesce] }],
        }),
        1,
      );
      const hugeCoalesce = {
        op: "coalesce",
        exprs: Array.from({ length: 4096 }, () => ({ op: "const", value: "x" })),
      };
      const exprNodesErr = assertDatalogError(
        () =>
          e.loadJsonShred({}, {
            rules: [{ rel: "Msg", cols: [shredExpr.constVal("h"), hugeCoalesce] }],
          }),
        "E017",
        "ResourceLimitExceeded",
      );
      assert.match(exprNodesErr.message, /ShredExpr node count exceeds limit/);

      //    Rule count cap: 4096 rules PASSES; 4097 rules FAILS E017
      const rules4096 = Array.from({ length: 4096 }, () => ({ optional: true }));
      assert.equal(e.loadJsonShred({}, { rules: rules4096 }), 0);
      assertDatalogError(
        () => e.loadJsonShred({}, { rules: [...rules4096, { optional: true }] }),
        "E017",
        "ResourceLimitExceeded",
      );

      // 4. Strict JS/TS builders (`shredStep`, `shredExpr`, `shredRule`, `shredSpec`) validate deeply & clone
      assertDatalogError(() => shredStep.index(-1), "E013", "InvalidJson");
      assertDatalogError(() => shredStep.index(1.5), "E013", "InvalidJson");
      assertDatalogError(() => shredStep.index(2_147_483_648), "E014", "JsonPrecisionError");
      assertDatalogError(() => shredStep.index(9_007_199_254_740_992), "E014", "JsonPrecisionError");
      // -0 canonicalized to +0
      const zeroIdxStep = shredStep.index(-0);
      assert.equal(Object.is(zeroIdxStep.index, 0), true);

      // constVal strictness
      assertDatalogError(() => shredExpr.constVal(undefined), "E013", "InvalidJson");
      assertDatalogError(() => shredExpr.constVal(null), "E013", "InvalidJson");
      assertDatalogError(() => shredExpr.constVal(Number.NaN), "E012", "FloatNonFinite");
      assertDatalogError(() => shredExpr.constVal(Number.POSITIVE_INFINITY), "E012", "FloatNonFinite");
      assertDatalogError(() => shredExpr.constVal(1n << 100n), "E014", "JsonPrecisionError");
      assertDatalogError(() => shredExpr.constVal({ arbitrary: 1 }), "E013", "InvalidJson");
      assertDatalogError(() => shredExpr.coalesce([]), "E015", "DecodeError");
      assertDatalogError(() => shredExpr.coalesce([{ op: "coalesce", exprs: [] }]), "E015", "DecodeError");

      // Deep nested invalid inputs & cycles rejected at build time
      assertDatalogError(() => shredSpec([], 0), "E013", "InvalidJson");
      assertDatalogError(() => shredSpec([], -5), "E013", "InvalidJson");
      assertDatalogError(() => shredSpec([], 2_147_483_648), "E014", "JsonPrecisionError");
      assertDatalogError(() => shredRule({ rel: "Msg", unknownKey: 1 }), "E013", "InvalidJson");
      assertDatalogError(() => shredRule({ rel: null }), "E013", "InvalidJson");
      assertDatalogError(() => shredSpec([{ rel: null, bogus: 123 }]), "E013", "InvalidJson");
      assertDatalogError(() => shredRule({ children: [{ rel: null, unknown: 1 }] }), "E013", "InvalidJson");
      assertDatalogError(() => shredRule({ path: [{ kind: "each_elem", index: -5 }] }), "E013", "InvalidJson");
      assertDatalogError(() => shredRule({ bind: [["k", { op: "bogus" }]] }), "E013", "InvalidJson");
      assertDatalogError(() => shredSpec([makeNestedRule(65)]), "E017", "ResourceLimitExceeded");
      const cyclicRule = { children: [] };
      cyclicRule.children.push(cyclicRule);
      assertDatalogError(() => shredRule(cyclicRule), "E017", "ResourceLimitExceeded");

      // Prototype pollution & non-enumerable property isolation
      const nonEnumRule = {};
      Object.defineProperty(nonEnumRule, "rel", { value: "Msg", enumerable: false });
      assert.deepEqual(shredRule(nonEnumRule), {});
      Object.prototype.optional = true;
      Object.prototype.rel = "InjectedRel";
      try {
        assert.deepEqual(shredRule({}), {});
      } finally {
        delete Object.prototype.optional;
        delete Object.prototype.rel;
      }

      // Deep defensive cloning: mutating caller-owned nested objects never mutates built spec/rule
      const stepObj = { op: "field", name: "orig" };
      const pairExpr = { op: "field", name: "k" };
      const ruleObj = {
        rel: "Msg",
        path: [stepObj],
        bind: [["b", pairExpr]],
        cols: [shredExpr.constVal(["a"]), shredExpr.constVal("b")],
      };
      const mutableRules = [ruleObj];
      const specImmutable = shredSpec(mutableRules, 32);
      stepObj.name = "mutated";
      pairExpr.name = "mutated";
      ruleObj.rel = "Mutated";
      ruleObj.cols[0].value.push("evil");
      mutableRules.push(shredRule({ rel: "Msg" }));
      assert.equal(specImmutable.rules.length, 1);
      assert.equal(specImmutable.maxDepth, 32);
      assert.equal(specImmutable.rules[0].rel, "Msg");
      assert.equal(specImmutable.rules[0].path[0].name, "orig");
      assert.equal(specImmutable.rules[0].bind[0][1].name, "k");
      assert.deepEqual(specImmutable.rules[0].cols[0].value, ["a"]);
    } finally {
      e.dispose();
    }
  });
}

test("dual-backend parity: queried Set and Any integer-valued Float(1.0) fed verbatim into explain() & retractKey()", () => {
  const dsl = `
    rel AnyKey(k: Any, tag: Str).
    lat AnyLat(k: Any; v: Max<Int>).
    rel SetKey(s: Set, tag: Str).
    lat SetLat(s: Set; v: Max<Int>).
    AnyLat(k; 1) :- AnyKey(k, _).
    SetLat(s; 1) :- SetKey(s, _).
  `;

  function runRoundTrip(b) {
    const e = b.createEngine({ enableProvenance: true });
    try {
      e.loadProgram(dsl);
      e.addFacts("AnyKey", [
        [float(1), "f1"],
        [1n, "i1"],
        ["1", "s1"],
        ["01234", "z"],
      ]);
      e.addFacts("SetKey", [
        [valSet([1n, "1", float(1)]), "mixed"],
        [valSet([1n, "1"]), "subset"],
      ]);
      e.run();

      const anyRows = e.query("AnyKey", { intEncoding: "bigint" });
      const anyLatRows = e.query("AnyLat", { intEncoding: "bigint" });
      const setRows = e.query("SetKey", { intEncoding: "bigint" });
      const setLatRows = e.query("SetLat", { intEncoding: "bigint" });
      assert.equal(anyRows.length, 4);
      assert.equal(anyLatRows.length, 4);
      assert.equal(setRows.length, 2);
      assert.equal(setLatRows.length, 2);

      // Verify queried `row.k` / `row.s` work verbatim in explain() (both 2-col rel and 1-key lat)
      const anyProofs = [];
      for (const row of anyRows) {
        const pRel = e.explain("AnyKey", [row.k, row.tag]);
        const pLat = e.explain("AnyLat", [row.k]);
        assert.ok(pRel !== null && Object.keys(pRel.nodes).length > 0);
        assert.ok(pLat !== null && Object.keys(pLat.nodes).length > 0);
        anyProofs.push({ tag: row.tag, pRel, pLat });
      }
      const setProofs = [];
      for (const row of setRows) {
        const pRel = e.explain("SetKey", [row.s, row.tag]);
        const pLat = e.explain("SetLat", [row.s]);
        assert.ok(pRel !== null && Object.keys(pRel.nodes).length > 0);
        assert.ok(pLat !== null && Object.keys(pLat.nodes).length > 0);
        setProofs.push({ tag: row.tag, pRel, pLat });
      }

      // Retract ONLY float(1) ("f1") using the verbatim queried `row.k` value; other 3 rows stay intact
      const f1Row = anyRows.find((r) => r.tag === "f1");
      assert.ok(f1Row !== undefined);
      assert.equal(isFloatValue(f1Row.k), true, "queried Any Float(1.0) must retain FloatValue tag");
      assert.equal(e.retractKey("AnyKey", [f1Row.k, f1Row.tag]), true);
      assert.equal(e.retractKey("AnyKey", [f1Row.k, f1Row.tag]), false);

      // Retract ONLY the mixed Set row using verbatim queried `row.s`; subset row stays intact
      const mixedRow = setRows.find((r) => r.tag === "mixed");
      assert.ok(mixedRow !== undefined);
      assert.equal(isValSet(mixedRow.s), true, "queried Set must retain ValSet tag");
      assert.equal(e.retractKey("SetKey", [mixedRow.s, mixedRow.tag]), true);
      assert.equal(e.retractKey("SetKey", [mixedRow.s, mixedRow.tag]), false);

      e.run();
      const remainingAnyTags = e.query("AnyKey", { intEncoding: "bigint" }).map((r) => r.tag);
      const remainingAnyLatCount = e.query("AnyLat", { intEncoding: "bigint" }).length;
      const remainingSetTags = e.query("SetKey", { intEncoding: "bigint" }).map((r) => r.tag);
      const remainingSetLatCount = e.query("SetLat", { intEncoding: "bigint" }).length;
      assert.deepEqual(remainingAnyTags.sort(), ["i1", "s1", "z"]);
      assert.equal(remainingAnyLatCount, 3);
      assert.deepEqual(remainingSetTags, ["subset"]);
      assert.equal(remainingSetLatCount, 1);

      return JSON.stringify({
        anyProofs,
        setProofs,
        remainingAnyTags,
        remainingAnyLatCount,
        remainingSetTags,
        remainingSetLatCount,
      });
    } finally {
      e.dispose();
    }
  }

  const outputs = BACKENDS.map((b) => ({ label: b.label, out: runRoundTrip(b) }));
  if (outputs.length > 1) {
    assert.equal(outputs[1].out, outputs[0].out, "JS ESM vs Wasm-GC round-trip proof/retract diff!");
  }
});

test("dual-backend parity: all 6 live kernel ProofNode variants + ProofAggregate schema & proof.ts formatters", () => {
  const dsl = `
    rel Edge(u: Str, v: Str).
    rel Ban(x: Str).
    rel Seed(x: Str).
    lat Bag(k: Str; s: SetUnion).
    lat ZeroBag(; s: SetUnion).
    lat FlatC(k: Str; v: Flat<Int>).
    lat Score(x: Str; s: Min<Int>).
    lat Counter(var_name: Str; range: Interval).
    lat Unbounded(var_name: Str; range: Interval).
    rel NegRel(x: Str).
    rel NegMis(x: Str).
    rel NegBotVal(x: Str).
    rel NegBotNoVal(x: Str).
    rel Deg(u: Str, n: Int).

    Edge("a", "b").
    Edge("a", "c").
    Seed("miss").
    Bag("k"; set[1]).
    Bag("k"; set[2]).
    Bag("k"; set[3]).
    ZeroBag(; set[1]).
    ZeroBag(; set[2]).
    FlatC("k"; 1).
    FlatC("k"; 2).
    Score("hit"; 10).
    Counter("i"; iv(0, 0)).
    Counter("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Counter("i"; r).
    Unbounded("u"; iv(0, 0)).
    Unbounded("u"; iv_add(r, iv(1, 1))) :- Unbounded("u"; r).

    NegRel(x) :- Edge(x, _), not Ban(x).
    NegMis(x) :- Score(x; _), not Score(x; 99).
    NegBotVal(x) :- Seed(x), not Score(x; 99).
    NegBotNoVal(x) :- Seed(x), not Score(x; _).
    Deg(u, n) :- Edge(u, _), let n = agg count() over Edge(u, _).
  `;

  function runProofSuite(b) {
    const e = b.createEngine({
      enableProvenance: true,
      widenDelay: 2,
      narrowIterations: 4,
      widenThresholds: [0, 64, 1024],
    });
    try {
      e.loadProgram(dsl);
      const st = e.run();
      assert.ok(st.widening_applied > 0, "expected widening_applied > 0");
      assert.ok(st.narrowing_applied >= 1, "expected narrowing_applied >= 1");

      // 1. LatticeJoin (SetUnion, 0-key ZeroBag, & Flat<Int> -> $top) + EdbFact leaves
      const bagDag = e.explain("Bag", ["k"]);
      assert.ok(bagDag !== null);
      const bagLeaves = proof.collectProofLeaves(bagDag);
      assert.equal(bagLeaves.length, 3, "expected 3 EdbFact leaves in Bag DAG");
      for (const leaf of bagLeaves) {
        assert.equal(leaf.node.type, "EdbFact");
        assert.equal(typeof leaf.node.epoch, "number");
        assert.deepEqual(proof.getProofNodeDeps(leaf.node), []);
        assert.ok(
          proof.formatProofNodeLine(leaf.id, leaf.node).startsWith(`#${leaf.id} [EdbFact] Bag(k; {`),
        );
      }
      const bagJoins = proof.findProofNodes(bagDag, (n) => n.type === "LatticeJoin");
      assert.ok(bagJoins.length >= 1, "expected LatticeJoin node in Bag DAG");
      const bagJoin = bagJoins[0];
      assert.equal("value" in bagJoin.node, true, "LatticeJoin must carry real `value` field");
      assert.equal("result" in bagJoin.node, false, "LatticeJoin must NOT carry phantom `result` field");
      assert.deepEqual(bagJoin.node.value, ["1", "2", "3"]);
      assert.equal(proof.getProofNodeDeps(bagJoin.node).length, 3);
      assert.equal(
        proof.formatProofNodeLine(bagJoin.id, bagJoin.node),
        `#${bagJoin.id} [LatticeJoin] Bag(k; {1, 2, 3})`,
      );
      const bagTree = proof.formatProofTree(bagDag);
      const bagSummary = proof.summarizeProofDag(bagDag);
      assert.equal(bagTree.includes("null"), false, `Bag proof tree leaked null:\n${bagTree}`);
      assert.equal(bagSummary.includes("null"), false, `Bag summary leaked null: ${bagSummary}`);

      // 0-key lattice LatticeJoin (`ZeroBag(; {1, 2})`)
      const zeroBagDag = e.explain("ZeroBag", []);
      assert.ok(zeroBagDag !== null);
      const zeroBagJoins = proof.findProofNodes(zeroBagDag, (n) => n.type === "LatticeJoin");
      assert.equal(zeroBagJoins.length, 1);
      assert.deepEqual(zeroBagJoins[0].node.key, []);
      assert.equal(
        proof.formatProofNodeLine(zeroBagJoins[0].id, zeroBagJoins[0].node),
        `#${zeroBagJoins[0].id} [LatticeJoin] ZeroBag(; {1, 2})`,
      );

      const flatDag = e.explain("FlatC", ["k"]);
      assert.ok(flatDag !== null);
      const flatJoins = proof.findProofNodes(flatDag, (n) => n.type === "LatticeJoin");
      assert.ok(flatJoins.length >= 1);
      assert.equal(
        proof.formatProofNodeLine(flatJoins[0].id, flatJoins[0].node),
        `#${flatJoins[0].id} [LatticeJoin] FlatC(k; ⊤)`,
      );

      // 2. Widened & Narrowed (Interval loop with thresholds + narrowing, and unbounded +∞ widening)
      const ctrDag = e.explain("Counter", ["i"]);
      assert.ok(ctrDag !== null);
      const widenedNodes = proof.findProofNodes(ctrDag, (n) => n.type === "Widened");
      const narrowedNodes = proof.findProofNodes(ctrDag, (n) => n.type === "Narrowed");
      assert.ok(widenedNodes.length >= 1, "expected Widened node in Counter DAG");
      assert.ok(narrowedNodes.length >= 1, "expected Narrowed node in Counter DAG");

      const w = widenedNodes[0];
      for (const k of [
        "prev_node",
        "trigger_node",
        "prev_value",
        "trigger_value",
        "joined_value",
        "widened_value",
        "upgrades_count",
        "threshold_k",
      ]) {
        assert.equal(k in w.node, true, `Widened missing real kernel field ${k}`);
      }
      assert.equal("before" in w.node, false, "Widened must NOT carry phantom `before`");
      assert.equal("after" in w.node, false, "Widened must NOT carry phantom `after`");
      assert.deepEqual(w.node.prev_value, { $interval: { lo: "0", hi: "2" } });
      assert.deepEqual(w.node.trigger_value, { $interval: { lo: "1", hi: "3" } });
      assert.deepEqual(w.node.joined_value, { $interval: { lo: "0", hi: "3" } });
      assert.deepEqual(w.node.widened_value, { $interval: { lo: "0", hi: "64" } });
      assert.equal(w.node.upgrades_count, 3);
      assert.equal(w.node.threshold_k, 2);
      assert.equal(
        proof.formatProofNodeLine(w.id, w.node),
        `#${w.id} [Widened] Counter(i): [0, 2] -> [0, 64]`,
      );

      // Unbounded widening (exceeds all thresholds -> `[0, +∞]`)
      const unbDag = e.explain("Unbounded", ["u"]);
      assert.ok(unbDag !== null);
      const unbWidened = proof.findProofNodes(unbDag, (n) => n.type === "Widened");
      assert.ok(unbWidened.length >= 1);
      const unbInf = unbWidened.find(
        (x) =>
          x.node.widened_value &&
          typeof x.node.widened_value === "object" &&
          "$interval" in x.node.widened_value &&
          x.node.widened_value.$interval &&
          x.node.widened_value.$interval.hi === null,
      );
      assert.ok(unbInf !== undefined, "expected unbounded +∞ Widened node in Unbounded DAG");
      assert.equal(
        proof.formatProofNodeLine(unbInf.id, unbInf.node),
        `#${unbInf.id} [Widened] Unbounded(u): [0, 1024] -> [0, +∞]`,
      );

      const nr = narrowedNodes[0];
      for (const k of [
        "prior_node",
        "rhs_node",
        "prior_value",
        "rhs_value",
        "narrowed_value",
        "step",
      ]) {
        assert.equal(k in nr.node, true, `Narrowed missing real kernel field ${k}`);
      }
      assert.equal("before" in nr.node, false, "Narrowed must NOT carry phantom `before`");
      assert.equal("after" in nr.node, false, "Narrowed must NOT carry phantom `after`");
      assert.equal(nr.node.step, 1);
      assert.deepEqual(nr.node.prior_value, { $interval: { lo: "0", hi: "1024" } });
      assert.deepEqual(nr.node.rhs_value, { $interval: { lo: "0", hi: "100" } });
      assert.deepEqual(nr.node.narrowed_value, { $interval: { lo: "0", hi: "100" } });
      assert.equal(
        proof.formatProofNodeLine(nr.id, nr.node),
        `#${nr.id} [Narrowed] Counter(i): [0, 1024] -> [0, 100]`,
      );
      const ctrTree = proof.formatProofTree(ctrDag);
      const ctrSummary = proof.summarizeProofDag(ctrDag);
      assert.equal(ctrTree.includes("null"), false, `Counter proof tree leaked null:\n${ctrTree}`);
      assert.equal(ctrSummary.includes("null"), false, `Counter summary leaked null: ${ctrSummary}`);
      assert.ok(ctrSummary.includes("[Narrowed] Counter(i): [0, 1024] -> [0, 100]"));

      // 3. NegatedAbsence without val_pattern (relational `not Ban(x)` -> absent_in_stratum)
      const negRelDag = e.explain("NegRel", ["a"]);
      assert.ok(negRelDag !== null);
      const negRelNodes = proof.findProofNodes(negRelDag, (n) => n.type === "NegatedAbsence");
      assert.equal(negRelNodes.length, 1);
      assert.equal(negRelNodes[0].node.val_pattern, undefined);
      assert.equal(negRelNodes[0].node.reason, "absent_in_stratum");
      assert.equal(typeof negRelNodes[0].node.stratum, "number");
      assert.equal(typeof negRelNodes[0].node.epoch, "number");
      assert.equal(
        proof.formatProofNodeLine(negRelNodes[0].id, negRelNodes[0].node),
        `#${negRelNodes[0].id} [NegatedAbsence] not Ban(a)`,
      );

      // 4. NegatedAbsence with val_pattern (lattice `not Score(x; 99)` -> value_mismatch)
      const negMisDag = e.explain("NegMis", ["hit"]);
      assert.ok(negMisDag !== null);
      const negMisNodes = proof.findProofNodes(negMisDag, (n) => n.type === "NegatedAbsence");
      assert.equal(negMisNodes.length, 1);
      assert.equal(negMisNodes[0].node.val_pattern, "99");
      assert.equal(negMisNodes[0].node.reason, "value_mismatch");
      assert.equal(negMisNodes[0].node.expected, "99");
      assert.equal(negMisNodes[0].node.actual, "10");
      assert.equal(typeof negMisNodes[0].node.stratum, "number");
      assert.equal(typeof negMisNodes[0].node.epoch, "number");
      assert.equal(
        proof.formatProofNodeLine(negMisNodes[0].id, negMisNodes[0].node),
        `#${negMisNodes[0].id} [NegatedAbsence] not Score(hit; 99)`,
      );

      // 4b. NegatedAbsence live `bottom_value` (absent lattice key, both with and without val_pattern)
      const negBotValDag = e.explain("NegBotVal", ["miss"]);
      assert.ok(negBotValDag !== null);
      const negBotValNodes = proof.findProofNodes(negBotValDag, (n) => n.type === "NegatedAbsence");
      assert.equal(negBotValNodes.length, 1);
      assert.equal(negBotValNodes[0].node.reason, "bottom_value");
      assert.equal(negBotValNodes[0].node.val_pattern, "99");
      assert.equal(negBotValNodes[0].node.expected, undefined);
      assert.equal(negBotValNodes[0].node.actual, undefined);
      assert.equal(
        proof.formatProofNodeLine(negBotValNodes[0].id, negBotValNodes[0].node),
        `#${negBotValNodes[0].id} [NegatedAbsence] not Score(miss; 99)`,
      );

      const negBotNoValDag = e.explain("NegBotNoVal", ["miss"]);
      assert.ok(negBotNoValDag !== null);
      const negBotNoValNodes = proof.findProofNodes(negBotNoValDag, (n) => n.type === "NegatedAbsence");
      assert.equal(negBotNoValNodes.length, 1);
      assert.equal(negBotNoValNodes[0].node.reason, "bottom_value");
      assert.equal(negBotNoValNodes[0].node.val_pattern, undefined);
      assert.equal(
        proof.formatProofNodeLine(negBotNoValNodes[0].id, negBotNoValNodes[0].node),
        `#${negBotNoValNodes[0].id} [NegatedAbsence] not Score(miss)`,
      );

      // 5. RuleDerivation with ProofAggregate (`group_key`, `matched_count`, `result`)
      const degDag = e.explain("Deg", ["a", 2n]);
      assert.ok(degDag !== null);
      const degRules = proof.findProofNodes(degDag, (n) => n.type === "RuleDerivation");
      assert.ok(degRules.length >= 1);
      const degRule = degRules[0];
      assert.equal(typeof degRule.node.rule_id, "number");
      assert.equal(typeof degRule.node.rule_name, "string");
      assert.equal(
        proof.formatProofNodeLine(degRule.id, degRule.node),
        `#${degRule.id} [Rule #${degRule.node.rule_id}] Deg(a, 2)`,
      );
      assert.ok(proof.getProofNodeDeps(degRule.node).length >= 1);
      const aggs = degRule.node.aggregates;
      assert.ok(Array.isArray(aggs) && aggs.length === 1);
      assert.deepEqual(aggs[0], {
        op: "count",
        rel: "Edge",
        group_key: ["a"],
        matched_count: 2,
        result: "2",
      });
      assert.deepEqual(proof.getProofNodeDeps(w.node), [w.node.prev_node, w.node.trigger_node]);
      assert.deepEqual(proof.getProofNodeDeps(nr.node), [nr.node.prior_node, nr.node.rhs_node]);
      assert.deepEqual(proof.getProofNodeDeps(negRelNodes[0].node), []);
      assert.deepEqual(proof.getProofNodeDeps(negMisNodes[0].node), []);
      assert.deepEqual(proof.getProofNodeDeps(negBotValNodes[0].node), []);

      // 6. Edge-case formatProofNodeLine & formatProofValue checks:
      //    - Narrowed with ALL THREE values distinct (`prior_value !== rhs_value !== narrowed_value`)
      //      to ensure formatter reads `narrowed_value` and NOT `rhs_value`
      assert.equal(
        proof.formatProofNodeLine(6, {
          type: "Narrowed",
          rel: "CustomIv",
          key: ["x"],
          prior_node: 4,
          rhs_node: 5,
          prior_value: { $interval: { lo: "0", hi: null } },
          rhs_value: { $interval: { lo: "10", hi: "50" } },
          narrowed_value: { $interval: { lo: "0", hi: "50" } },
          step: 1,
        }),
        "#6 [Narrowed] CustomIv(x): [0, +∞] -> [0, 50]",
      );
      //    - Widened with IntervalEmpty (`∅`) and unbounded `[-∞, +∞]`
      assert.equal(
        proof.formatProofNodeLine(6, {
          type: "Widened",
          rel: "EmptyIv",
          key: ["x"],
          prev_node: 1,
          trigger_node: 2,
          prev_value: { $interval: "empty" },
          trigger_value: { $interval: { lo: "0", hi: "1" } },
          joined_value: { $interval: { lo: "0", hi: "1" } },
          widened_value: { $interval: { lo: null, hi: null } },
          upgrades_count: 2,
          threshold_k: 2,
        }),
        "#6 [Widened] EmptyIv(x): ∅ -> [-∞, +∞]",
      );
      //    - NegatedAbsence with falsy val_pattern (`false`, `0`, `""`)
      assert.equal(
        proof.formatProofNodeLine(7, {
          type: "NegatedAbsence",
          rel: "Flag",
          key_pattern: ["k"],
          val_pattern: false,
        }),
        "#7 [NegatedAbsence] not Flag(k; false)",
      );
      assert.equal(
        proof.formatProofNodeLine(8, {
          type: "NegatedAbsence",
          rel: "Rank",
          key_pattern: ["k"],
          val_pattern: 0,
        }),
        "#8 [NegatedAbsence] not Rank(k; 0)",
      );
      assert.equal(
        proof.formatProofNodeLine(9, {
          type: "NegatedAbsence",
          rel: "Tag",
          key_pattern: ["k"],
          val_pattern: "",
        }),
        "#9 [NegatedAbsence] not Tag(k; )",
      );
      //    - formatProofValue on BigInt & Custom sentinels
      assert.equal(proof.formatProofValue(9007199254740993n), "9007199254740993");
      assert.equal(proof.formatProofValue({ $custom: 7, payload: "deadbeef" }), "Custom(#7:0xdeadbeef)");
      assert.equal(proof.formatProofValue({ $custom: 7, payload: "" }), "Custom(#7)");

      return JSON.stringify({
        bagTree,
        bagSummary,
        zeroBagLine: proof.formatProofNodeLine(zeroBagJoins[0].id, zeroBagJoins[0].node),
        ctrTree,
        ctrSummary,
        unbInfLine: proof.formatProofNodeLine(unbInf.id, unbInf.node),
        negRelLine: proof.formatProofNodeLine(negRelNodes[0].id, negRelNodes[0].node),
        negMisLine: proof.formatProofNodeLine(negMisNodes[0].id, negMisNodes[0].node),
        negBotValLine: proof.formatProofNodeLine(negBotValNodes[0].id, negBotValNodes[0].node),
        negBotNoValLine: proof.formatProofNodeLine(negBotNoValNodes[0].id, negBotNoValNodes[0].node),
        degAgg: aggs[0],
      });
    } finally {
      e.dispose();
    }
  }

  const outputs = BACKENDS.map((b) => ({ label: b.label, out: runProofSuite(b) }));
  if (outputs.length > 1) {
    assert.equal(outputs[1].out, outputs[0].out, "JS ESM vs Wasm-GC ProofNode parity diff!");
  }
});

test("issue #90: structuredClone round-trip for DatalogError and all 5 DatalogValue types", () => {
  // 1. DatalogError.toJSON() / DatalogError.fromJSON()
  assert.equal(typeof DatalogError.fromJSON, "function", "DatalogError.fromJSON must exist");
  const origErr = assertDatalogError(
    () => validateProgram("lat Bad(k: Str; v: Max<Int>). Bad(k; v) :- Bad(k; v), v < 10."),
    "E006",
    "NonMonotoneLatticeRead",
  );
  assert.equal(typeof origErr.toJSON, "function", "DatalogError.prototype.toJSON must exist");
  const clonedErrPayload = structuredClone(origErr.toJSON());
  const revivedFromClone = DatalogError.fromJSON(clonedErrPayload);
  assert.equal(revivedFromClone instanceof DatalogError, true);
  assert.equal(DatalogError.isDatalogError(revivedFromClone), true);
  assert.equal(revivedFromClone.code, origErr.code);
  assert.equal(revivedFromClone.kind, origErr.kind);
  assert.equal(revivedFromClone.message, origErr.message);
  assert.equal(revivedFromClone.diagnostic, origErr.diagnostic);
  assert.deepEqual(revivedFromClone.span, origErr.span);
  assert.equal(revivedFromClone.source, origErr.source);
  assert.equal(revivedFromClone.hint, origErr.hint);

  const revivedFromJson = DatalogError.fromJSON(JSON.parse(JSON.stringify(origErr)));
  assert.equal(revivedFromJson instanceof DatalogError, true);
  assert.equal(revivedFromJson.code, origErr.code);
  assert.equal(revivedFromJson.kind, origErr.kind);
  assert.equal(revivedFromJson.diagnostic, origErr.diagnostic);
  assert.deepEqual(revivedFromJson.span, origErr.span);

  // Invalid payload rejected cleanly
  assertDatalogError(() => DatalogError.fromJSON({ bogus: 1 }), "E015", "DecodeError");

  // 2. reviveDatalogValue() restores all 5 brands + ValSet[Symbol.iterator] recursively
  assert.equal(typeof core.reviveDatalogValue, "function", "reviveDatalogValue must be exported from @latticelog/core");
  assert.equal(typeof wasmMod.reviveDatalogValue, "function", "reviveDatalogValue must be exported from @latticelog/core/wasm");

  const payload = {
    rows: [
      {
        id: 9007199254740993n,
        f: float(1.0),
        s: valSet([1n, float(2.5), interval(0n, 10n), intervalEmpty(), top(), custom(7, "deadbeef")]),
        iv: interval(null, 42n),
        empty: intervalEmpty(),
        t: top(),
        c: custom(3, "cafe"),
        plain: { kind: "user", name: "alice" },
      },
    ],
  };
  const cloned = structuredClone(payload);
  assert.equal(isFloatValue(cloned.rows[0].f), false, "precondition: structuredClone strips brands");
  assert.equal(isValSet(cloned.rows[0].s), false, "precondition: structuredClone strips ValSet brand");

  const revived = core.reviveDatalogValue(cloned);
  const r = revived.rows[0];
  assert.equal(r.id, 9007199254740993n);
  assert.equal(isFloatValue(r.f), true);
  assert.equal(r.f.value, 1.0);
  assert.equal(isValSet(r.s), true);
  assert.equal(r.s.size, 6);
  const iterElems = Array.from(r.s);
  assert.equal(iterElems[0], 1n);
  assert.equal(isFloatValue(iterElems[1]), true);
  assert.equal(isIntervalValue(iterElems[2]), true);
  assert.equal(isIntervalValue(iterElems[3]), true);
  assert.equal(iterElems[3].empty, true);
  assert.equal(isTopValue(iterElems[4]), true);
  assert.equal(isCustomValue(iterElems[5]), true);
  assert.equal(iterElems[5].tag, 7);
  assert.equal(iterElems[5].payload, "deadbeef");
  assert.equal(isIntervalValue(r.iv), true);
  assert.equal(r.iv.empty, false);
  assert.equal(r.iv.lo, null);
  assert.equal(r.iv.hi, 42n);
  assert.equal(isIntervalValue(r.empty), true);
  assert.equal(r.empty.empty, true);
  assert.equal(isTopValue(r.t), true);
  assert.equal(isCustomValue(r.c), true);
  assert.deepEqual(r.plain, { kind: "user", name: "alice" });

  // Revived values can be fed directly back into Engine.addFact (Any column proves FloatValue brand preserved as 1.0 Float, not Int)
  const eng = new Engine();
  try {
    eng.loadProgram(`
      rel Row(k: Str, a: Any, s: Set, iv: Interval).
    `);
    assert.equal(eng.addFact("Row", ["k1", r.f, valSet([1n, 2n]), r.iv]), true);
    eng.run();
    const out = eng.query("Row");
    assert.equal(out.length, 1);
    assert.equal(isFloatValue(out[0].a), true);
    assert.equal(out[0].a.value, 1.0);
    assert.equal(isValSet(out[0].s), true);
    assert.equal(isIntervalValue(out[0].iv), true);
    assert.equal(out[0].iv.hi, 42n);
  } finally {
    eng.dispose();
  }
});

test("issue #90: queryJsonRaw(), validateProgramWith(), and EngineSlot.schemas cache isolation (dual-backend)", () => {
  const dsl = `
    rel Edge(a: Str, b: Str, w: Int).
    lat Dist(n: Str; d: Min<Int>).
    Dist("a"; 0).
    Dist(b; d + w) :- Dist(a; d), Edge(a, b, w).
  `;

  const customDsl = `
    rel In(x: Int).
    lat Out(k: Str; v: MyLat).
    Out("k"; my_lift(x)) :- In(x).
  `;

  const outputs = BACKENDS.map((b) => {
    const validateWith = b.label === "js-esm"
      ? core.validateProgramWith
      : sharedWasmRuntime.validateProgramWith;
    assert.equal(typeof validateWith, "function", `[${b.label}] validateProgramWith must be exported`);

    // Missing custom lattice/fn fails static check
    assertDatalogError(() => validateWith(customDsl), "E007", "UnknownLattice");
    assertDatalogError(
      () => validateWith(customDsl, { customLattices: ["MyLat"] }),
      "E008",
      "UnknownFunction",
    );

    // Providing customLattices + customFns succeeds
    const plan = validateWith(customDsl, {
      customLattices: ["MyLat"],
      customFns: [{ name: "my_lift", arity: 1, isMonotone: true }],
    });
    assert.equal(plan.rule_count, 1);

    // Non-monotone customFn inside recursive lattice rule triggers E006
    const recDsl = `
      lat S(k: Str; v: MyLat).
      S(k; bad_fn(v)) :- S(k; v).
    `;
    assertDatalogError(
      () => validateWith(recDsl, {
        customLattices: ["MyLat"],
        customFns: [{ name: "bad_fn", arity: 1, isMonotone: false }],
      }),
      "E006",
      "NonMonotoneLatticeRead",
    );

    // queryJsonRaw + EngineSlot.schemas cache lifecycle (loadProgram, fork, reset, loadJsonDoc)
    const eng = b.createEngine({ enableProvenance: true });
    try {
      assert.equal(typeof eng.queryJsonRaw, "function", `[${b.label}] Engine.queryJsonRaw must exist`);
      eng.loadProgram(dsl);
      eng.addFacts("Edge", [["a", "b", 3n], ["b", "c", 9007199254740993n]]);
      eng.run();

      const rawStr = eng.queryJsonRaw("Dist");
      assert.equal(typeof rawStr, "string");
      assert.equal(rawStr, JSON.stringify(eng.query("Dist", { intEncoding: "string" })));

      const rawTagged = eng.queryJsonRaw("Dist", { intEncoding: "tagged" });
      assert.equal(rawTagged.includes('"$i64"'), true);

      const rawNumErr = assertDatalogError(
        () => eng.queryJsonRaw("Dist", { intEncoding: "number" }),
        "E014",
        "JsonPrecisionError",
      );
      assert.ok(rawNumErr.message.length > 0);
      assertDatalogError(() => eng.queryJsonRaw("NoSuchRel"), "E005", "UnknownRelation");

      // Schema cache isolation across fork(): extending child program does NOT leak into parent
      const child = eng.fork();
      try {
        child.loadProgram("rel Extra(x: Int).");
        assert.equal(child.addFact("Extra", [7]), true);
        assertDatalogError(() => eng.addFact("Extra", [7]), "E005", "UnknownRelation");
      } finally {
        child.dispose();
      }

      // Schema cache invalidation on reset()
      eng.reset();
      assertDatalogError(() => eng.addFact("Edge", ["a", "b", 1]), "E005", "UnknownRelation");
      assertDatalogError(() => eng.queryJsonRaw("Dist"), "E005", "UnknownRelation");

      // loadJsonDoc refreshes schema cache for dynamically declared doc tables
      eng.loadJsonDoc({ a: 1 }, { prefix: "Doc" });
      assert.equal(JSON.parse(eng.queryJsonRaw("Docj_val")).length > 0, true);

      return JSON.stringify({ plan, rawStr, rawTagged });
    } finally {
      eng.dispose();
    }
  });

  if (outputs.length > 1) {
    assert.equal(outputs[1], outputs[0], "JS ESM vs Wasm-GC issue #90 parity diff!");
  }
});

test("issue #90: strict CSP precompiled WebAssembly.Module, non-poisoning cachedSupport, instantiateStreaming, createWasmEngine cache & distinct SDK error codes", async () => {
  const { execFileSync } = await import("node:child_process");
  const runSub = (code) => {
    const out = execFileSync(process.execPath, ["--input-type=module", "-e", code], {
      cwd: path.resolve(__dirname, ".."),
      encoding: "utf8",
    });
    return out.trim();
  };

  // 1. new Engine() imported ONLY from @latticelog/core/wasm throws E_WASM_INIT_REQUIRED (not E_DISPOSED)
  const initErrCode = runSub(`
    import { Engine, DatalogError } from "./dist/wasm-node.js";
    try {
      new Engine();
      throw new Error("expected throw");
    } catch (e) {
      if (!(e instanceof DatalogError)) throw new Error("not DatalogError: " + e);
      console.log(JSON.stringify({ code: e.code, kind: e.kind }));
    }
  `);
  assert.deepEqual(JSON.parse(initErrCode), {
    code: "E_WASM_INIT_REQUIRED",
    kind: "WasmInitRequired",
  });

  // 2. Unsupported runtime throws E_WASM_UNSUPPORTED (not E017)
  const unsupCode = runSub(`
    const OrigModule = WebAssembly.Module;
    WebAssembly.Module = class FakeMod {
      constructor() {}
      static imports() { return [{ module: "wasm:js-string", name: "length", kind: "function" }]; }
    };
    const { loadWasmRuntime, supportsWasmRuntime, DatalogError } = await import("./dist/wasm-browser.js");
    if (supportsWasmRuntime() !== false) throw new Error("expected false");
    try {
      await loadWasmRuntime();
      throw new Error("expected throw");
    } catch (e) {
      if (!(e instanceof DatalogError)) throw new Error("not DatalogError: " + e);
      console.log(JSON.stringify({ code: e.code, kind: e.kind }));
    }
  `);
  assert.deepEqual(JSON.parse(unsupCode), {
    code: "E_WASM_UNSUPPORTED",
    kind: "WasmUnsupported",
  });

  if (!WASM_SUPPORTED) return;

  // 3. Strict CSP: dynamic WebAssembly.Module throws CompileError ->
  //    (a) supportsWasmRuntime() does NOT poison cachedSupport
  //    (b) precompiled WebAssembly.Module succeeds on BOTH wasm-node & wasm-browser without hitting probe
  //    (c) precompiled module missing js-string builtins throws E_WASM_UNSUPPORTED
  const cspRes = runSub(`
    import fs from "node:fs";
    const bytes = fs.readFileSync("./dist/latticelog_core.wasm");
    const precompiled = new WebAssembly.Module(bytes, { builtins: ["js-string"], importedStringConstants: "_" });
    const unbuilt = new WebAssembly.Module(bytes); // missing js-string builtins

    const OrigMod = WebAssembly.Module;
    let dynamicCompileCalls = 0;
    const CspBlockedMod = new Proxy(OrigMod, {
      construct() {
        dynamicCompileCalls++;
        throw new WebAssembly.CompileError("Refused to compile or instantiate WebAssembly module because 'wasm-unsafe-eval' is not an allowed source of script");
      },
    });
    WebAssembly.Module = CspBlockedMod;

    const wasmNode = await import("./dist/wasm-node.js");
    const wasmBrowser = await import("./dist/wasm-browser.js");

    const supUnderCsp = wasmNode.supportsWasmRuntime();
    if (supUnderCsp !== false) throw new Error("expected false under CSP");
    const callsBeforePre = dynamicCompileCalls;

    const rtNode = await wasmNode.loadWasmRuntime(precompiled);
    const rtBrowser = await wasmBrowser.loadWasmRuntime(precompiled);
    if (dynamicCompileCalls !== callsBeforePre) {
      throw new Error("precompiled Module invoked dynamic probe! delta=" + (dynamicCompileCalls - callsBeforePre));
    }
    const verNode = rtNode.version();
    const verBrowser = rtBrowser.version();

    let unbuiltErr = null;
    try {
      await wasmBrowser.loadWasmRuntime(unbuilt);
    } catch (e) {
      unbuiltErr = { code: e.code, kind: e.kind, msg: e.message };
    }

    // Restore CSP and confirm cachedSupport was NOT poisoned!
    WebAssembly.Module = OrigMod;
    const supAfterRestore = wasmNode.supportsWasmRuntime();

    console.log(JSON.stringify({ supUnderCsp, verNode, verBrowser, unbuiltErr, supAfterRestore }));
  `);
  const parsedCsp = JSON.parse(cspRes);
  assert.equal(parsedCsp.supUnderCsp, false);
  assert.equal(parsedCsp.verNode, EXPECTED_CORE_VERSION);
  assert.equal(parsedCsp.verBrowser, EXPECTED_CORE_VERSION);
  assert.equal(parsedCsp.unbuiltErr?.code, "E_WASM_UNSUPPORTED");
  assert.equal(parsedCsp.unbuiltErr?.kind, "WasmUnsupported");
  assert.equal(parsedCsp.supAfterRestore, true, "CSP CompileError must NOT poison cachedSupport");

  // 4. wasm-browser instantiateStreaming on Response & Promise<Response> (+ fallback on non-wasm MIME)
  const streamRes = runSub(`
    import fs from "node:fs";
    const bytes = fs.readFileSync("./dist/latticelog_core.wasm");
    let streamCalls = 0;
    const origStream = WebAssembly.instantiateStreaming;
    WebAssembly.instantiateStreaming = async (resp, imports, opts) => {
      streamCalls++;
      return origStream.call(WebAssembly, resp, imports, opts);
    };
    const { loadWasmRuntime } = await import("./dist/wasm-browser.js");
    const r1 = new Response(bytes, { headers: { "content-type": "application/wasm" } });
    const rt1 = await loadWasmRuntime(r1);
    const rt2 = await loadWasmRuntime(Promise.resolve(new Response(bytes, { headers: { "content-type": "application/wasm" } })));
    const rBadMime = new Response(bytes, { headers: { "content-type": "text/plain" } });
    const rt3 = await loadWasmRuntime(rBadMime);
    console.log(JSON.stringify({ streamCalls, v1: rt1.version(), v2: rt2.version(), v3: rt3.version() }));
  `);
  const parsedStream = JSON.parse(streamRes);
  assert.ok(parsedStream.streamCalls >= 2, `expected instantiateStreaming to be used, got ${parsedStream.streamCalls}`);
  assert.equal(parsedStream.v1, EXPECTED_CORE_VERSION);
  assert.equal(parsedStream.v2, EXPECTED_CORE_VERSION);
  assert.equal(parsedStream.v3, EXPECTED_CORE_VERSION);

  // 5. createWasmEngine() caches default runtime across repeated & concurrent calls
  const cacheRes = runSub(`
    let instCalls = 0;
    const origInst = WebAssembly.instantiate;
    WebAssembly.instantiate = async (...args) => {
      instCalls++;
      return origInst.apply(WebAssembly, args);
    };
    const { createWasmEngine } = await import("./dist/wasm-node.js");
    const engines = await Promise.all([createWasmEngine(), createWasmEngine(), createWasmEngine()]);
    const e4 = await createWasmEngine();
    for (const e of [...engines, e4]) {
      e.loadProgram("rel A(x: Int).");
      e.addFact("A", [1]);
      e.run();
      if (e.query("A").length !== 1) throw new Error("engine failed");
      e.dispose();
    }
    console.log(JSON.stringify({ instCalls }));
  `);
  assert.equal(JSON.parse(cacheRes).instCalls, 1, "createWasmEngine() must reuse cached default runtime");
});

test("issue #90 adversarial: map(reviveDatalogValue) >128, cross-realm, invalid/non-enum plain objects, DatalogError.fromJSON strictness, queryJsonRaw colEncodings, clone cancel, foreign Wasm module & cache retry", async () => {
  const vm = await import("node:vm");
  const { execFileSync } = await import("node:child_process");

  // P1-1: rows.map(reviveDatalogValue) on 135 rows must not pass array index as depth
  const manyRows = Array.from({ length: 135 }, (_, i) =>
    structuredClone({ idx: i, f: float(1.5), s: valSet([BigInt(i)]) }),
  );
  const revivedRows = manyRows.map(core.reviveDatalogValue);
  assert.equal(revivedRows.length, 135);
  assert.equal(isFloatValue(revivedRows[134].f), true);
  assert.equal(isValSet(revivedRows[134].s), true);
  assert.deepEqual(Array.from(revivedRows[134].s), [134n]);

  // P1-2: Unrelated plain objects with invalid fields & non-enumerable keys preserved without throwing/dropping
  const tricky = {
    nanFloat: { kind: "float", value: Number.NaN },
    infFloat: { kind: "float", value: Number.POSITIVE_INFINITY },
    nonHexCustom: { kind: "custom", tag: 1, payload: "hello" },
    badTagCustom: { kind: "custom", tag: 1.5, payload: "abcd" },
    badInterval: { kind: "interval", empty: false, lo: 0.5, hi: 1.5 },
    hugeInterval: { kind: "interval", empty: false, lo: 1n << 70n, hi: null },
  };
  const revTricky = core.reviveDatalogValue(tricky);
  assert.equal(isFloatValue(revTricky.nanFloat), false);
  assert.equal(Number.isNaN(revTricky.nanFloat.value), true);
  assert.equal(isFloatValue(revTricky.infFloat), false);
  assert.equal(isCustomValue(revTricky.nonHexCustom), false);
  assert.equal(revTricky.nonHexCustom.payload, "hello");
  assert.equal(isCustomValue(revTricky.badTagCustom), false);
  assert.equal(isIntervalValue(revTricky.badInterval), false);
  assert.equal(isIntervalValue(revTricky.hugeInterval), false);

  const nonEnumObj = { kind: "float", extra: "keep" };
  Object.defineProperty(nonEnumObj, "value", { value: 42, enumerable: false });
  const revNonEnum = core.reviveDatalogValue(nonEnumObj);
  assert.equal(isFloatValue(revNonEnum), false);
  assert.equal(revNonEnum.extra, "keep");

  // P1-5: Cross-realm plain objects from vm.runInNewContext
  const foreignObj = vm.runInNewContext('({ f: { kind: "float", value: 3.14 }, t: { kind: "top" }, s: { kind: "set", elements: [1n, 2n], size: 2 } })');
  const revForeign = core.reviveDatalogValue(foreignObj);
  assert.equal(isFloatValue(revForeign.f), true);
  assert.equal(revForeign.f.value, 3.14);
  assert.equal(isTopValue(revForeign.t), true);
  assert.equal(isValSet(revForeign.s), true);
  assert.deepEqual(Array.from(revForeign.s), [1n, 2n]);

  // P2-3: DatalogError.fromJSON strict span & stack validation
  assertDatalogError(() => DatalogError.fromJSON({ code: "E001", kind: "Syntax", message: "m", span: null }), "E015", "DecodeError");
  assertDatalogError(() => DatalogError.fromJSON({ code: "E001", kind: "Syntax", message: "m", span: { offset: -1, length: 1, line: 1, column: 1 } }), "E015", "DecodeError");
  assertDatalogError(() => DatalogError.fromJSON({ code: "E001", kind: "Syntax", message: "m", span: { offset: 0, length: 1.5, line: 1, column: 1 } }), "E015", "DecodeError");
  assertDatalogError(() => DatalogError.fromJSON({ code: "E001", kind: "Syntax", message: "m", stack: 123 }), "E015", "DecodeError");

  // P2-6: queryJsonRaw with colEncodings & prototype-key column name (`toString`)
  const eng = new Engine();
  try {
    eng.loadProgram("rel Obj(id: Int, toString: Int).");
    eng.addFact("Obj", [42n, 9007199254740993n]);
    eng.run();
    const rawMixed = eng.queryJsonRaw("Obj", {
      intEncoding: "string",
      colEncodings: { id: "number" },
    });
    assert.deepEqual(JSON.parse(rawMixed), [{ id: 42, toString: "9007199254740993" }]);
  } finally {
    eng.dispose();
  }

  if (!WASM_SUPPORTED) return;

  const runSub = (code) =>
    execFileSync(process.execPath, ["--input-type=module", "-e", code], {
      cwd: path.resolve(__dirname, ".."),
      encoding: "utf8",
    }).trim();

  // P1-3 + P1-4 + P2-1 + P2-6: structural Response without clone(), tee body cancel on streaming success,
  // foreign Wasm module -> E015 (not E_WASM_UNSUPPORTED), Promise<WebAssembly.Module> under CSP,
  // and createWasmEngine() retry recovery after transient failure.
  const advOut = runSub(`
    import fs from "node:fs";
    const bytes = fs.readFileSync("./dist/latticelog_core.wasm");
    const precompiled = new WebAssembly.Module(bytes, { builtins: ["js-string"], importedStringConstants: "_" });

    // Minimal valid Wasm module importing ("env", "foo") -> 0 js-string imports
    const foreignMod = new WebAssembly.Module(new Uint8Array([
      0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
      0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
      0x02, 0x0b, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x03, 0x66, 0x6f, 0x6f, 0x00, 0x00,
    ]));

    const wasmBrowser = await import("./dist/wasm-browser.js");

    // 1. Structural WasmResponseLike with body & headers but NO clone() must succeed
    const structuralResp = {
      ok: true,
      status: 200,
      body: { fake: true },
      headers: { get: () => "application/wasm" },
      async arrayBuffer() { return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength); },
    };
    const rtStruct = await wasmBrowser.loadWasmRuntime(structuralResp);

    // 2. Streaming Response cancels unused clone body on success
    let canceled = false;
    const realResp = new Response(bytes, { headers: { "content-type": "application/wasm" } });
    const origClone = realResp.clone.bind(realResp);
    realResp.clone = () => {
      const c = origClone();
      const origCancel = c.body.cancel.bind(c.body);
      c.body.cancel = (...a) => { canceled = true; return origCancel(...a); };
      return c;
    };
    const rtStream = await wasmBrowser.loadWasmRuntime(realResp);

    // 3. Foreign precompiled module with ("env", "foo") import -> E015 DecodeError (NOT E_WASM_UNSUPPORTED)
    let foreignCode = null;
    try {
      await wasmBrowser.loadWasmRuntime(foreignMod);
    } catch (e) {
      foreignCode = e.code;
    }

    // 4. Promise<WebAssembly.Module> works under strict CSP
    const OrigMod = WebAssembly.Module;
    WebAssembly.Module = new Proxy(OrigMod, {
      construct() { throw new WebAssembly.CompileError("CSP blocked"); },
    });
    const rtPromMod = await wasmBrowser.loadWasmRuntime(Promise.resolve(precompiled));
    WebAssembly.Module = OrigMod;

    // 5. createWasmEngine() recovers cleanly after a transient failure
    let fetchAttempt = 0;
    globalThis.fetch = async () => {
      fetchAttempt++;
      if (fetchAttempt === 1) throw new Error("transient network error");
      return new Response(bytes, { headers: { "content-type": "application/wasm" } });
    };
    let firstFailed = false;
    try {
      await wasmBrowser.createWasmEngine();
    } catch {
      firstFailed = true;
    }
    const recoveredEng = await wasmBrowser.createWasmEngine();
    const recoveredOk = recoveredEng.backend === "wasm-gc";
    recoveredEng.dispose();

    console.log(JSON.stringify({
      structVer: rtStruct.version(),
      streamVer: rtStream.version(),
      canceled,
      foreignCode,
      promModVer: rtPromMod.version(),
      firstFailed,
      recoveredOk,
    }));
  `);
  const parsed = JSON.parse(advOut);
  assert.equal(parsed.structVer, EXPECTED_CORE_VERSION);
  assert.equal(parsed.streamVer, EXPECTED_CORE_VERSION);
  assert.equal(parsed.canceled, true, "unused fallbackResp.body must be canceled on streaming success");
  assert.equal(parsed.foreignCode, "E015", "foreign Wasm module link error must throw E015, not E_WASM_UNSUPPORTED");
  assert.equal(parsed.promModVer, EXPECTED_CORE_VERSION);
  assert.equal(parsed.firstFailed, true);
  assert.equal(parsed.recoveredOk, true, "createWasmEngine() must recover after transient failure");
});

test("issue #101/#102: validateProgramDiagnostics() returns multi-diagnostics, plan, and decl_spans (dual-backend)", () => {
  const outputs = [];
  for (const b of BACKENDS) {
    const validateDiags = b.label === "js-esm"
      ? core.validateProgramDiagnostics
      : sharedWasmRuntime.validateProgramDiagnostics;
    assert.equal(typeof validateDiags, "function", `[${b.label}] validateProgramDiagnostics must be exported`);

    const validDsl = `
      rel Edge(src: Str, dst: Str).
      lat Dist(node: Str; d: Min<Int>).
      @rule("base")
      Dist(x; 0) :- Edge(x, _).
    `;
    const okRep = validateDiags(validDsl);
    assert.equal(okRep.diagnostics.length, 0);
    assert.ok(okRep.plan);
    assert.equal(okRep.plan.rule_count, 1);
    assert.equal(okRep.decl_spans.length, 2);
    assert.equal(okRep.decl_spans[0].name, "Edge");
    assert.equal(okRep.decl_spans[0].is_lattice, false);
    assert.equal(okRep.decl_spans[1].name, "Dist");
    assert.equal(okRep.decl_spans[1].is_lattice, true);
    assert.equal(
      validDsl.slice(okRep.decl_spans[1].name_span.offset, okRep.decl_spans[1].name_span.offset + okRep.decl_spans[1].name_span.length),
      "Dist",
    );

    const multiErrDsl = `
      rel A(x: Str).
      rel B(x: Int).
      B(x) :- A(x).
      C(x) :- A(x).
    `;
    const errRep = validateDiags(multiErrDsl);
    assert.equal(errRep.plan, undefined);
    assert.ok(errRep.diagnostics.length >= 2);
    assert.equal(errRep.decl_spans.length, 2);

    const customRep = validateDiags(
      `lat Cust(k: Str; v: MyLat). rel Out(k: Str, y: Any). Out(k, y) :- Cust(k; v), let y = my_fn(v).`,
      { customLattices: ["MyLat"], customFns: [{ name: "my_fn", arity: 1, isMonotone: true }] },
    );
    assert.equal(customRep.diagnostics.length, 0);
    assert.ok(customRep.plan);

    outputs.push(JSON.stringify({ okRep, errRep, customRep }));
  }

  if (outputs.length > 1) {
    assert.equal(outputs[1], outputs[0], "JS ESM vs Wasm-GC validateProgramDiagnostics parity diff!");
  }
});
