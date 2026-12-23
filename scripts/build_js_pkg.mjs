#!/usr/bin/env node
/**
 * Unified zero-dependency build, esbuild@0.28.2 bundling, TypeScript declaration
 * emit, dual-backend test runner, and npm pack purity verifier for `@latticelog/core`.
 *
 * Usage:
 *   node scripts/build_js_pkg.mjs [--test] [--require-wasm]
 *
 * Environment:
 *   ESBUILD_BIN  Optional explicit path to the esbuild executable.
 *   TSC_BIN      Optional explicit path to the tsc executable.
 */

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const PKG_DIR = path.join(REPO_ROOT, 'bindings', 'js');
const FFI_DIR = path.join(PKG_DIR, 'ffi');
const SRC_DIR = path.join(PKG_DIR, 'src');
const DIST_DIR = path.join(PKG_DIR, 'dist');

const EXPECTED_VERSION = '0.2.2';

const WASM_ARTIFACT = path.join(
  FFI_DIR,
  '_build',
  'wasm-gc',
  'release',
  'build',
  'wehhew',
  'latticelog_js_ffi',
  'latticelog_js_ffi.wasm',
);
const JS_ARTIFACT = path.join(
  FFI_DIR,
  '_build',
  'js',
  'release',
  'build',
  'wehhew',
  'latticelog_js_ffi',
  'latticelog_js_ffi.js',
);

const DIST_WASM = path.join(DIST_DIR, 'latticelog_core.wasm');

const EXAMPLES = [
  path.join(PKG_DIR, 'examples', 'sbom-gate', 'index.mjs'),
  path.join(PKG_DIR, 'examples', 'rbac-middleware', 'index.mjs'),
  path.join(PKG_DIR, 'examples', 'agent-tool-guard', 'index.mjs'),
];

function needsWindowsShell(cmd) {
  return process.platform === 'win32' && /\.(?:cmd|bat)$/i.test(cmd);
}

function runCmd(cmd, args, opts = {}) {
  return execFileSync(cmd, args, {
    cwd: REPO_ROOT,
    stdio: 'inherit',
    shell: needsWindowsShell(cmd),
    ...opts,
  });
}

function resolveTool(envVar, localBinName, globalBinName, npxPkg) {
  const fromEnv = process.env[envVar];
  if (fromEnv) {
    return { cmd: fromEnv, prefixArgs: [] };
  }
  const suffix = process.platform === 'win32' ? '.cmd' : '';
  const localBin = path.join(PKG_DIR, 'node_modules', '.bin', localBinName + suffix);
  if (fs.existsSync(localBin)) {
    return { cmd: localBin, prefixArgs: [] };
  }
  const direct = globalBinName + suffix;
  try {
    execFileSync(direct, ['--version'], {
      stdio: 'ignore',
      shell: needsWindowsShell(direct),
    });
    return { cmd: direct, prefixArgs: [] };
  } catch {
    const npx = process.platform === 'win32' ? 'npx.cmd' : 'npx';
    return { cmd: npx, prefixArgs: ['--yes', '-p', npxPkg, globalBinName] };
  }
}

function fmtSize(buf) {
  const raw = buf.length;
  const gz = zlib.gzipSync(buf, { level: 9 }).length;
  return {
    raw,
    gz,
    text: `${raw.toLocaleString('en-US')} B (${(raw / 1000).toFixed(1)} KB) raw | ${gz.toLocaleString('en-US')} B (${(gz / 1000).toFixed(1)} KB) gzip-9`,
  };
}

function syncLicense() {
  const rootLic = fs.readFileSync(path.join(REPO_ROOT, 'LICENSE'));
  const pkgLicPath = path.join(PKG_DIR, 'LICENSE');
  if (!fs.existsSync(pkgLicPath) || !fs.readFileSync(pkgLicPath).equals(rootLic)) {
    fs.writeFileSync(pkgLicPath, rootLic);
  }
}

