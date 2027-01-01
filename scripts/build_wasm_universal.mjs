#!/usr/bin/env node
/**
 * Builds and verifies the standalone zero-import universal linear Wasm artifact
 * (`bindings/wasm-universal/dist/latticelog-universal.wasm` + `.sha256`).
 *
 * Flags:
 *   --max-gz-kb <N>  Enforce maximum gzip-9 size in decimal KB (default: 235).
 *   --test           Also run `moon -C bindings/wasm-universal test --target wasm`.
 */

import { spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, "..");
const UNIVERSAL_DIR = path.join(REPO_ROOT, "bindings", "wasm-universal");
const DIST_DIR = path.join(UNIVERSAL_DIR, "dist");

const isWin = process.platform === "win32";
const moonCmd = isWin ? "moon.exe" : "moon";

function runCmd(cmd, args, opts = {}) {
  const res = spawnSync(cmd, args, { stdio: "inherit", ...opts });
  if (res.error) throw res.error;
  if (res.status !== 0) {
    throw new Error(`Command failed (exit ${res.status}): ${cmd} ${args.join(" ")}`);
  }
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
  throw new Error(`Missing built wasm-universal artifact: checked ${candidates.join(", ")}`);
}

function main() {
  const argv = process.argv.slice(2);
  let maxGzKb = 235;
  let runTest = false;
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--max-gz-kb" && argv[i + 1]) {
      maxGzKb = Number(argv[++i]);
      if (!Number.isFinite(maxGzKb) || maxGzKb <= 0) {
        throw new Error(`Invalid --max-gz-kb value: ${argv[i]}`);
      }
    } else if (a === "--test") {
      runTest = true;
    } else {
      throw new Error(`Unknown argument: ${a}`);
    }
  }

  console.log("=== Building bindings/wasm-universal (--target wasm --release --strip) ===");
  runCmd(moonCmd, ["-C", UNIVERSAL_DIR, "check", "--target", "wasm", "--deny-warn"]);
  if (runTest) {
    runCmd(moonCmd, ["-C", UNIVERSAL_DIR, "test", "--target", "wasm"]);
  }
  runCmd(moonCmd, ["-C", UNIVERSAL_DIR, "build", "--target", "wasm", "--release", "--strip"]);

  const rawPath = findUniversalWasmArtifact();
  const bytes = fs.readFileSync(rawPath);

  // Verify WebAssembly 1.0 MVP validity, 0 host imports, and expected 5 ABI exports
  const mod = new WebAssembly.Module(bytes);
  const imports = WebAssembly.Module.imports(mod);
  if (imports.length !== 0) {
    throw new Error(
      `Universal linear Wasm must have 0 host imports, found ${imports.length}: ${JSON.stringify(imports)}`,
    );
  }
  const exportsSet = new Set(WebAssembly.Module.exports(mod).map((e) => e.name));
  for (const req of ["memory", "ll_abi_version", "ll_alloc", "ll_free", "ll_exec"]) {
    if (!exportsSet.has(req)) {
      throw new Error(`Universal linear Wasm missing required export: ${req}`);
    }
  }

  const gzBytes = zlib.gzipSync(bytes, { level: 9 }).length;
  const maxGzBytes = Math.floor(maxGzKb * 1000);
  const sha256 = crypto.createHash("sha256").update(bytes).digest("hex");

  fs.mkdirSync(DIST_DIR, { recursive: true });
  const outWasm = path.join(DIST_DIR, "latticelog-universal.wasm");
  const outSha = path.join(DIST_DIR, "latticelog-universal.wasm.sha256");
  fs.writeFileSync(outWasm, bytes);
  fs.writeFileSync(outSha, `${sha256}  latticelog-universal.wasm\n`, "utf8");

  console.log(
    `[OK] latticelog-universal.wasm: raw=${bytes.length} B (${(bytes.length / 1000).toFixed(1)} KB) | gz9=${gzBytes} B (${(gzBytes / 1000).toFixed(1)} KB <= ${maxGzKb} KB) | imports=0 | sha256=${sha256}`,
  );
  if (gzBytes > maxGzBytes) {
    throw new Error(
      `Universal linear Wasm gz9 size ${gzBytes} B exceeds budget ${maxGzBytes} B (${maxGzKb} KB)`,
    );
  }
}

main();
