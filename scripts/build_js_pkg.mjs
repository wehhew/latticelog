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
import os from 'node:os';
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

function verifyIsolatedConsumer(requireWasm) {
  console.log(
    '[test] Running isolated npm pack + dual moduleResolution tsc (nodenext & bundler) consumer check...',
  );
  const npmCmd = process.platform === 'win32' ? 'npm.cmd' : 'npm';
  const tsc = resolveTool('TSC_BIN', 'tsc', 'tsc', 'typescript@5.9.3');
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'latticelog-consumer-'));
  try {
    const packOut = execFileSync(
      npmCmd,
      ['pack', '--pack-destination', tmpRoot, '--json'],
      {
        cwd: PKG_DIR,
        encoding: 'utf8',
        shell: needsWindowsShell(npmCmd),
      },
    );
    const packInfo = JSON.parse(packOut)[0];
    const tgzPath = path.join(tmpRoot, packInfo.filename);
    const tgzBytes = fs.statSync(tgzPath).size;
    console.log(
      `  packed tarball: ${packInfo.filename} (${tgzBytes.toLocaleString('en-US')} B / ${(tgzBytes / 1000).toFixed(1)} KB, ${packInfo.files.length} files)`,
    );

    const appDir = path.join(tmpRoot, 'app');
    fs.mkdirSync(appDir, { recursive: true });
    fs.writeFileSync(
      path.join(appDir, 'package.json'),
      JSON.stringify(
        { name: 'latticelog-consumer-smoke', private: true, type: 'module' },
        null,
        2,
      ) + '\n',
      'utf8',
    );
    runCmd(
      npmCmd,
      ['install', '--offline', '--no-audit', '--no-fund', '--no-package-lock', tgzPath],
      { cwd: appDir },
    );

    const consumerTs = `import {
  LatticeEngine,
  LatticeError,
  VERSION,
  activeHandles,
  validateProgram,
  type EngineConfig,
  type PlanSummary,
  type ProofDag,
  type RunStats,
} from '@latticelog/core';
import {
  WASM_COMPILE_OPTIONS,
  createWasmEngine,
  isWasmGcSupported,
  loadWasmRuntime,
  type WasmRuntime,
} from '@latticelog/core/wasm';
import {
  expr,
  rule,
  shredRule,
  shredSpec,
  step,
  type ShredSpec,
} from '@latticelog/core/shred';

const cfg: EngineConfig = { enableProvenance: true, widenThresholds: [0, '8', 64n] };
const plan: PlanSummary = validateProgram('rel Edge(a: Str, b: Str).');
const spec: ShredSpec = shredSpec([
  shredRule()
    .path(step.field('edges'), step.eachElem())
    .rel('Edge')
    .cols(expr.field('a'), expr.coalesce(expr.field('b'), expr.const('x'))),
  rule({ rel: 'Edge', cols: [expr.const('p'), expr.const('q')] }),
]);

{
  using eng = new LatticeEngine(cfg);
  eng.loadProgram('rel Edge(a: Str, b: Str).');
  eng.loadJsonShred({ edges: [{ a: 'u', b: 'v' }] }, spec);
  const stats: RunStats = eng.run();
  const fork: LatticeEngine = eng.fork();
  const proof: ProofDag | null = fork.explain('Edge', ['u', 'v']);
  fork.close();
  void stats;
  void proof;
}

async function checkWasm(): Promise<WasmRuntime | null> {
  if (!(await isWasmGcSupported())) return null;
  const rt = await loadWasmRuntime();
  const we = await createWasmEngine(cfg);
  we.close();
  return rt;
}

void VERSION;
void LatticeError;
void activeHandles;
void plan;
void WASM_COMPILE_OPTIONS;
void checkWasm;
`;
    fs.writeFileSync(path.join(appDir, 'check.ts'), consumerTs, 'utf8');

    // 1) moduleResolution: "nodenext" with strict + skipLibCheck: false
    fs.writeFileSync(
      path.join(appDir, 'tsconfig.nodenext.json'),
      JSON.stringify(
        {
          compilerOptions: {
            target: 'ES2022',
            module: 'NodeNext',
            moduleResolution: 'NodeNext',
            strict: true,
            noEmit: true,
            skipLibCheck: false,
          },
          include: ['check.ts'],
        },
        null,
        2,
      ) + '\n',
      'utf8',
    );
    runCmd(tsc.cmd, [...tsc.prefixArgs, '-p', path.join(appDir, 'tsconfig.nodenext.json')], {
      cwd: appDir,
    });
    console.log('  tsc --noEmit (moduleResolution: nodenext, skipLibCheck: false): PASSED');

    // 2) moduleResolution: "bundler" with strict + skipLibCheck: false
    fs.writeFileSync(
      path.join(appDir, 'tsconfig.bundler.json'),
      JSON.stringify(
        {
          compilerOptions: {
            target: 'ES2022',
            module: 'ESNext',
            moduleResolution: 'Bundler',
            strict: true,
            noEmit: true,
            skipLibCheck: false,
          },
          include: ['check.ts'],
        },
        null,
        2,
      ) + '\n',
      'utf8',
    );
    runCmd(tsc.cmd, [...tsc.prefixArgs, '-p', path.join(appDir, 'tsconfig.bundler.json')], {
      cwd: appDir,
    });
    console.log('  tsc --noEmit (moduleResolution: bundler,  skipLibCheck: false): PASSED');

    // 3) Live runtime import from installed @latticelog/core, /wasm, /shred
    const runtimeSmoke = `import assert from 'node:assert/strict';
import { LatticeEngine, VERSION, activeHandles } from '@latticelog/core';
import { isWasmGcSupported, createWasmEngine } from '@latticelog/core/wasm';
import { shredSpec, shredRule, step, expr } from '@latticelog/core/shred';

assert.strictEqual(VERSION, '${EXPECTED_VERSION}');
const spec = shredSpec([
  shredRule().path(step.field('edges'), step.eachElem()).rel('Edge').cols(expr.field('a'), expr.field('b')),
]);
const eng = new LatticeEngine({ enableProvenance: true });
eng.loadProgram('rel Edge(a: Str, b: Str). rel Reach(a: Str, b: Str). Reach(a,b):-Edge(a,b). Reach(a,c):-Reach(a,b),Edge(b,c).');
eng.loadJsonShred({ edges: [{ a: 'x', b: 'y' }, { a: 'y', b: 'z' }] }, spec);
eng.run();
const jsRows = eng.query('Reach');
assert.strictEqual(jsRows.length, 3);
assert.ok(eng.explain('Reach', ['x', 'z']) !== null);
eng.close();
assert.strictEqual(activeHandles(), 0);

const wasmOk = await isWasmGcSupported();
if (${requireWasm ? 'true' : 'false'} && !wasmOk) {
  throw new Error('Wasm-GC required in isolated consumer check');
}
if (wasmOk) {
  const we = await createWasmEngine({ enableProvenance: true });
  we.loadProgram('rel Edge(a: Str, b: Str). rel Reach(a: Str, b: Str). Reach(a,b):-Edge(a,b). Reach(a,c):-Reach(a,b),Edge(b,c).');
  we.loadJsonShred({ edges: [{ a: 'x', b: 'y' }, { a: 'y', b: 'z' }] }, spec);
  we.run();
  assert.deepStrictEqual(we.query('Reach'), jsRows);
  we.close();
}
console.log('  isolated consumer ESM runtime (js-esm' + (wasmOk ? ' + wasm-gc' : '') + '): PASSED');
`;
    fs.writeFileSync(path.join(appDir, 'smoke.mjs'), runtimeSmoke, 'utf8');
    runCmd(process.execPath, [path.join(appDir, 'smoke.mjs')], { cwd: appDir });

    // 4) Browser/Workers bundler compatibility (zero Node-builtin resolution failures)
    const esbuild = resolveTool('ESBUILD_BIN', 'esbuild', 'esbuild', 'esbuild@0.28.2');
    fs.writeFileSync(
      path.join(appDir, 'browser-entry.mjs'),
      `export { LatticeEngine, validateProgram } from '@latticelog/core';\n` +
        `export { isWasmGcSupported, loadWasmRuntime, createWasmEngine } from '@latticelog/core/wasm';\n` +
        `export { shredSpec, shredRule, step, expr } from '@latticelog/core/shred';\n`,
      'utf8',
    );
    runCmd(
      esbuild.cmd,
      [
        ...esbuild.prefixArgs,
        path.join(appDir, 'browser-entry.mjs'),
        '--bundle',
        '--platform=browser',
        '--format=esm',
        '--outfile=' + path.join(appDir, 'browser-bundle.mjs'),
      ],
      { cwd: appDir },
    );
    console.log('  esbuild --bundle --platform=browser (@latticelog/core + /wasm + /shred): PASSED');
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

function runTests(requireWasm, runConsumerCheck) {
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
  if (runConsumerCheck) {
    verifyIsolatedConsumer(requireWasm);
  }
}

function main() {
  const args = new Set(process.argv.slice(2));
  const doTest = args.has('--test');
  const requireWasm = args.has('--require-wasm');
  const consumerOnly = args.has('--consumer-check');

  buildPackage();
  if (doTest) {
    runTests(requireWasm, true);
  } else if (consumerOnly) {
    verifyPackManifest();
    verifyIsolatedConsumer(requireWasm);
  }
}

main();