function buildPackage() {
  const pkgJson = JSON.parse(fs.readFileSync(path.join(PKG_DIR, 'package.json'), 'utf8'));
  assert.strictEqual(
    pkgJson.version,
    EXPECTED_VERSION,
    `bindings/js/package.json version (${pkgJson.version}) != EXPECTED_VERSION (${EXPECTED_VERSION})`,
  );
  assert.deepStrictEqual(
    pkgJson.dependencies ?? {},
    {},
    'bindings/js/package.json must have zero runtime dependencies',
  );

  syncLicense();

  console.log('[build_js_pkg] Checking MoonBit FFI targets (--deny-warn)...');
  runCmd('moon', ['-C', 'bindings/js/ffi', 'check', '--target', 'js', '--deny-warn']);
  runCmd('moon', ['-C', 'bindings/js/ffi', 'check', '--target', 'wasm-gc', '--deny-warn']);

  console.log('[build_js_pkg] Building MoonBit FFI JS ESM & Wasm-GC release artifacts...');
  runCmd('moon', ['-C', 'bindings/js/ffi', 'build', '--target', 'js', '--release']);
  runCmd('moon', ['-C', 'bindings/js/ffi', 'build', '--target', 'wasm-gc', '--release']);

  if (!fs.existsSync(JS_ARTIFACT)) {
    throw new Error(`Missing MoonBit JS artifact: ${JS_ARTIFACT}`);
  }
  if (!fs.existsSync(WASM_ARTIFACT)) {
    throw new Error(`Missing MoonBit Wasm-GC artifact: ${WASM_ARTIFACT}`);
  }

  fs.rmSync(DIST_DIR, { recursive: true, force: true });
  fs.mkdirSync(DIST_DIR, { recursive: true });
  fs.copyFileSync(WASM_ARTIFACT, DIST_WASM);

  const rawJsStats = fmtSize(fs.readFileSync(JS_ARTIFACT));

  const esbuild = resolveTool('ESBUILD_BIN', 'esbuild', 'esbuild', 'esbuild@0.28.2');
  console.log(
    `[build_js_pkg] Bundling & minifying ESM via ${esbuild.cmd} ${esbuild.prefixArgs.join(' ')}...`.trim(),
  );
  runCmd(esbuild.cmd, [
    ...esbuild.prefixArgs,
    path.join(SRC_DIR, 'index.ts'),
    path.join(SRC_DIR, 'wasm.ts'),
    path.join(SRC_DIR, 'shred.ts'),
    '--bundle',
    '--splitting',
    '--format=esm',
    '--minify',
    '--target=es2020',
    '--entry-names=[name]',
    '--chunk-names=chunk-[hash]',
    `--alias:#latticelog-ffi-js=${JS_ARTIFACT}`,
    '--external:node:fs/promises',
    `--outdir=${DIST_DIR}`,
  ]);

  const tsc = resolveTool('TSC_BIN', 'tsc', 'tsc', 'typescript@5.9.3');
  console.log(
    `[build_js_pkg] Emitting strict .d.ts declarations via ${tsc.cmd} ${tsc.prefixArgs.join(' ')}...`.trim(),
  );
  runCmd(tsc.cmd, [
    ...tsc.prefixArgs,
    '-p',
    path.join(PKG_DIR, 'tsconfig.json'),
    '--emitDeclarationOnly',
  ]);

  // Preserve the ESNext.Disposable lib reference on engine.d.ts so consumers
  // using target <= ES2022 with skipLibCheck: false still typecheck cleanly.
  const engineDtsPath = path.join(DIST_DIR, 'engine.d.ts');
  if (fs.existsSync(engineDtsPath)) {
    const engineDts = fs.readFileSync(engineDtsPath, 'utf8');
    if (!engineDts.startsWith('/// <reference lib="esnext.disposable" />')) {
      fs.writeFileSync(
        engineDtsPath,
        `/// <reference lib="esnext.disposable" />\n${engineDts}`,
        'utf8',
      );
    }
  }

  // Verify required outputs exist and no ambient internal alias leaked into dist/*.d.ts
  for (const rel of [
    'index.js',
    'index.d.ts',
    'wasm.js',
    'wasm.d.ts',
    'shred.js',
    'shred.d.ts',
    'engine.d.ts',
    'types.d.ts',
    'latticelog_core.wasm',
  ]) {
    const p = path.join(DIST_DIR, rel);
    assert.ok(fs.existsSync(p), `Missing expected dist output: ${rel}`);
    if (rel.endsWith('.d.ts')) {
      const content = fs.readFileSync(p, 'utf8');
      assert.ok(
        !content.includes('#latticelog-ffi-js'),
        `Internal alias #latticelog-ffi-js leaked into dist/${rel}`,
      );
    }
  }

  const indexStats = fmtSize(fs.readFileSync(path.join(DIST_DIR, 'index.js')));
  const wasmJsStats = fmtSize(fs.readFileSync(path.join(DIST_DIR, 'wasm.js')));
  const shredStats = fmtSize(fs.readFileSync(path.join(DIST_DIR, 'shred.js')));
  const wasmBinStats = fmtSize(fs.readFileSync(DIST_WASM));
  const chunkFiles = fs
    .readdirSync(DIST_DIR)
    .filter((f) => f.startsWith('chunk-') && f.endsWith('.js'))
    .sort();

  const rawDropPct = (((rawJsStats.raw - indexStats.raw) / rawJsStats.raw) * 100).toFixed(1);
  const gzDropPct = (((rawJsStats.gz - indexStats.gz) / rawJsStats.gz) * 100).toFixed(1);

  console.log('');
  console.log('=== @latticelog/core Release Artifact Sizes ===');
  console.log(`  ffi js (raw)       : ${rawJsStats.text}`);
  console.log(`  dist/index.js      : ${indexStats.text}  (-${rawDropPct}% raw, -${gzDropPct}% gzip-9)`);
  console.log(`  dist/wasm.js       : ${wasmJsStats.text}`);
  console.log(`  dist/shred.js      : ${shredStats.text}`);
  for (const cf of chunkFiles) {
    const cs = fmtSize(fs.readFileSync(path.join(DIST_DIR, cf)));
    console.log(`  dist/${cf.padEnd(13)} : ${cs.text}`);
  }
  console.log(`  dist/latticelog_core.wasm : ${wasmBinStats.text}`);
  console.log('===============================================');
  console.log('');
}

