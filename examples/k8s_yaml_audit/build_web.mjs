#!/usr/bin/env node
/**
 * Standalone build, esbuild@0.28.2 minification, and dual-backend smoke
 * verifier for `examples/k8s_yaml_audit/web/` (deployed to `/k8s-audit/`).
 *
 * Usage:
 *   node examples/k8s_yaml_audit/build_web.mjs [--smoke] [--require-wasm]
 *
 * Environment:
 *   ESBUILD_BIN  Optional explicit path to the esbuild executable.
 */

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import zlib from 'node:zlib';

const __filename = fileURLToPath(import.meta.url);
const EXAMPLE_DIR = path.dirname(__filename);
const WEB_DIR = path.join(EXAMPLE_DIR, 'web');
const DIST_DIR = path.join(WEB_DIR, 'dist');

const WASM_ARTIFACT = path.join(
  EXAMPLE_DIR,
  '_build',
  'wasm-gc',
  'release',
  'build',
  'wehhew',
  'latticelog_k8s_yaml_audit',
  'latticelog_k8s_yaml_audit.wasm',
);
const JS_ARTIFACT = path.join(
  EXAMPLE_DIR,
  '_build',
  'js',
  'release',
  'build',
  'wehhew',
  'latticelog_k8s_yaml_audit',
  'latticelog_k8s_yaml_audit.js',
);

const DIST_WASM = path.join(DIST_DIR, 'latticelog_k8s_yaml_audit.wasm');
const DIST_JS = path.join(DIST_DIR, 'latticelog_k8s_yaml_audit.js');

const EXPECTED_EXPORTS = [
  'engine_version',
  'k8s_rules_dsl',
  'k8s_load',
  'k8s_toggle_exempt',
  'k8s_explain',
  'yaml_to_items_json',
  'audit_k8s_yaml',
  'audit_k8s_yaml_in_namespace',
];

const WASM_JS_STRING_PROBE = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
  0x01, 0x08, 0x02,
  0x60, 0x01, 0x6f, 0x01, 0x7f,
  0x5f, 0x00,
  0x02, 0x21, 0x02,
  0x0e, 0x77, 0x61, 0x73, 0x6d, 0x3a, 0x6a, 0x73, 0x2d, 0x73, 0x74, 0x72, 0x69, 0x6e, 0x67,
  0x06, 0x6c, 0x65, 0x6e, 0x67, 0x74, 0x68, 0x00, 0x00,
  0x01, 0x5f, 0x01, 0x61, 0x03, 0x64, 0x6f, 0x00,
]);

const WASM_COMPILE_OPTS = {
  builtins: ['js-string'],
  importedStringConstants: '_',
};

function needsWindowsShell(cmd) {
  return process.platform === 'win32' && /\.(?:cmd|bat)$/i.test(cmd);
}

function runCmd(cmd, args) {
  execFileSync(cmd, args, {
    cwd: EXAMPLE_DIR,
    stdio: 'inherit',
    shell: needsWindowsShell(cmd),
  });
}

function resolveEsbuild() {
  const envBin = process.env.ESBUILD_BIN;
  if (envBin) {
    return { cmd: envBin, prefixArgs: [] };
  }
  const direct = process.platform === 'win32' ? 'esbuild.cmd' : 'esbuild';
  try {
    execFileSync(direct, ['--version'], {
      stdio: 'ignore',
      shell: needsWindowsShell(direct),
    });
    return { cmd: direct, prefixArgs: [] };
  } catch {
    const tempTool = path.join(
      process.env.TEMP || '/tmp',
      'latticelog-npm-tools',
      'node_modules',
      '.bin',
      process.platform === 'win32' ? 'esbuild.cmd' : 'esbuild',
    );
    if (fs.existsSync(tempTool)) {
      return { cmd: tempTool, prefixArgs: [] };
    }
    const npx = process.platform === 'win32' ? 'npx.cmd' : 'npx';
    return { cmd: npx, prefixArgs: ['--yes', 'esbuild@0.28.2'] };
  }
}

function fmtSize(buf) {
  const gz = zlib.gzipSync(buf, { level: 9 }).length;
  return `${buf.length.toLocaleString('en-US')} B (${(buf.length / 1000).toFixed(1)} KB) raw | ${gz.toLocaleString('en-US')} B (${(gz / 1000).toFixed(1)} KB) gzip-9`;
}

