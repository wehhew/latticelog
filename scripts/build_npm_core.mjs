#!/usr/bin/env node
/**
 * Unified build, bundling, declaration emit, and dual-backend smoke/test script
 * for `@latticelog/core` (`bindings/js/`).
 *
 * Flags:
 *   --smoke         Run JS ESM (+ Wasm-GC when supported) byte-exact parity smoke + createRequire check.
 *   --require-wasm  Fail if the current Node runtime does not support Wasm-GC js-string builtins.
 *   --test          Run --smoke plus `node --test bindings/js/test/*.test.mjs`.
 *   --verify-pack   Run publint --strict, attw, isolated consumer tsc (node16/nodenext/bundler/Disposable),
 *                   createRequire, and esbuild/Vite/Webpack 5 tree-shaking verification.
 */

import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import zlib from "node:zlib";

export const EXPECTED_VERSION = "0.3.0";
export const EXPECTED_PACKAGE_VERSION = "0.3.0";
const ESBUILD_VERSION = "0.28.2";
const TSC_VERSION = "5.9.3";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "..");
const JS_DIR = path.join(REPO_ROOT, "bindings", "js");
const BRIDGE_DIR = path.join(JS_DIR, "bridge");
const UNIVERSAL_DIR = path.join(REPO_ROOT, "bindings", "wasm-universal");
const DIST_DIR = path.join(JS_DIR, "dist");

const isWin = process.platform === "win32";

function runCmd(cmd, args, opts = {}) {
  const needsShell = isWin && /\.(cmd|bat)$/i.test(cmd);
  const res = spawnSync(cmd, args, {
    stdio: "inherit",
    shell: needsShell,
    ...opts,
  });
  if (res.error) throw res.error;
  if (res.status !== 0) {
    throw new Error(
      `Command failed (exit ${res.status}): ${cmd} ${args.join(" ")}`,
    );
  }
}

function getToolDirs() {
  const dirs = [];
  if (process.env.LATTICELOG_NPM_TOOLS_DIR) {
    dirs.push(process.env.LATTICELOG_NPM_TOOLS_DIR);
  }
  dirs.push(JS_DIR);
  dirs.push(path.join(os.tmpdir(), "latticelog-npm-tools"));
  return dirs;
}

function resolveBin(envVar, localName, fallbackPkg) {
  const fromEnv = process.env[envVar];
  if (fromEnv && fs.existsSync(fromEnv)) {
    return { cmd: fromEnv, prefixArgs: [] };
  }
  const ext = isWin ? ".cmd" : "";
  for (const dir of getToolDirs()) {
    const candidate = path.join(dir, "node_modules", ".bin", `${localName}${ext}`);
    if (fs.existsSync(candidate)) {
      return { cmd: candidate, prefixArgs: [] };
    }
  }
  return {
    cmd: isWin ? "npx.cmd" : "npx",
    prefixArgs: ["--yes", fallbackPkg],
  };
}