function verifyPackManifest() {
  console.log('[test] Verifying npm pack tarball purity (--dry-run --json)...');
  const npmCmd = process.platform === 'win32' ? 'npm.cmd' : 'npm';
  const raw = execFileSync(npmCmd, ['pack', '--dry-run', '--json'], {
    cwd: PKG_DIR,
    encoding: 'utf8',
    shell: needsWindowsShell(npmCmd),
  });
  const parsed = JSON.parse(raw);
  assert.ok(Array.isArray(parsed) && parsed.length === 1, 'Expected single npm pack entry');
  const entry = parsed[0];
  const filePaths = entry.files.map((f) => f.path);

  const forbidden = filePaths.filter(
    (p) =>
      p.endsWith('.mbt') ||
      p.includes('_build/') ||
      p.startsWith('tests/') ||
      p.startsWith('src/') ||
      p.startsWith('ffi/') ||
      p.startsWith('examples/') ||
      p.includes('node_modules/'),
  );
  assert.deepStrictEqual(forbidden, [], `Forbidden files leaked into npm pack: ${forbidden.join(', ')}`);

  for (const req of [
    'package.json',
    'README.md',
    'LICENSE',
    'dist/index.js',
    'dist/index.d.ts',
    'dist/wasm.js',
    'dist/wasm.d.ts',
    'dist/shred.js',
    'dist/shred.d.ts',
    'dist/latticelog_core.wasm',
  ]) {
    assert.ok(filePaths.includes(req), `Required file missing from npm pack: ${req}`);
  }

  console.log(
    `[test] npm pack purity PASSED (${filePaths.length} files, packed ${(entry.size / 1000).toFixed(1)} KB, unpacked ${(entry.unpackedSize / 1000).toFixed(1)} KB).`,
  );
}

function runTests(requireWasm) {
  console.log('[test] Running dual-backend node:test suite...');
  runCmd(process.execPath, ['--test', path.join(PKG_DIR, 'tests', 'core.test.mjs')], {
    env: {
      ...process.env,
      ...(requireWasm ? { LATTICELOG_REQUIRE_WASM: '1' } : {}),
    },
  });

  console.log('[test] Running all 3 production example templates...');
  for (const ex of EXAMPLES) {
    const rel = path.relative(REPO_ROOT, ex);
    console.log(`  -> ${rel}`);
    runCmd(process.execPath, [ex]);
  }

  verifyPackManifest();
}

function main() {
  const args = new Set(process.argv.slice(2));
  const doTest = args.has('--test');
  const requireWasm = args.has('--require-wasm');

  buildPackage();
  if (doTest) {
    runTests(requireWasm);
  }
}

main();