async function smokeVerify(requireWasm) {
  const sampleYaml = fs.readFileSync(path.join(EXAMPLE_DIR, 'sample_rbac.yaml'), 'utf8');
  const jsMod = await import(pathToFileURL(DIST_JS).href);
  for (const fn of EXPECTED_EXPORTS) {
    assert.equal(typeof jsMod[fn], 'function', `JS ESM missing export: ${fn}`);
  }

  const jsLoad = jsMod.k8s_load(sampleYaml, '');
  const jsObj = JSON.parse(jsLoad);
  assert.equal(jsObj.ok, true, 'JS k8s_load failed');
  assert.equal(jsObj.doc_count, 5);
  assert.equal(jsObj.base_high_risk_count, 7);
  assert.equal(jsObj.high_risk_count, 7);

  const jsToggle = jsMod.k8s_toggle_exempt('platform', 'deploy-bot', 1);
  const jsToggleObj = JSON.parse(jsToggle);
  assert.equal(jsToggleObj.ok, true);
  assert.equal(jsToggleObj.high_risk_count, 2);
  assert.equal(jsToggleObj.parent_unchanged, true);

  const jsReset = jsMod.k8s_toggle_exempt('', '', -1);
  assert.equal(JSON.parse(jsReset).high_risk_count, 7);

  const jsExplain = jsMod.k8s_explain(
    'SubjectMaxRisk',
    JSON.stringify({ subj_kind: 'ServiceAccount', subj_ns: 'platform', subj_name: 'deploy-bot' }),
  );
  assert.equal(JSON.parse(jsExplain).ok, true);

  let wasmSupported = false;
  try {
    await WebAssembly.instantiate(WASM_JS_STRING_PROBE, {}, WASM_COMPILE_OPTS);
    wasmSupported = true;
  } catch {
    wasmSupported = false;
  }

  if (!wasmSupported) {
    if (requireWasm) {
      throw new Error('Wasm-GC js-string builtins required (--require-wasm) but unsupported in this Node runtime.');
    }
    console.log('[smoke] JS ESM passed; skipping Wasm-GC parity on unsupported Node runtime.');
    return;
  }

  const wasmBytes = fs.readFileSync(DIST_WASM);
  const { instance } = await WebAssembly.instantiate(wasmBytes, {}, WASM_COMPILE_OPTS);
  const wasmApi = instance.exports;
  for (const fn of EXPECTED_EXPORTS) {
    assert.equal(typeof wasmApi[fn], 'function', `Wasm-GC missing export: ${fn}`);
  }

  assert.equal(wasmApi.engine_version(), jsMod.engine_version(), 'engine_version mismatch');
  assert.equal(wasmApi.k8s_rules_dsl(), jsMod.k8s_rules_dsl(), 'k8s_rules_dsl mismatch');
  assert.equal(wasmApi.k8s_load(sampleYaml, ''), jsLoad, 'k8s_load wasm-gc != js-esm');
  assert.equal(
    wasmApi.k8s_toggle_exempt('platform', 'deploy-bot', 1),
    jsToggle,
    'k8s_toggle_exempt(1) wasm-gc != js-esm',
  );
  assert.equal(
    wasmApi.k8s_toggle_exempt('', '', -1),
    jsReset,
    'k8s_toggle_exempt(-1) wasm-gc != js-esm',
  );
  assert.equal(
    wasmApi.k8s_explain(
      'SubjectMaxRisk',
      JSON.stringify({ subj_kind: 'ServiceAccount', subj_ns: 'platform', subj_name: 'deploy-bot' }),
    ),
    jsExplain,
    'k8s_explain wasm-gc != js-esm',
  );
  console.log('[smoke] Dual-backend parity PASSED (wasm-gc == js-esm byte-exact across load, fork toggle, reset & explain).');
}

async function main() {
  const args = new Set(process.argv.slice(2));
  const doSmoke = args.has('--smoke');
  const requireWasm = args.has('--require-wasm');

  console.log('[build] Compiling examples/k8s_yaml_audit (wasm-gc --release --strip + js --release)...');
  runCmd('moon', ['build', '--target', 'wasm-gc', '--release', '--strip']);
  runCmd('moon', ['build', '--target', 'js', '--release']);

  fs.mkdirSync(DIST_DIR, { recursive: true });
  fs.copyFileSync(WASM_ARTIFACT, DIST_WASM);

  const esbuild = resolveEsbuild();
  runCmd(esbuild.cmd, [
    ...esbuild.prefixArgs,
    JS_ARTIFACT,
    '--minify',
    '--format=esm',
    `--outfile=${DIST_JS}`,
  ]);

  console.log(`[size] Wasm-GC : ${fmtSize(fs.readFileSync(DIST_WASM))}`);
  console.log(`[size] JS ESM  : ${fmtSize(fs.readFileSync(DIST_JS))}`);

  if (doSmoke) {
    await smokeVerify(requireWasm);
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
