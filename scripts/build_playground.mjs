#!/usr/bin/env node
/**
 * Unified zero-dependency build, esbuild@0.28.2 minification, and dual-backend
 * smoke verification script for `playground/` (`wehhew/latticelog_playground`).
 *
 * Usage:
 *   node scripts/build_playground.mjs [--smoke] [--require-wasm]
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
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const PLAYGROUND_DIR = path.join(REPO_ROOT, 'playground');
const WEB_DIR = path.join(PLAYGROUND_DIR, 'web');
const DIST_DIR = path.join(WEB_DIR, 'dist');

const WASM_ARTIFACT = path.join(
  PLAYGROUND_DIR,
  '_build',
  'wasm-gc',
  'release',
  'build',
  'wehhew',
  'latticelog_playground',
  'latticelog_playground.wasm',
);
const JS_ARTIFACT = path.join(
  PLAYGROUND_DIR,
  '_build',
  'js',
  'release',
  'build',
  'wehhew',
  'latticelog_playground',
  'latticelog_playground.js',
);

const DIST_WASM = path.join(DIST_DIR, 'latticelog_playground.wasm');
const DIST_JS = path.join(DIST_DIR, 'latticelog_playground.js');

const EXPECTED_EXPORTS = [
  'engine_version',
  'audit_rules_dsl',
  'audit_load',
  'audit_toggle_edge',
  'audit_toggle_vex',
  'audit_add_cve',
  'audit_explain',
  'playground_run',
  'playground_run_opts',
  'playground_query_rel',
  'playground_explain',
];

const EXPECTED_VERSION = '0.2.2';

// Minimal 53-byte Wasm-GC probe verifying Wasm-GC struct + wasm:js-string + importedStringConstants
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

function runCmd(cmd, args, opts = {}) {
  execFileSync(cmd, args, {
    cwd: REPO_ROOT,
    stdio: 'inherit',
    shell: needsWindowsShell(cmd),
    ...opts,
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
    const npx = process.platform === 'win32' ? 'npx.cmd' : 'npx';
    return { cmd: npx, prefixArgs: ['--yes', 'esbuild@0.28.2'] };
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

function buildPlayground() {
  console.log('[build_playground] Building Wasm-GC release target...');
  runCmd('moon', ['-C', 'playground', 'build', '--target', 'wasm-gc', '--release']);

  console.log('[build_playground] Building JS ESM release target...');
  runCmd('moon', ['-C', 'playground', 'build', '--target', 'js', '--release']);

  if (!fs.existsSync(WASM_ARTIFACT)) {
    throw new Error(`Missing Wasm-GC build artifact: ${WASM_ARTIFACT}`);
  }
  if (!fs.existsSync(JS_ARTIFACT)) {
    throw new Error(`Missing JS ESM build artifact: ${JS_ARTIFACT}`);
  }

  fs.mkdirSync(DIST_DIR, { recursive: true });
  fs.copyFileSync(WASM_ARTIFACT, DIST_WASM);

  const rawJsBuf = fs.readFileSync(JS_ARTIFACT);
  const rawJsStats = fmtSize(rawJsBuf);

  const esbuild = resolveEsbuild();
  console.log(`[build_playground] Minifying JS ESM via ${esbuild.cmd} ${esbuild.prefixArgs.join(' ')}...`.trim());
  runCmd(esbuild.cmd, [
    ...esbuild.prefixArgs,
    JS_ARTIFACT,
    '--minify',
    '--format=esm',
    '--target=es2020',
    `--outfile=${DIST_JS}`,
  ]);

  const wasmStats = fmtSize(fs.readFileSync(DIST_WASM));
  const minJsStats = fmtSize(fs.readFileSync(DIST_JS));

  const rawDropPct = (((rawJsStats.raw - minJsStats.raw) / rawJsStats.raw) * 100).toFixed(1);
  const gzDropPct = (((rawJsStats.gz - minJsStats.gz) / rawJsStats.gz) * 100).toFixed(1);

  console.log('');
  console.log('=== Playground Release Artifact Sizes ===');
  console.log(`  wasm-gc   : ${wasmStats.text}`);
  console.log(`  js (raw)  : ${rawJsStats.text}`);
  console.log(`  js (min)  : ${minJsStats.text}  (-${rawDropPct}% raw, -${gzDropPct}% gzip-9)`);
  console.log('=========================================');
  console.log('');
}

function wrapJsModule(mod) {
  for (const name of EXPECTED_EXPORTS) {
    assert.strictEqual(typeof mod[name], 'function', `JS ESM missing export: ${name}`);
  }
  return {
    engine_version: () => mod.engine_version(),
    audit_rules_dsl: () => mod.audit_rules_dsl(),
    audit_load: (jsonStr, extraCvesJson) => mod.audit_load(jsonStr, extraCvesJson),
    audit_toggle_edge: (src, dst, remove) => mod.audit_toggle_edge(src, dst, Boolean(remove)),
    audit_toggle_vex: (pkg, cve, exempt) => mod.audit_toggle_vex(pkg, cve, Boolean(exempt)),
    audit_add_cve: (pkg, cve, sev, summary) => mod.audit_add_cve(pkg, cve, sev, summary),
    audit_explain: (rel, keyJson) => mod.audit_explain(rel, keyJson),
    playground_run: (dsl, enableProv) => mod.playground_run(dsl, Boolean(enableProv)),
    playground_run_opts: (dsl, enableProv, narrowIters, thresholdsCsv) =>
      mod.playground_run_opts(dsl, Boolean(enableProv), Number(narrowIters) | 0, String(thresholdsCsv || '')),
    playground_query_rel: (rel) => mod.playground_query_rel(rel),
    playground_explain: (rel, keyJson) => mod.playground_explain(rel, keyJson),
  };
}

function wrapWasmExports(exp) {
  for (const name of EXPECTED_EXPORTS) {
    assert.strictEqual(typeof exp[name], 'function', `Wasm-GC missing export: ${name}`);
  }
  return {
    engine_version: () => exp.engine_version(),
    audit_rules_dsl: () => exp.audit_rules_dsl(),
    audit_load: (jsonStr, extraCvesJson) => exp.audit_load(jsonStr, extraCvesJson),
    audit_toggle_edge: (src, dst, remove) => exp.audit_toggle_edge(src, dst, remove ? 1 : 0),
    audit_toggle_vex: (pkg, cve, exempt) => exp.audit_toggle_vex(pkg, cve, exempt ? 1 : 0),
    audit_add_cve: (pkg, cve, sev, summary) => exp.audit_add_cve(pkg, cve, sev, summary),
    audit_explain: (rel, keyJson) => exp.audit_explain(rel, keyJson),
    playground_run: (dsl, enableProv) => exp.playground_run(dsl, enableProv ? 1 : 0),
    playground_run_opts: (dsl, enableProv, narrowIters, thresholdsCsv) =>
      exp.playground_run_opts(dsl, enableProv ? 1 : 0, Number(narrowIters) | 0, String(thresholdsCsv || '')),
    playground_query_rel: (rel) => exp.playground_query_rel(rel),
    playground_explain: (rel, keyJson) => exp.playground_explain(rel, keyJson),
  };
}

async function supportsWasmJsString() {
  try {
    await WebAssembly.instantiate(WASM_JS_STRING_PROBE, {}, WASM_COMPILE_OPTS);
    return true;
  } catch {
    return false;
  }
}

function runSuiteOnBackend(api, samples, npm520Json, label) {
  const outputs = new Map();
  const record = (key, raw) => {
    outputs.set(key, raw);
    return raw;
  };

  // 1. Version & rules DSL
  const ver = record('engine_version', api.engine_version());
  assert.strictEqual(ver, EXPECTED_VERSION, `[${label}] unexpected engine_version: ${ver}`);

  const rules = record('audit_rules_dsl', api.audit_rules_dsl());
  assert.ok(rules.includes('lat ProdDist'), `[${label}] audit_rules_dsl missing ProdDist`);

  // 2. All 5 playground presets + playground_explain + playground_query_rel
  const expectedPresets = ['sbom', 'guard', 'rbac', 'mesh', 'ssa'];
  for (const key of expectedPresets) {
    const preset = samples.PLAYGROUND_PRESETS[key];
    assert.ok(preset, `Missing preset ${key} in samples.js`);
    const raw = record(`preset:${key}:run`, api.playground_run_opts(preset.dsl, true, 4, '0,8,64,128'));
    const data = JSON.parse(raw);
    assert.strictEqual(data.ok, true, `[${label}] preset ${key} failed: ${data.diagnostic || data.message}`);
    assert.ok(Array.isArray(data.relations) && data.relations.length > 0, `[${label}] preset ${key} returned no relations`);

    const defRel = data.relations.find((r) => r.name === preset.defaultRel);
    assert.ok(defRel, `[${label}] preset ${key} missing defaultRel ${preset.defaultRel}`);
    assert.ok(defRel.rows.length > 0, `[${label}] preset ${key} defaultRel ${preset.defaultRel} has 0 rows`);

    // Verify specific guard multi-hop properties
    if (key === 'guard') {
      const linkHops = data.relations.find((r) => r.name === 'LinkHops');
      const pkgHops = data.relations.find((r) => r.name === 'PkgHops');
      assert.ok(
        linkHops && linkHops.rows.some((r) => r.src === 'docs/link_a' && r.dst === 'secrets/.env.prod' && String(r.hops) === '2'),
        `[${label}] guard preset missing 2-hop LinkHops secret escape`,
      );
      assert.ok(
        pkgHops && pkgHops.rows.some((r) => r.src_pkg === 'core-auth' && r.downstream === 'public-cli' && String(r.hops) === '2'),
        `[${label}] guard preset missing 2-hop PkgHops release blast radius`,
      );
      assert.ok(
        defRel.rows.some((r) => r.code === 'symlink_secret_escape') &&
          defRel.rows.some((r) => r.code === 'transitive_release_impact'),
        `[${label}] guard preset DenyReason missing expected codes`,
      );
    }

    // Explain first row of defaultRel
    const firstRow = defRel.rows[0];
    const keyArr = defRel.cols.slice(0, defRel.key_arity).map((c) => firstRow[c]);
    const expRaw = record(`preset:${key}:explain`, api.playground_explain(defRel.name, JSON.stringify(keyArr)));
    const exp = JSON.parse(expRaw);
    assert.strictEqual(exp.ok, true, `[${label}] preset ${key} explain error`);
    assert.strictEqual(exp.found, true, `[${label}] preset ${key} explain not found`);
    assert.ok(exp.dag && Object.keys(exp.dag.nodes || {}).length > 0, `[${label}] preset ${key} empty proof DAG`);

    // Direct relation query on defaultRel
    const qRaw = record(`preset:${key}:query`, api.playground_query_rel(defRel.name));
    const q = JSON.parse(qRaw);
    assert.strictEqual(q.ok, true, `[${label}] preset ${key} query_rel failed`);
    assert.strictEqual(q.rows.length, defRel.rows.length, `[${label}] preset ${key} query_rel row count mismatch`);
  }

  // Unknown relation suggestion check
  const badRelRaw = record('query_rel:typo', api.playground_query_rel('LoopRang'));
  const badRel = JSON.parse(badRelRaw);
  assert.strictEqual(badRel.ok, false, `[${label}] expected error for typo relation`);

  // 3. E006 diagnostic check
  const e006Raw = record('e006', api.playground_run(samples.E006_ERROR_SNIPPET, true));
  const e006 = JSON.parse(e006Raw);
  assert.strictEqual(e006.ok, false, `[${label}] E006 snippet unexpectedly succeeded`);
  assert.strictEqual(e006.code, 'E006', `[${label}] expected E006, got ${e006.code}`);

  // 4. P2 regressions: tab/overflow thresholds & Any-column Int64 explain fallback
  const anyDsl = `
rel AnyBox(k: Any, label: Str).
AnyBox(42, "small").
AnyBox(9007199254740993, "i64").
`;
  const anyRunRaw = record(
    'p2:any_run',
    api.playground_run_opts(anyDsl, true, 4, '0\t8,\t99999999999999999999999, 64\t128'),
  );
  const anyRun = JSON.parse(anyRunRaw);
  assert.strictEqual(anyRun.ok, true, `[${label}] AnyBox run failed`);
  const anyExp1 = JSON.parse(record('p2:any_exp_small', api.playground_explain('AnyBox', '["42","small"]')));
  const anyExp2 = JSON.parse(
    record('p2:any_exp_i64', api.playground_explain('AnyBox', '["9007199254740993","i64"]')),
  );
  assert.strictEqual(anyExp1.ok && anyExp1.found, true, `[${label}] AnyBox Int(42) explain fallback failed`);
  assert.strictEqual(anyExp2.ok && anyExp2.found, true, `[${label}] AnyBox Int64 explain fallback failed`);

  // 5. Audit: npm lockfile + explain + What-If (edge toggle, VEX toggle, add CVE)
  const npmRaw = record('audit:npm', api.audit_load(JSON.stringify(samples.SAMPLE_NPM_LOCKFILE), '[]'));
  const npmData = JSON.parse(npmRaw);
  assert.strictEqual(npmData.ok, true, `[${label}] npm audit failed`);
  assert.ok(npmData.prod_dist.length > 0 && npmData.vuln_impacts.length > 0 && npmData.license_conflicts.length > 0);

  const v0 = npmData.vuln_impacts[0];
  const npmExp = JSON.parse(
    record(
      'audit:npm:explain_vuln',
      api.audit_explain('VulnImpact', JSON.stringify([v0.pkg, v0.origin_pkg, v0.cve, v0.sev])),
    ),
  );
  assert.strictEqual(npmExp.ok && npmExp.found, true, `[${label}] npm audit_explain VulnImpact failed`);

  const c0 = npmData.license_conflicts[0];
  const npmLicExp = JSON.parse(
    record(
      'audit:npm:explain_lic',
      api.audit_explain('LicenseConflict', JSON.stringify([c0.root, c0.root_lic, c0.bad_lic])),
    ),
  );
  assert.strictEqual(npmLicExp.ok && npmLicExp.found, true, `[${label}] npm audit_explain LicenseConflict failed`);

  const edgeOff = JSON.parse(
    record('audit:npm:edge_off', api.audit_toggle_edge('report-gen@1.4.0', 'crypto-utils@0.9.3', true)),
  );
  assert.strictEqual(edgeOff.ok, true);
  assert.ok(edgeOff.vuln_impacts.length < npmData.vuln_impacts.length, `[${label}] retract edge did not reduce vuln_impacts`);

  const edgeOn = JSON.parse(
    record('audit:npm:edge_on', api.audit_toggle_edge('report-gen@1.4.0', 'crypto-utils@0.9.3', false)),
  );
  assert.strictEqual(edgeOn.ok, true);
  assert.strictEqual(edgeOn.vuln_impacts.length, npmData.vuln_impacts.length);

  const vexOn = JSON.parse(
    record('audit:npm:vex_on', api.audit_toggle_vex('crypto-utils@0.9.3', 'CVE-2026-4102', true)),
  );
  assert.strictEqual(vexOn.ok, true);
  assert.ok(vexOn.vuln_impacts.length < npmData.vuln_impacts.length, `[${label}] VEX exempt did not reduce vuln_impacts`);

  const addCve = JSON.parse(
    record('audit:npm:add_cve', api.audit_add_cve('jwt-lite@1.2.0', 'CVE-2026-9999', 'high', 'Smoke test CVE')),
  );
  assert.strictEqual(addCve.ok, true);
  assert.ok(addCve.vuln_impacts.some((r) => r.cve === 'CVE-2026-9999'));

  // 6. Audit: CycloneDX SBOM + explain
  const cdxRaw = record('audit:cdx', api.audit_load(JSON.stringify(samples.SAMPLE_CYCLONEDX_SBOM), '[]'));
  const cdxData = JSON.parse(cdxRaw);
  assert.strictEqual(cdxData.ok, true, `[${label}] CycloneDX audit failed`);
  assert.strictEqual(cdxData.format, 'cyclonedx-sbom');
  assert.ok(cdxData.vuln_impacts.length > 0 && cdxData.license_conflicts.length > 0);
  const cv0 = cdxData.vuln_impacts[0];
  const cdxExp = JSON.parse(
    record(
      'audit:cdx:explain',
      api.audit_explain('VulnImpact', JSON.stringify([cv0.pkg, cv0.origin_pkg, cv0.cve, cv0.sev])),
    ),
  );
  assert.strictEqual(cdxExp.ok && cdxExp.found, true, `[${label}] CycloneDX audit_explain failed`);

  // 7. Audit: 524-package stress lockfile
  const bigRaw = record('audit:520', api.audit_load(npm520Json, '[]'));
  const bigData = JSON.parse(bigRaw);
  assert.strictEqual(bigData.ok, true, `[${label}] 524-pkg audit failed`);
  assert.ok(bigData.all_pkgs.length >= 500, `[${label}] expected >=500 packages, got ${bigData.all_pkgs.length}`);

  // 8. Regression: Monorepo `link: true` + `workspaces` + non-optional/optional `peerDependencies`
  const monorepoLock = {
    name: 'monorepo-root',
    version: '1.0.0',
    lockfileVersion: 3,
    packages: {
      '': { name: 'monorepo-root', version: '1.0.0', license: 'MIT', workspaces: ['packages/*'] },
      'packages/ws-app': {
        version: '2.3.4',
        license: 'MIT',
        dependencies: { 'ws-dep': '^1.0.0' },
        peerDependencies: { 'req-peer': '^1.0.0', 'opt-peer': '^1.0.0' },
        peerDependenciesMeta: { 'opt-peer': { optional: true } },
      },
      'node_modules/@acme/ws-app': { resolved: 'packages/ws-app', link: true },
      'node_modules/ws-dep': { version: '1.2.3', license: 'MIT' },
      'node_modules/req-peer': { version: '1.5.0', license: 'Apache-2.0' },
      'node_modules/opt-peer': { version: '1.9.0', license: 'GPL-3.0-only' },
    },
  };
  const monorepoCves = [{ pkg: 'ws-dep@1.2.3', cve: 'CVE-2026-7777', sev: 'high', summary: 'Workspace CVE' }];
  const monoRaw = record('audit:reg:monorepo', api.audit_load(JSON.stringify(monorepoLock), JSON.stringify(monorepoCves)));
  const monoData = JSON.parse(monoRaw);
  assert.strictEqual(monoData.ok, true, `[${label}] monorepo regression failed`);
  assert.ok(!monoData.all_pkgs.some((p) => p.pkg.endsWith('@0.0.0')), `[${label}] ghost @0.0.0 package emitted`);
  const monoProdSet = new Set(monoData.prod_dist.map((p) => p.pkg));
  assert.ok(monoProdSet.has('@acme/ws-app@2.3.4'), `[${label}] workspace member missing from prod_dist`);
  assert.ok(monoProdSet.has('ws-dep@1.2.3'), `[${label}] workspace dependency missing from prod_dist`);
  assert.ok(monoProdSet.has('req-peer@1.5.0'), `[${label}] non-optional peerDependency missing from prod_dist`);
  assert.ok(!monoProdSet.has('opt-peer@1.9.0'), `[${label}] optional peerDependency leaked into prod_dist`);
  assert.strictEqual(monoData.license_conflicts.length, 0, `[${label}] optional GPL peer caused false license conflict`);
  const monoHit = monoData.vuln_impacts.find((v) => v.pkg === 'monorepo-root@1.0.0' && v.cve === 'CVE-2026-7777');
  assert.ok(monoHit, `[${label}] workspace CVE did not propagate to monorepo root`);
  const monoExp = JSON.parse(
    record(
      'audit:reg:monorepo:explain',
      api.audit_explain('VulnImpact', JSON.stringify([monoHit.pkg, monoHit.origin_pkg, monoHit.cve, monoHit.sev])),
    ),
  );
  assert.strictEqual(monoExp.ok && monoExp.found, true, `[${label}] monorepo CVE audit_explain failed`);
  assert.ok(monoExp.dag && Object.keys(monoExp.dag.nodes || {}).length > 0, `[${label}] monorepo CVE empty DAG`);

  // 9. Regression: SPDX `OR` / `AND` / `WITH` expression semantics
  const spdxCleanLock = {
    name: 'spdx-clean-app',
    version: '1.0.0',
    lockfileVersion: 3,
    packages: {
      '': {
        name: 'spdx-clean-app',
        version: '1.0.0',
        license: 'MIT',
        dependencies: { 'dual-or': '^1.0.0', 'with-llvm': '^1.0.0', 'with-classpath': '^1.0.0' },
      },
      'node_modules/dual-or': { version: '1.0.0', license: '(MIT OR GPL-3.0-only)' },
      'node_modules/with-llvm': { version: '1.0.0', license: 'Apache-2.0 WITH LLVM-exception' },
      'node_modules/with-classpath': { version: '1.0.0', license: 'GPL-2.0-only WITH Classpath-exception-2.0' },
    },
  };
  const spdxClean = JSON.parse(record('audit:reg:spdx_clean', api.audit_load(JSON.stringify(spdxCleanLock), '[]')));
  assert.strictEqual(spdxClean.ok, true, `[${label}] spdx_clean failed`);
  assert.strictEqual(spdxClean.copyleft_risks.length, 0, `[${label}] (MIT OR GPL-3.0-only) / WITH triggered false copyleft`);
  assert.strictEqual(spdxClean.license_conflicts.length, 0, `[${label}] (MIT OR GPL-3.0-only) / WITH triggered false conflict`);
  const withRow = spdxClean.trans_lic.find((r) => r.pkg === 'with-llvm@1.0.0');
  assert.ok(withRow && withRow.lics.includes('Apache-2.0 WITH LLVM-exception'), `[${label}] WITH unit lost`);
  assert.ok(!withRow.lics.includes('LLVM-exception'), `[${label}] WITH exception split into standalone license`);

  const spdxAndLock = {
    name: 'spdx-and-app',
    version: '1.0.0',
    lockfileVersion: 3,
    packages: {
      '': { name: 'spdx-and-app', version: '1.0.0', license: 'MIT', dependencies: { 'and-gpl': '^1.0.0' } },
      'node_modules/and-gpl': { version: '1.0.0', license: '(MIT AND GPL-3.0-only)' },
    },
  };
  const spdxAnd = JSON.parse(record('audit:reg:spdx_and', api.audit_load(JSON.stringify(spdxAndLock), '[]')));
  assert.strictEqual(spdxAnd.ok, true);
  assert.ok(
    spdxAnd.license_conflicts.some((c) => c.bad_lic === 'GPL-3.0-only'),
    `[${label}] (MIT AND GPL-3.0-only) failed to trigger license conflict`,
  );

  const spdxAllGplOrLock = {
    name: 'spdx-allgpl-app',
    version: '1.0.0',
    lockfileVersion: 3,
    packages: {
      '': { name: 'spdx-allgpl-app', version: '1.0.0', license: 'MIT', dependencies: { 'gpl-or-gpl': '^1.0.0' } },
      'node_modules/gpl-or-gpl': { version: '1.0.0', license: '(GPL-2.0-only OR GPL-3.0-only)' },
    },
  };
  const spdxAllGpl = JSON.parse(record('audit:reg:spdx_allgpl', api.audit_load(JSON.stringify(spdxAllGplOrLock), '[]')));
  assert.strictEqual(spdxAllGpl.ok, true);
  assert.ok(
    spdxAllGpl.license_conflicts.some((c) => c.bad_lic === 'GPL-2.0-only' || c.bad_lic === 'GPL-3.0-only'),
    `[${label}] (GPL-2.0-only OR GPL-3.0-only) failed to trigger license conflict`,
  );

  return outputs;
}

async function runSmoke(requireWasm) {
  const samples = await import(pathToFileURL(path.join(WEB_DIR, 'samples.js')).href);
  const npm520Json = fs.readFileSync(path.join(WEB_DIR, 'samples', 'npm-lock-520pkgs.json'), 'utf8');

  console.log('[smoke] Loading minified JS ESM module...');
  const jsMod = await import(pathToFileURL(DIST_JS).href);
  const jsApi = wrapJsModule(jsMod);
  const jsOutputs = runSuiteOnBackend(jsApi, samples, npm520Json, 'js-esm');
  console.log(`[smoke] JS ESM PASSED (${jsOutputs.size} checks verified).`);

  const wasmOk = await supportsWasmJsString();
  if (!wasmOk) {
    const msg = `[smoke] Node ${process.version} lacks Wasm-GC js-string builtins / importedStringConstants (requires Node 24+).`;
    if (requireWasm) {
      console.error(`ERROR: ${msg} Failing because --require-wasm was specified.`);
      process.exit(1);
    }
    console.log(`${msg} Skipping Wasm-GC parity check locally.`);
    return;
  }

  console.log('[smoke] Loading Wasm-GC module with js-string builtins...');
  const wasmBytes = fs.readFileSync(DIST_WASM);
  const { instance } = await WebAssembly.instantiate(wasmBytes, {}, WASM_COMPILE_OPTS);
  const wasmApi = wrapWasmExports(instance.exports);
  const wasmOutputs = runSuiteOnBackend(wasmApi, samples, npm520Json, 'wasm-gc');
  console.log(`[smoke] Wasm-GC PASSED (${wasmOutputs.size} checks verified).`);

  assert.strictEqual(wasmOutputs.size, jsOutputs.size, 'Mismatch in check count between Wasm-GC and JS ESM');
  for (const [key, jsRaw] of jsOutputs.entries()) {
    const wasmRaw = wasmOutputs.get(key);
    assert.strictEqual(
      wasmRaw,
      jsRaw,
      `Byte-for-byte JSON parity mismatch on "${key}" between Wasm-GC and minified JS ESM`,
    );
  }
  console.log(`[smoke] Dual-backend byte-for-byte parity PASSED (${jsOutputs.size}/${jsOutputs.size} identical).`);
}

async function main() {
  const args = new Set(process.argv.slice(2));
  const smoke = args.has('--smoke');
  const requireWasm = args.has('--require-wasm');

  buildPlayground();
  if (smoke) {
    await runSmoke(requireWasm);
  }
}

main().catch((err) => {
  console.error('[build_playground] FAILED:', err);
  process.exit(1);
});