function findBridgeArtifact(target, ext) {
  const candidates = [
    path.join(
      BRIDGE_DIR,
      "_build",
      target,
      "release",
      "build",
      "wehhew",
      "latticelog_js_bridge",
      `latticelog_js_bridge.${ext}`,
    ),
    path.join(
      BRIDGE_DIR,
      "_build",
      target,
      "release",
      "build",
      `latticelog_js_bridge.${ext}`,
    ),
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  throw new Error(
    `Missing MoonBit bridge artifact for target=${target}: checked ${candidates.join(", ")}`,
  );
}

function findUniversalWasmArtifact() {
  const candidates = [
    path.join(
      UNIVERSAL_DIR,
      "_build",
      "wasm",
      "release",
      "build",
      "wehhew",
      "latticelog_wasm_universal",
      "latticelog_wasm_universal.wasm",
    ),
    path.join(
      UNIVERSAL_DIR,
      "_build",
      "wasm",
      "release",
      "build",
      "latticelog_wasm_universal.wasm",
    ),
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  throw new Error(
    `Missing universal linear Wasm artifact: checked ${candidates.join(", ")}`,
  );
}

function gzip9Size(buf) {
  return zlib.gzipSync(buf, { level: 9 }).length;
}

function formatKb(bytes) {
  return `${(bytes / 1024).toFixed(1)} KiB`;
}

function printSizeTable() {
  const entries = fs
    .readdirSync(DIST_DIR)
    .filter((f) => f.endsWith(".js") || f.endsWith(".wasm"))
    .sort();
  console.log("\n=== @latticelog/core dist artifact sizes ===");
  for (const name of entries) {
    const p = path.join(DIST_DIR, name);
    const buf = fs.readFileSync(p);
    const gz = gzip9Size(buf);
    console.log(
      `  ${name.padEnd(26)} raw=${String(buf.length).padStart(7)} B (${formatKb(buf.length).padStart(9)}) | gz9=${String(gz).padStart(7)} B (${formatKb(gz).padStart(9)})`,
    );
  }
}

function verifySplittingIsolation() {
  const files = fs.readdirSync(DIST_DIR).filter((f) => f.endsWith(".js"));
  for (const name of files) {
    if (name === "index.js" || name === "bridge-js.js") continue;
    const text = fs.readFileSync(path.join(DIST_DIR, name), "utf8");
    if (text.includes("bridge-js.js")) {
      throw new Error(
        `Bundle isolation violated: dist/${name} references bridge-js.js (must be tree-shakable for Wasm/Proof/SARIF consumers)`,
      );
    }
  }
  const indexText = fs.readFileSync(path.join(DIST_DIR, "index.js"), "utf8");
  if (!indexText.includes("./bridge-js.js")) {
    throw new Error("dist/index.js must import external ./bridge-js.js");
  }
  for (const browserEntry of ["wasm-browser.js", "wasm-linear-browser.js"]) {
    const text = fs.readFileSync(path.join(DIST_DIR, browserEntry), "utf8");
    if (text.includes("node:")) {
      throw new Error(`dist/${browserEntry} must not contain any node:* imports`);
    }
  }
}

function buildAll() {
  console.log("=== 1. MoonBit bridge & universal linear Wasm strict check & release build ===");
  const moonCmd = isWin ? "moon.exe" : "moon";
  runCmd(moonCmd, ["-C", BRIDGE_DIR, "check", "--target", "js", "--deny-warn"]);
  runCmd(moonCmd, [
    "-C",
    BRIDGE_DIR,
    "check",
    "--target",
    "wasm-gc",
    "--deny-warn",
  ]);
  runCmd(moonCmd, [
    "-C",
    UNIVERSAL_DIR,
    "check",
    "--target",
    "wasm",
    "--deny-warn",
  ]);
  runCmd(moonCmd, ["-C", BRIDGE_DIR, "build", "--target", "js", "--release"]);
  runCmd(moonCmd, [
    "-C",
    BRIDGE_DIR,
    "build",
    "--target",
    "wasm-gc",
    "--release",
  ]);
  runCmd(moonCmd, [
    "-C",
    UNIVERSAL_DIR,
    "build",
    "--target",
    "wasm",
    "--release",
    "--strip",
  ]);

  const rawJsPath = findBridgeArtifact("js", "js");
  const rawWasmPath = findBridgeArtifact("wasm-gc", "wasm");
  const rawUniversalWasmPath = findUniversalWasmArtifact();

  fs.rmSync(DIST_DIR, { recursive: true, force: true });
  fs.mkdirSync(DIST_DIR, { recursive: true });

  fs.copyFileSync(rawWasmPath, path.join(DIST_DIR, "latticelog_core.wasm"));
  fs.copyFileSync(
    rawUniversalWasmPath,
    path.join(DIST_DIR, "latticelog_universal.wasm"),
  );

  console.log("\n=== 2. Minify MoonBit JS bridge -> dist/bridge-js.js ===");
  const esbuild = resolveBin("ESBUILD_BIN", "esbuild", `esbuild@${ESBUILD_VERSION}`);
  runCmd(esbuild.cmd, [
    ...esbuild.prefixArgs,
    rawJsPath,
    "--minify",
    "--format=esm",
    "--target=es2022",
    `--outfile=${path.join(DIST_DIR, "bridge-js.js")}`,
  ]);

  console.log("\n=== 3. Single-pass esbuild --splitting for 7 entries ===");
  runCmd(
    esbuild.cmd,
    [
      ...esbuild.prefixArgs,
      "src/index.ts",
      "src/proof.ts",
      "src/sarif.ts",
      "src/wasm-node.ts",
      "src/wasm-browser.ts",
      "src/wasm-linear-node.ts",
      "src/wasm-linear-browser.ts",
      "--bundle",
      "--splitting",
      "--format=esm",
      "--target=es2022",
      "--outdir=dist",
      "--external:./bridge-js.js",
    ],
    { cwd: JS_DIR },
  );

  verifySplittingIsolation();

  console.log("\n=== 4. Emit pure ES2022 .d.ts declarations via tsc ===");
  const tsc = resolveBin("TSC_BIN", "tsc", `typescript@${TSC_VERSION}`);
  runCmd(tsc.cmd, [...tsc.prefixArgs, "-p", path.join(JS_DIR, "tsconfig.json")]);

  // Verify expected .d.ts entrypoints exist
  for (const dts of [
    "index.d.ts",
    "proof.d.ts",
    "sarif.d.ts",
    "wasm.d.ts",
    "wasm-linear.d.ts",
  ]) {
    if (!fs.existsSync(path.join(DIST_DIR, dts))) {
      throw new Error(`Expected declaration file missing: dist/${dts}`);
    }
  }

  printSizeTable();
}

async function runSmoke(requireWasm) {
  console.log("\n=== 5. Tri-backend smoke (JS ESM + Wasm-Linear + Wasm-GC) + createRequire sync check ===");
  const idxUrl = pathToFileURL(path.join(DIST_DIR, "index.js")).href;
  const wasmUrl = pathToFileURL(path.join(DIST_DIR, "wasm-node.js")).href;
  const wasmLinearUrl = pathToFileURL(path.join(DIST_DIR, "wasm-linear-node.js")).href;
  const proofUrl = pathToFileURL(path.join(DIST_DIR, "proof.js")).href;

  const core = await import(idxUrl);
  const wasmMod = await import(wasmUrl);
  const wasmLinearMod = await import(wasmLinearUrl);
  const proofMod = await import(proofUrl);

  if (core.VERSION !== EXPECTED_PACKAGE_VERSION) {
    throw new Error(
      `VERSION mismatch: ${core.VERSION} !== ${EXPECTED_PACKAGE_VERSION}`,
    );
  }
  if (core.version() !== EXPECTED_VERSION) {
    throw new Error(`JS version() mismatch: ${core.version()} !== ${EXPECTED_VERSION}`);
  }

  // Verify synchronous createRequire loading (Node >= 20.19, zero top-level await)
  const req = createRequire(import.meta.url);
  const syncCore = req(path.join(DIST_DIR, "index.js"));
  if (syncCore.VERSION !== EXPECTED_PACKAGE_VERSION) {
    throw new Error(
      `createRequire sync load returned unexpected VERSION: ${syncCore.VERSION} !== ${EXPECTED_PACKAGE_VERSION}`,
    );
  }
  if (syncCore.version() !== EXPECTED_VERSION) {
    throw new Error("createRequire sync load returned unexpected version");
  }
  console.log(
    `  [OK] createRequire sync load passed (package=${syncCore.VERSION}, core=${syncCore.version()})`,
  );

  const dsl = `
    rel Edge(a: Str, b: Str, w: Int).
    lat Dist(n: Str; d: Min<Int>).
    Dist("a"; 0).
    Dist(b; d + w) :- Dist(a; d), Edge(a, b, w).
  `;

  function runScenario(eng) {
    eng.loadProgram(dsl);
    const added = eng.addFacts("Edge", [
      ["a", "b", 3],
      ["b", "c", 4],
      ["a", "c", 10],
    ]);
    const stats = eng.run();
    const rows = eng.query("Dist", { intEncoding: "string" });
    const proof = eng.explain("Dist", ["c"]);
    const wf = eng.withFork((child) => {
      child.addFact("Edge", ["a", "c", 2]);
      child.run();
      return child.query("Dist", { intEncoding: "string" });
    });
    const afterRows = eng.query("Dist", { intEncoding: "string" });
    return JSON.stringify({ added, stats, rows, proof, wf, afterRows });
  }

  const jsEng = new core.Engine({ enableProvenance: true });
  let jsOut;
  try {
    jsOut = runScenario(jsEng);
    const p = jsEng.explain("Dist", ["c"]);
    const summary = p ? proofMod.summarizeProofDag(p) : "";
    if (!p || !summary.includes("Dist(c; 7)") || summary.includes("null")) {
      throw new Error(`proof.ts summarizeProofDag failed: ${summary}`);
    }
  } finally {
    jsEng.dispose();
  }
  console.log("  [OK] JS ESM backend smoke passed");

  // Always verify universal zero-import linear Wasm (works on Node 20/22/24, Safari, Workers)
  const linRt = await wasmLinearMod.loadWasmLinearRuntime();
  if (linRt.version() !== EXPECTED_VERSION) {
    throw new Error(`Wasm-Linear version() mismatch: ${linRt.version()}`);
  }
  const linEng = linRt.createEngine({ enableProvenance: true });
  try {
    if (!(linEng instanceof core.Engine)) {
      throw new Error("Shared Engine class check failed: linEng instanceof Engine === false");
    }
    const linOut = runScenario(linEng);
    if (linOut !== jsOut) {
      throw new Error(`JS ESM vs Wasm-Linear parity mismatch!\nJS:          ${jsOut}\nWASM-LINEAR: ${linOut}`);
    }
  } finally {
    linEng.dispose();
  }
  console.log("  [OK] Wasm-Linear backend smoke passed (100% byte-exact parity + linEng instanceof Engine)");

  const wasmSupported = wasmMod.supportsWasmRuntime();
  console.log(`  Wasm-GC js-string runtime supported (Node ${process.version}): ${wasmSupported}`);
  if (!wasmSupported) {
    if (requireWasm) {
      throw new Error(
        `--require-wasm set, but supportsWasmRuntime() returned false on Node ${process.version}`,
      );
    }
    console.log("  [OK] Graceful Wasm-GC fallback verified (supportsWasmRuntime() === false)");
    return;
  }

  const rt = await wasmMod.loadWasmRuntime();
  if (rt.version() !== EXPECTED_VERSION) {
    throw new Error(`Wasm version() mismatch: ${rt.version()}`);
  }
  const wasmEng = rt.createEngine({ enableProvenance: true });
  try {
    if (!(wasmEng instanceof core.Engine)) {
      throw new Error("Shared Engine class check failed: wasmEng instanceof Engine === false");
    }
    const wasmOut = runScenario(wasmEng);
    if (wasmOut !== jsOut) {
      throw new Error(`JS ESM vs Wasm-GC parity mismatch!\nJS:   ${jsOut}\nWASM: ${wasmOut}`);
    }
  } finally {
    wasmEng.dispose();
  }
  console.log("  [OK] Wasm-GC backend smoke passed (100% byte-exact parity + wasmEng instanceof Engine)");
}

function runVerifyPack() {
  console.log("\n=== 7. Packaging, publint, attw, isolated tsc & bundler tree-shaking ===");
  const publint = resolveBin("PUBLINT_BIN", "publint", "publint");
  const attw = resolveBin("ATTW_BIN", "attw", "@arethetypeswrong/cli");
  const tsc = resolveBin("TSC_BIN", "tsc", `typescript@${TSC_VERSION}`);
  const esbuild = resolveBin("ESBUILD_BIN", "esbuild", `esbuild@${ESBUILD_VERSION}`);
  const vite = resolveBin("VITE_BIN", "vite", "vite");
  const webpack = resolveBin("WEBPACK_BIN", "webpack", "webpack");

  console.log("  -- publint --strict --");
  const pubRes = spawnSync(
    publint.cmd,
    [...publint.prefixArgs, "--strict", JS_DIR],
    { encoding: "utf8", shell: isWin && /\.(cmd|bat)$/i.test(publint.cmd) },
  );
  if (pubRes.error) throw pubRes.error;
  process.stdout.write(pubRes.stdout || "");
  process.stderr.write(pubRes.stderr || "");
  if (pubRes.status !== 0) {
    throw new Error(`publint --strict failed (exit ${pubRes.status})`);
  }

  console.log("  -- attw --pack --profile esm-only --");
  runCmd(attw.cmd, [
    ...attw.prefixArgs,
    "--pack",
    JS_DIR,
    "--profile",
    "esm-only",
    "--exclude-entrypoints",
    "./latticelog.wasm",
    "./latticelog-universal.wasm",
  ]);

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "ll-core-verify-"));
  try {
    const npmCmd = isWin ? "npm.cmd" : "npm";
    const packOut = execFileSync(
      npmCmd,
      ["pack", "--pack-destination", tmpRoot, "--json"],
      { cwd: JS_DIR, encoding: "utf8", shell: isWin },
    );
    const packInfo = JSON.parse(packOut)[0];
    const tgzPath = path.join(tmpRoot, packInfo.filename);
    const packedFiles = packInfo.files.map((f) => f.path).sort();
    console.log(
      `  [OK] npm pack -> ${packInfo.filename} (${packInfo.size} B, ${packedFiles.length} files)`,
    );

    const forbiddenPacked = packedFiles.filter(
      (p) =>
        p.startsWith("src/") ||
        p.startsWith("bridge/") ||
        p.startsWith("test/") ||
        p.startsWith("templates/") ||
        p.includes("node_modules/"),
    );
    if (forbiddenPacked.length > 0) {
      throw new Error(`Tarball leaked forbidden files: ${forbiddenPacked.join(", ")}`);
    }
    for (const reqFile of [
      "package.json",
      "LICENSE",
      "dist/index.js",
      "dist/index.d.ts",
      "dist/proof.js",
      "dist/proof.d.ts",
      "dist/sarif.js",
      "dist/sarif.d.ts",
      "dist/wasm-browser.js",
      "dist/wasm-node.js",
      "dist/wasm.d.ts",
      "dist/wasm-linear-browser.js",
      "dist/wasm-linear-node.js",
      "dist/wasm-linear.d.ts",
      "dist/bridge-js.js",
      "dist/latticelog_core.wasm",
      "dist/latticelog_universal.wasm",
    ]) {
      if (!packedFiles.includes(reqFile)) {
        throw new Error(`Tarball missing required file: ${reqFile}`);
      }
    }

    // Extract tarball offline into isolated consumer/node_modules/@latticelog/core
    const consumerDir = path.join(tmpRoot, "consumer");
    const pkgDest = path.join(consumerDir, "node_modules", "@latticelog", "core");
    fs.mkdirSync(pkgDest, { recursive: true });
    runCmd("tar", ["-xzf", tgzPath, "--strip-components=1", "-C", pkgDest]);

    fs.writeFileSync(
      path.join(consumerDir, "package.json"),
      JSON.stringify({ name: "ll-isolated-consumer", private: true, type: "module" }, null, 2),
    );

    // 7a. Isolated tsc checks across node16, nodenext, bundler, and ESNext.Disposable
    const checkCoreTs = `import {
  Engine,
  DatalogError,
  VERSION,
  validateProgram,
  validateProgramWith,
  validateProgramDiagnostics,
  reviveDatalogValue,
  shredSpec,
  shredRule,
  shredStep,
  shredExpr,
  int,
  float,
  interval,
  valSet,
  top,
  custom,
  type CustomFnSpec,
  type DiagnosticItem,
  type DiagnosticReport,
  type RelDeclSpan,
  type ValidateProgramOptions,
  type SerializedDatalogError,
  type ProofNode as CoreProofNode,
} from "@latticelog/core";
import {
  summarizeProofDag,
  formatProofTree,
  formatProofNodeLine,
  formatProofValue,
  collectProofLeaves,
  type ProofAggregate,
  type ProofNode,
} from "@latticelog/core/proof";
import {
  SARIF_SCHEMA_URL,
  SARIF_THREAD_FLOW_LOCATION_KINDS,
  buildSarifReport,
  computePartialFingerprint,
  isStandardThreadFlowKind,
  normalizeArtifactUri,
  proofDagToCodeFlows,
  serializeSarifReport,
  type SarifCodeFlow,
  type SarifLog,
  type SarifThreadFlowLocationKind,
} from "@latticelog/core/sarif";
import {
  supportsWasmRuntime,
  loadWasmRuntime,
  reviveDatalogValue as reviveWasmValue,
  type ProofNode as WasmProofNode,
  type SerializedDatalogError as WasmSerializedError,
  type WasmSource,
  type WasmRuntime,
} from "@latticelog/core/wasm";
import {
  supportsWasmLinearRuntime,
  loadWasmLinearRuntime,
  createWasmLinearEngine,
  type WasmLinearRuntime,
} from "@latticelog/core/wasm-linear";

export async function verifyTypes(src?: WasmSource): Promise<string> {
  const plan = validateProgram("rel A(x: Int).");
  const fnSpec: CustomFnSpec = { name: "lift", arity: 1, isMonotone: true };
  const valOpts: ValidateProgramOptions = { customLattices: ["MyLat"], customFns: [fnSpec] };
  const planWith = validateProgramWith("rel A(x: Int).", valOpts);
  const diagRep: DiagnosticReport = validateProgramDiagnostics("rel A(x: Int).", valOpts);
  const firstDiag: DiagnosticItem | undefined = diagRep.diagnostics[0];
  const firstDecl: RelDeclSpan | undefined = diagRep.decl_spans[0];
  const eng = new Engine({ enableProvenance: true });
  eng.loadProgram("rel A(x: Int).");
  eng.addFact("A", [int(1n)]);
  eng.run();
  const rows = eng.query("A", { intEncoding: "bigint" });
  const rawJson: string = eng.queryJsonRaw("A", { intEncoding: "string" });
  const errObj = new DatalogError({ code: "E006", kind: "NonMonotoneLatticeRead", message: "m" });
  const serErr: SerializedDatalogError = errObj.toJSON();
  const serWasmErr: WasmSerializedError = serErr;
  const revivedErr: DatalogError = DatalogError.fromJSON(serWasmErr);
  const revivedVal = reviveDatalogValue(reviveWasmValue(rows));
  const proof = eng.explain("A", [1n]);
  const summary = proof
    ? summarizeProofDag(proof) + formatProofTree(proof) + String(collectProofLeaves(proof).length)
    : "";
  const aggFull: ProofAggregate = {
    op: "count",
    rel: "A",
    group_key: ["1"],
    matched_count: 1,
    result: "1",
  };
  const aggMin: ProofAggregate = { op: "count", rel: "A", result: "1" };
  const edbNode: Extract<ProofNode, { type: "EdbFact" }> = {
    type: "EdbFact",
    rel: "A",
    key: ["1"],
    value: "1",
    epoch: 0,
  };
  const ruleNode: Extract<ProofNode, { type: "RuleDerivation" }> = {
    type: "RuleDerivation",
    rule_id: 0,
    rule_name: "A",
    head: { rel: "A", key: ["1"], value: "1" },
    premises: [0],
    negations: [1],
    aggregates: [aggFull, aggMin],
  };
  const joinNode: Extract<ProofNode, { type: "LatticeJoin" }> = {
    type: "LatticeJoin",
    rel: "Bag",
    key: ["k"],
    value: ["1", "2"],
    inputs: [0, 1],
  };
  const widenedNode: Extract<ProofNode, { type: "Widened" }> = {
    type: "Widened",
    rel: "Counter",
    key: ["i"],
    prev_node: 0,
    trigger_node: 1,
    prev_value: { $interval: { lo: "0", hi: "1" } },
    trigger_value: { $interval: { lo: "0", hi: "2" } },
    joined_value: { $interval: { lo: "0", hi: "2" } },
    widened_value: { $interval: { lo: "0", hi: "64" } },
    upgrades_count: 2,
    threshold_k: 2,
  };
  const narrowedNode: Extract<ProofNode, { type: "Narrowed" }> = {
    type: "Narrowed",
    rel: "Counter",
    key: ["i"],
    prior_node: 2,
    rhs_node: 3,
    prior_value: { $interval: { lo: "0", hi: "1024" } },
    rhs_value: { $interval: { lo: "0", hi: "100" } },
    narrowed_value: { $interval: { lo: "0", hi: "100" } },
    step: 1,
  };
  const negFullNode: Extract<ProofNode, { type: "NegatedAbsence" }> = {
    type: "NegatedAbsence",
    rel: "Score",
    key_pattern: ["hit"],
    val_pattern: "99",
    stratum: 0,
    epoch: 1,
    reason: "value_mismatch",
    expected: "99",
    actual: "10",
  };
  const negMinNode: Extract<ProofNode, { type: "NegatedAbsence" }> = {
    type: "NegatedAbsence",
    rel: "Ban",
    key_pattern: ["a"],
  };
  const negBotNode: Extract<ProofNode, { type: "NegatedAbsence" }> = {
    type: "NegatedAbsence",
    rel: "Score",
    key_pattern: ["miss"],
    val_pattern: "99",
    stratum: 1,
    epoch: 1,
    reason: "bottom_value",
  };
  const asCoreProof: CoreProofNode = joinNode;
  const asWasmProof: WasmProofNode = narrowedNode;
  // @ts-expect-error phantom field \`result\` removed from LatticeJoin
  void joinNode.result;
  // @ts-expect-error phantom field \`before\` removed from Widened
  void widenedNode.before;
  // @ts-expect-error phantom field \`after\` removed from Widened
  void widenedNode.after;
  // @ts-expect-error phantom field \`before\` removed from Narrowed
  void narrowedNode.before;
  // @ts-expect-error phantom field \`after\` removed from Narrowed
  void narrowedNode.after;
  const formattedLines = [
    edbNode,
    ruleNode,
    joinNode,
    widenedNode,
    narrowedNode,
    negFullNode,
    negMinNode,
    negBotNode,
    asCoreProof,
    asWasmProof,
  ].map((n, idx) => formatProofNodeLine(idx, n));
  const formattedVal = formatProofValue(joinNode.value);
  const spec = shredSpec([
    shredRule({
      rel: "A",
      path: [shredStep.field("items"), shredStep.eachElem()],
      cols: [shredExpr.field("x")],
    }),
  ]);
  const sarifKind: SarifThreadFlowLocationKind = "taint";
  const sarifFlows: SarifCodeFlow[] = proof ? proofDagToCodeFlows(proof, { maxHops: 8, maxFlows: 2 }) : [];
  const sarifLog: SarifLog = buildSarifReport({
    findings: [
      {
        ruleId: "LL-TEST",
        message: "Test finding",
        location: { uri: normalizeArtifactUri("src/a.ts"), startLine: 1 },
        proofDag: proof,
      },
    ],
  });
  const sarifJson: string = serializeSarifReport(sarifLog);
  const fp: string = computePartialFingerprint(["LL-TEST", "src/a.ts", 1]);
  const kindOk: boolean = isStandardThreadFlowKind(sarifKind);
  let rtVer = VERSION;
  if (supportsWasmRuntime()) {
    const rt: WasmRuntime = await loadWasmRuntime(src);
    rtVer = rt.version();
    void rt.validateProgramWith("rel A(x: Int).", valOpts);
    void rt.validateProgramDiagnostics("rel A(x: Int).", valOpts);
  }
  if (supportsWasmLinearRuntime()) {
    const lrt: WasmLinearRuntime = await loadWasmLinearRuntime(src);
    rtVer = lrt.version();
    const leng: Engine = await createWasmLinearEngine({ enableProvenance: false }, src);
    leng.dispose();
    void lrt.abiVersion();
    void lrt.validateProgramDiagnostics("rel A(x: Int).", valOpts);
  }
  eng.dispose();
  void [plan, planWith, diagRep, firstDiag, firstDecl, rows, rawJson, revivedErr, revivedVal, spec, formattedLines, formattedVal, sarifFlows, sarifJson, fp, kindOk, SARIF_SCHEMA_URL, SARIF_THREAD_FLOW_LOCATION_KINDS, float(1.5), interval(0, 10), valSet([1]), top(), custom(1, "00")];
  return summary + rtVer + DatalogError.name;
}
`;
    fs.writeFileSync(path.join(consumerDir, "check-core.ts"), checkCoreTs);

    const checkDisposableTs = `import { Engine } from "@latticelog/core";

export function verifyUsing(): number {
  using eng = new Engine();
  eng.loadProgram("rel P(x: Int).");
  eng.addFact("P", [42]);
  return eng.run().iterations;
}
`;
    fs.writeFileSync(path.join(consumerDir, "check-disposable.ts"), checkDisposableTs);

    const tscProfiles = [
      {
        name: "node16",
        file: "check-core.ts",
        compilerOptions: {
          target: "ES2022",
          lib: ["ES2022"],
          module: "node16",
          moduleResolution: "node16",
        },
      },
      {
        name: "nodenext",
        file: "check-core.ts",
        compilerOptions: {
          target: "ES2022",
          lib: ["ES2022"],
          module: "nodenext",
          moduleResolution: "nodenext",
        },
      },
      {
        name: "bundler",
        file: "check-core.ts",
        compilerOptions: {
          target: "ES2022",
          lib: ["ES2022"],
          module: "esnext",
          moduleResolution: "bundler",
        },
      },
      {
        name: "ESNext.Disposable (using)",
        file: "check-disposable.ts",
        compilerOptions: {
          target: "ES2022",
          lib: ["ES2022", "ESNext.Disposable"],
          module: "nodenext",
          moduleResolution: "nodenext",
        },
      },
    ];

    for (let i = 0; i < tscProfiles.length; i++) {
      const prof = tscProfiles[i];
      const tsconfigPath = path.join(consumerDir, `tsconfig.${i}.json`);
      fs.writeFileSync(
        tsconfigPath,
        JSON.stringify(
          {
            compilerOptions: {
              ...prof.compilerOptions,
              strict: true,
              noEmit: true,
              types: [],
              skipLibCheck: false,
            },
            files: [prof.file],
          },
          null,
          2,
        ),
      );
      runCmd(tsc.cmd, [...tsc.prefixArgs, "-p", tsconfigPath], { cwd: consumerDir });
      console.log(`  [OK] isolated tsc (${prof.name}) passed with pure ES2022 & skipLibCheck=false`);
    }

    // 7b. Isolated createRequire sync load against installed tarball
    const cjsRes = execFileSync(
      process.execPath,
      [
        "-e",
        'const { createRequire } = require("node:module"); const r = createRequire(process.cwd() + "/index.cjs"); const m = r("@latticelog/core"); if (m.VERSION !== "' +
          EXPECTED_PACKAGE_VERSION +
          '") throw new Error("bad package VERSION: " + m.VERSION); if (m.version() !== "' +
          EXPECTED_VERSION +
          '") throw new Error("bad core version: " + m.version()); console.log(m.VERSION + " / " + m.version());',
      ],
      { cwd: consumerDir, encoding: "utf8" },
    ).trim();
    console.log(
      `  [OK] isolated createRequire('@latticelog/core') passed (package/core=${cjsRes})`,
    );

    // 7c. Real bundler tree-shaking + runtime execution proof: esbuild + Vite + Webpack 5
    // Deliberately import ONLY `{ Engine }` (NOT `VERSION`) to prove `sideEffects: ["./dist/index.js"]`
    // preserves `registerDefaultBridge()` across Vite and Webpack 5!
    fs.writeFileSync(
      path.join(consumerDir, "entry-core.mjs"),
      `import { Engine } from "@latticelog/core";
export function runBundledSmoke() {
  const eng = new Engine();
  try {
    eng.loadProgram("rel A(x: Int).");
    eng.addFact("A", [42]);
    eng.run();
    const rows = eng.query("A", { intEncoding: "number" });
    return rows.length === 1 && rows[0].x === 42;
  } finally {
    eng.dispose();
  }
}
`,
    );
    fs.writeFileSync(
      path.join(consumerDir, "entry-wasm.mjs"),
      'import { loadWasmRuntime, supportsWasmRuntime } from "@latticelog/core/wasm";\nexport { loadWasmRuntime, supportsWasmRuntime };\n',
    );
    fs.writeFileSync(
      path.join(consumerDir, "entry-wasm-linear.mjs"),
      'import { loadWasmLinearRuntime, supportsWasmLinearRuntime } from "@latticelog/core/wasm-linear";\nexport { loadWasmLinearRuntime, supportsWasmLinearRuntime };\n',
    );
    fs.writeFileSync(
      path.join(consumerDir, "entry-proof.mjs"),
      'import { summarizeProofDag, formatProofTree } from "@latticelog/core/proof";\nexport { summarizeProofDag, formatProofTree };\n',
    );
    fs.writeFileSync(
      path.join(consumerDir, "entry-sarif.mjs"),
      'import { buildSarifReport, proofDagToCodeFlows, computePartialFingerprint } from "@latticelog/core/sarif";\nexport { buildSarifReport, proofDagToCodeFlows, computePartialFingerprint };\n',
    );

    const assertTreeShaken = (bundler, label, outFile, expectBridgeJs) => {
      const text = fs.readFileSync(outFile, "utf8");
      const bytes = Buffer.byteLength(text, "utf8");
      const hasBridge = text.includes("monotonicity") || text.includes("bridge-js.js");
      if (expectBridgeJs) {
        if (bytes < 500_000) {
          throw new Error(`${bundler} [${label}] unexpectedly small (${bytes} B) — bridge-js.js was dropped!`);
        }
        // Actually execute the bundled ESM module in a clean Node process to verify registerDefaultBridge survived!
        const execOut = execFileSync(
          process.execPath,
          [
            "--input-type=module",
            "-e",
            `import { runBundledSmoke } from ${JSON.stringify(pathToFileURL(outFile).href)}; if (!runBundledSmoke()) throw new Error("bundled Engine failed"); console.log("OK");`,
          ],
          { encoding: "utf8" },
        ).trim();
        if (execOut !== "OK") {
          throw new Error(`${bundler} [${label}] runtime smoke returned: ${execOut}`);
        }
      } else {
        const limit = label === "proof" || label === "sarif" ? 25_000 : 85_000;
        if (hasBridge || bytes > limit) {
          throw new Error(
            `${bundler} [${label}] leaked bridge-js.js! bytes=${bytes}, hasBridge=${hasBridge}`,
          );
        }
      }
      console.log(
        `  [OK] ${bundler.padEnd(8)} ${label.padEnd(11)} -> ${String(bytes).padStart(7)} B (${expectBridgeJs ? "runtime Engine OK" : "bridge-js leaked: NO"})`,
      );
    };

    // esbuild (browser + workerd)
    const esbOut = path.join(tmpRoot, "out-esbuild");
    fs.mkdirSync(esbOut, { recursive: true });
    for (const [label, entry, conds, expectBridge] of [
      ["core", "entry-core.mjs", ["browser", "import"], true],
      ["wasm", "entry-wasm.mjs", ["workerd", "browser", "import"], false],
      ["wasm-linear", "entry-wasm-linear.mjs", ["workerd", "browser", "import"], false],
      ["proof", "entry-proof.mjs", ["browser", "import"], false],
      ["sarif", "entry-sarif.mjs", ["browser", "import"], false],
    ]) {
      const outfile = path.join(esbOut, `${label}.js`);
      runCmd(
        esbuild.cmd,
        [
          ...esbuild.prefixArgs,
          entry,
          "--bundle",
          "--minify",
          "--format=esm",
          "--platform=browser",
          ...conds.map((c) => `--conditions=${c}`),
          `--outfile=${outfile}`,
        ],
        { cwd: consumerDir },
      );
      assertTreeShaken("esbuild", label, outfile, expectBridge);
    }

    // Vite (library build with browser conditions)
    const toolNodeModules = getToolDirs()
      .map((d) => path.join(d, "node_modules"))
      .find((d) => fs.existsSync(path.join(d, "vite")));
    if (!toolNodeModules) {
      if (process.env.CI === "true") {
        throw new Error("CI=true but vite/webpack not found in tool dirs");
      }
      console.log("  [INFO] vite/webpack not installed in tool dirs; skipping Vite/Webpack checks");
    } else {
      const viteOut = path.join(tmpRoot, "out-vite");
      for (const [label, entry, expectBridge] of [
        ["core", "entry-core.mjs", true],
        ["wasm", "entry-wasm.mjs", false],
        ["wasm-linear", "entry-wasm-linear.mjs", false],
        ["proof", "entry-proof.mjs", false],
        ["sarif", "entry-sarif.mjs", false],
      ]) {
        const subOut = path.join(viteOut, label);
        const cfgPath = path.join(consumerDir, `vite.${label}.config.mjs`);
        fs.writeFileSync(
          cfgPath,
          `export default {
  logLevel: "error",
  resolve: { conditions: ["browser", "import", "module", "default"] },
  build: {
    outDir: ${JSON.stringify(subOut)},
    emptyOutDir: true,
    minify: "esbuild",
    lib: { entry: ${JSON.stringify(path.join(consumerDir, entry))}, formats: ["es"], fileName: () => "${label}.js" }
  }
};
`,
        );
        runCmd(vite.cmd, [...vite.prefixArgs, "build", "--config", cfgPath], {
          cwd: consumerDir,
          env: { ...process.env, NODE_PATH: toolNodeModules },
        });
        assertTreeShaken("vite", label, path.join(subOut, `${label}.js`), expectBridge);
      }

      // Webpack 5 (web target, ESM output)
      const wpOut = path.join(tmpRoot, "out-webpack");
      for (const [label, entry, expectBridge] of [
        ["core", "entry-core.mjs", true],
        ["wasm", "entry-wasm.mjs", false],
        ["wasm-linear", "entry-wasm-linear.mjs", false],
        ["proof", "entry-proof.mjs", false],
        ["sarif", "entry-sarif.mjs", false],
      ]) {
        const subOut = path.join(wpOut, label);
        const cfgPath = path.join(consumerDir, `webpack.${label}.config.cjs`);
        fs.writeFileSync(
          cfgPath,
          `module.exports = {
  mode: "production",
  target: "web",
  entry: ${JSON.stringify(path.join(consumerDir, entry))},
  experiments: { outputModule: true },
  output: { path: ${JSON.stringify(subOut)}, filename: "${label}.js", library: { type: "module" } },
  stats: "errors-only"
};\n`,
        );
        runCmd(webpack.cmd, [...webpack.prefixArgs, "--config", cfgPath], {
          cwd: consumerDir,
          env: { ...process.env, NODE_PATH: toolNodeModules },
        });
        assertTreeShaken("webpack5", label, path.join(subOut, `${label}.js`), expectBridge);
      }
    }
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

async function main() {
  const args = new Set(process.argv.slice(2));
  const doSmoke = args.has("--smoke") || args.has("--test");
  const requireWasm = args.has("--require-wasm");
  const doTest = args.has("--test");
  const doTemplates = args.has("--templates");
  const doVerifyPack = args.has("--verify-pack");

  buildAll();

  if (doSmoke) {
    await runSmoke(requireWasm);
  }

  if (doTest) {
    console.log("\n=== 6. Running bindings/js/test/*.test.mjs ===");
    const testDir = path.join(JS_DIR, "test");
    const testFiles = fs
      .readdirSync(testDir)
      .filter((f) => f.endsWith(".test.mjs"))
      .sort()
      .map((f) => path.join(testDir, f));
    if (testFiles.length === 0) {
      throw new Error("No *.test.mjs files found under bindings/js/test/");
    }
    const env = { ...process.env };
    if (requireWasm) env.LATTICELOG_REQUIRE_WASM = "1";
    execFileSync(process.execPath, ["--test", ...testFiles], {
      cwd: JS_DIR,
      stdio: "inherit",
      env,
    });
  }

  if (doTemplates) {
    console.log("\n=== 6b. Running bindings/js/templates/*/test.mjs ===");
    const templatesDir = path.join(JS_DIR, "templates");
    const tplTests = fs
      .readdirSync(templatesDir, { withFileTypes: true })
      .filter((d) => d.isDirectory())
      .map((d) => path.join(templatesDir, d.name, "test.mjs"))
      .filter((p) => fs.existsSync(p))
      .sort();
    if (tplTests.length !== 4) {
      throw new Error(`Expected 4 template test suites, found ${tplTests.length}`);
    }
    execFileSync(process.execPath, ["--test", ...tplTests], {
      cwd: JS_DIR,
      stdio: "inherit",
    });
  }

  if (doVerifyPack) {
    runVerifyPack();
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
