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

const EXPECTED_VERSION = '0.3.0';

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

async function runFeatureSmoke(jsOutputs, samples) {
  const shareMod = await import(pathToFileURL(path.join(WEB_DIR, 'share.js')).href);
  const exportMod = await import(pathToFileURL(path.join(WEB_DIR, 'export.js')).href);
  const runtimeMod = await import(pathToFileURL(path.join(WEB_DIR, 'runtime.js')).href);

  // 1. #code= URL hash sharing round-trip (compressed z: + uncompressed u: + size/malformed guards)
  const sampleDsl = `${samples.PLAYGROUND_PRESETS.guard.dsl}\n// 中文注释 & \`backtick\` \${interp}\n`;
  const zToken = await shareMod.encodeSharePayload({
    dsl: sampleDsl,
    prov: true,
    narrowIters: 6,
    thresholds: '0,+8,64,9007199254740993',
    activeRel: 'DenyReason',
    preset: 'guard',
  });
  assert.ok(zToken.startsWith('z:'), `expected deflate-raw z: prefix, got ${zToken.slice(0, 6)}`);
  const shareUrl = shareMod.buildShareUrl('https://wehhew.github.io/latticelog/playground/?preset=sbom', zToken);
  assert.ok(!shareUrl.includes('preset=sbom'), 'buildShareUrl should strip conflicting ?preset=');
  const decodedZ = await shareMod.decodeShareHash(new URL(shareUrl).hash);
  assert.ok(decodedZ, 'decodeShareHash(z:) returned null');
  assert.strictEqual(decodedZ.dsl, sampleDsl);
  assert.strictEqual(decodedZ.prov, true);
  assert.strictEqual(decodedZ.narrowIters, 6);
  assert.strictEqual(decodedZ.thresholds, '0,+8,64,9007199254740993');
  assert.strictEqual(decodedZ.activeRel, 'DenyReason');
  assert.strictEqual(decodedZ.preset, 'guard');

  const uToken = await shareMod.encodeSharePayload(
    { dsl: 'rel P(x: Str). P("ok").', prov: false, narrowIters: 0, thresholds: '' },
    { compress: false },
  );
  assert.ok(uToken.startsWith('u:'), 'expected uncompressed u: fallback token');
  const decodedU = await shareMod.decodeShareHash(`#code=${uToken}`);
  assert.ok(decodedU && decodedU.dsl === 'rel P(x: Str). P("ok").' && decodedU.prov === false);

  // Enforce MAX_SHARE_ENCODED_CHARS on encode so encodeSharePayload never emits undecodable tokens
  await assert.rejects(
    () => shareMod.encodeSharePayload({ dsl: 'x'.repeat(100_000) }, { compress: false }),
    /exceeds maximum URL hash length/,
  );

  assert.strictEqual(await shareMod.decodeShareHash(''), null);
  assert.strictEqual(await shareMod.decodeShareHash('#code=z:!!!invalid!!!'), null);
  assert.strictEqual(await shareMod.decodeShareHash('#code=x:abc'), null);

  // 2. Copy as @latticelog/core TS snippet (verify real Engine API methods!)
  const ts = shareMod.generateCoreTsSnippet({
    dsl: sampleDsl,
    activeRel: 'DenyReason',
    prov: true,
    narrowIters: 4,
    thresholds: '0,+8,64,9007199254740993',
  });
  assert.ok(ts.includes("import { Engine } from '@latticelog/core';"), 'TS snippet missing @latticelog/core import');
  assert.ok(ts.includes('new Engine({'), 'TS snippet missing Engine constructor');
  assert.ok(ts.includes('widenDelay: 2,'), 'TS snippet should match playground widenDelay=2');
  assert.ok(
    ts.includes('widenThresholds: [0, 8, 64, "9007199254740993"]'),
    'TS snippet missing parsed Int64-safe widenThresholds',
  );
  assert.ok(ts.includes('engine.loadProgram(DSL)'), 'TS snippet missing loadProgram');
  assert.ok(ts.includes('engine.query("DenyReason")'), 'TS snippet missing query(activeRel)');
  assert.ok(ts.includes('engine.explainPlan().relations'), 'TS snippet must use engine.explainPlan().relations');
  assert.ok(!ts.includes('engine.schemas('), 'TS snippet must not call nonexistent engine.schemas()');
  assert.ok(ts.includes('engine.explain("DenyReason", key)'), 'TS snippet missing explain call');
  assert.ok(ts.includes('\\`backtick\\`') && ts.includes('\\${interp}'), 'TS snippet failed to escape template literal');
  // Cross-check every `engine.<method>(` in generated TS exists on bindings/js/src/engine.ts
  const engineTs = fs.readFileSync(path.join(REPO_ROOT, 'bindings', 'js', 'src', 'engine.ts'), 'utf8');
  for (const m of ts.matchAll(/\bengine\.([a-zA-Z0-9_]+)\s*\(/g)) {
    const methodName = m[1];
    assert.ok(
      new RegExp(`^\\s+(?:async\\s+)?${methodName}\\s*(?:<[^\\n]+>)?\\s*\\(`, 'm').test(engineTs),
      `Generated TS calls nonexistent Engine.${methodName}()`,
    );
  }

  // 3. Standalone SVG Proof DAG export (Audit VulnImpact + Playground SSA + XML 1.0 control char stripping + zh)
  const npmExp = JSON.parse(jsOutputs.get('audit:npm:explain_vuln'));
  const ssaExp = JSON.parse(jsOutputs.get('preset:ssa:explain'));
  for (const [tag, expObj, lang] of [
    ['audit-vuln', npmExp, 'en'],
    ['pg-ssa', ssaExp, 'zh'],
  ]) {
    const svg = exportMod.buildStandaloneProofDagSvg(expObj.dag, {
      lang,
      title: `Proof <${tag}> & "check"\u0000\u0007`,
    });
    assert.ok(svg.startsWith('<?xml version="1.0" encoding="UTF-8"?>'), `[${tag}] SVG missing XML header`);
    assert.ok(svg.includes('<svg xmlns="http://www.w3.org/2000/svg"'), `[${tag}] SVG missing xmlns`);
    assert.ok(svg.includes('<style>') && svg.includes('<defs>'), `[${tag}] SVG missing inline style/defs`);
    assert.ok(svg.includes('&lt;') && svg.includes('&amp;'), `[${tag}] SVG did not XML-escape title`);
    assert.ok(!/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/.test(svg), `[${tag}] SVG leaked XML 1.0 illegal control char`);
    if (lang === 'zh') {
      assert.ok(svg.includes('个节点'), '[zh] SVG footer must localize node count');
    }
    assert.ok(svg.trim().endsWith('</svg>'), `[${tag}] SVG missing closing </svg>`);
    for (const nid of Object.keys(expObj.dag.nodes)) {
      assert.ok(svg.includes(`data-node-id="${nid}"`), `[${tag}] SVG missing node ${nid}`);
    }
  }

  // 4. Schema-valid SARIF 2.1.0 export (Audit + CycloneDX + Playground + RFC 3986 URI encoding)
  const RFC3986_URI_REF_RE = /^[A-Za-z0-9\-._~:/?#[\]@!$&'()*+,;=%]+$/;
  const validateSarif = (sarif, minResults, label) => {
    assert.strictEqual(sarif.version, '2.1.0', `[${label}] SARIF version must be 2.1.0`);
    assert.ok(String(sarif.$schema).includes('sarif-2.1.0'), `[${label}] SARIF missing 2.1.0 $schema`);
    assert.ok(Array.isArray(sarif.runs) && sarif.runs.length === 1, `[${label}] SARIF requires 1 run`);
    const run = sarif.runs[0];
    assert.strictEqual(run.tool.driver.name, 'latticelog');
    assert.ok(Array.isArray(run.tool.driver.rules) && run.tool.driver.rules.length > 0);
    assert.ok(Array.isArray(run.results) && run.results.length >= minResults, `[${label}] too few SARIF results`);
    const validLevels = new Set(['error', 'warning', 'note', 'none']);
    for (const r of run.results) {
      assert.ok(validLevels.has(r.level), `[${label}] invalid SARIF level: ${r.level}`);
      assert.strictEqual(run.tool.driver.rules[r.ruleIndex]?.id, r.ruleId, `[${label}] ruleIndex mismatch`);
      assert.ok(r.message && typeof r.message.text === 'string' && r.message.text.length > 0);
      const uri = r.locations?.[0]?.physicalLocation?.artifactLocation?.uri;
      assert.ok(
        typeof uri === 'string' && uri.length > 0 && RFC3986_URI_REF_RE.test(uri),
        `[${label}] invalid RFC 3986 SARIF artifactLocation.uri: ${JSON.stringify(uri)}`,
      );
    }
  };
  const npmAudit = JSON.parse(jsOutputs.get('audit:npm'));
  validateSarif(
    exportMod.buildSarifReport({
      mode: 'audit',
      auditData: npmAudit,
      sourceName: 'package-lock.json',
      engineVersion: EXPECTED_VERSION,
    }),
    npmAudit.vuln_impacts.length + npmAudit.license_conflicts.length,
    'sarif-audit-npm',
  );
  const cdxAudit = JSON.parse(jsOutputs.get('audit:cdx'));
  const cdxSarif = exportMod.buildSarifReport({
    mode: 'audit',
    auditData: cdxAudit,
    sourceName: 'my dir/payment-api (CDX 1.5).json',
    engineVersion: EXPECTED_VERSION,
  });
  validateSarif(cdxSarif, cdxAudit.vuln_impacts.length + cdxAudit.license_conflicts.length, 'sarif-audit-cdx');
  assert.strictEqual(
    cdxSarif.runs[0].results[0].locations[0].physicalLocation.artifactLocation.uri,
    'my%20dir/payment-api%20(CDX%201.5).json',
  );
  const guardPg = JSON.parse(jsOutputs.get('preset:guard:run'));
  const guardSarif = exportMod.buildSarifReport({
    mode: 'playground',
    pgData: guardPg,
    activeRel: 'DenyReason',
    sourceName: 'custom policy.dl',
    engineVersion: EXPECTED_VERSION,
  });
  validateSarif(guardSarif, 2, 'sarif-pg-guard');
  assert.strictEqual(
    guardSarif.runs[0].results[0].locations[0].physicalLocation.artifactLocation.uri,
    'custom%20policy.dl',
  );

  // 5. WorkerRuntimeClient lifecycle: init, call, failed switch, timeout, double cancel & stale worker error isolation
  let spawnCount = 0;
  let terminateCount = 0;
  let busyTransitions = [];
  const spawnedWorkers = [];
  const createMockWorker = () => {
    spawnCount += 1;
    const listeners = { message: [], error: [] };
    let terminated = false;
    const w = {
      addEventListener(type, fn) {
        listeners[type].push(fn);
      },
      removeEventListener(type, fn) {
        listeners[type] = listeners[type].filter((f) => f !== fn);
      },
      emitError(message) {
        for (const fn of [...listeners.error]) fn({ message });
      },
      terminate() {
        terminated = true;
        terminateCount += 1;
      },
      postMessage(msg) {
        if (terminated) return;
        const emit = (data) => {
          if (terminated) return;
          for (const fn of [...listeners.message]) fn({ data });
        };
        if (msg.type === 'init' && msg.preferred === 'wasm-gc') {
          setTimeout(
            () =>
              emit({
                id: msg.id,
                ok: false,
                error: { $datalogError: true, name: 'DatalogError', code: 'E_WASM', kind: 'WasmUnsupported', message: 'No wasm-gc' },
              }),
            5,
          );
        } else if (msg.type === 'init') {
          setTimeout(() => emit({ id: msg.id, ok: true, backend: 'js-esm', version: EXPECTED_VERSION }), 5);
        } else if (msg.type === 'call' && msg.method === 'hang') {
          // Intentionally never replies to test timeout / cancel
        } else if (msg.type === 'call') {
          setTimeout(() => emit({ id: msg.id, ok: true, result: '{"ok":true}', elapsedMs: 1.2, backend: 'js-esm' }), 5);
        }
      },
    };
    spawnedWorkers.push(w);
    return w;
  };

  const client = runtimeMod.createWorkerRuntime({
    preferred: 'js-esm',
    timeoutMs: 80,
    workerFactory: createMockWorker,
    onBusyChange: (b) => busyTransitions.push(b),
  });
  const initInfo = await client.init('js-esm');
  assert.strictEqual(initInfo.usingWorker, true);
  assert.strictEqual(initInfo.backend, 'js-esm');

  // Failed backend switch to unsupported wasm-gc must NOT overwrite preferred='js-esm'
  await assert.rejects(() => client.init('wasm-gc'), (err) => err.code === 'E_WASM');
  assert.strictEqual(client.preferred, 'js-esm', 'failed backend switch must preserve previous preferred');
  assert.strictEqual(client.usingWorker, true);

  const okCall = await client.call('engine_version', []);
  assert.strictEqual(okCall.result, '{"ok":true}');

  // Timeout terminates worker with structured DatalogError ($datalogError + kind + code=E_TIMEOUT)
  await assert.rejects(
    () => client.call('hang', [], { timeoutMs: 30 }),
    (err) =>
      err instanceof runtimeMod.WorkerDatalogError &&
      err.code === 'E_TIMEOUT' &&
      err.toJSON().$datalogError === true &&
      err.toJSON().kind === 'Timeout',
  );
  assert.strictEqual(terminateCount, 1, 'timeout must terminate runaway worker');

  // Next call cleanly respawns worker using preserved preferred='js-esm'
  const afterTimeout = await client.call('engine_version', []);
  assert.strictEqual(afterTimeout.result, '{"ok":true}');
  assert.strictEqual(spawnCount, 2, 'worker must respawn after timeout');

  // Stale error from terminated worker #1 must NOT kill active worker #2
  spawnedWorkers[0].emitError('stale crash');
  assert.strictEqual(terminateCount, 1, 'stale worker error must be ignored');

  // Overlapping double cancel must keep usingWorker=true and respawn cleanly
  const hangingPromise = client.call('hang', [], { timeoutMs: 5000 });
  const c1 = client.cancel('Stop 1');
  const c2 = client.cancel('Stop 2');
  await assert.rejects(
    () => hangingPromise,
    (err) => err instanceof runtimeMod.WorkerDatalogError && err.code === 'E_CANCELLED',
  );
  await Promise.all([c1, c2]);
  assert.strictEqual(client.usingWorker, true, 'double cancel must not drop worker isolation');
  const afterCancel = await client.call('engine_version', []);
  assert.strictEqual(afterCancel.result, '{"ok":true}');
  assert.ok(busyTransitions.includes(true) && busyTransitions[busyTransitions.length - 1] === false);
  client.dispose();

  console.log('[smoke] Playground UX features (#code=, TS snippet, SVG DAG, SARIF 2.1.0, Worker lifecycle) PASSED.');
}

async function runSmoke(requireWasm) {
  const samples = await import(pathToFileURL(path.join(WEB_DIR, 'samples.js')).href);
  const npm520Json = fs.readFileSync(path.join(WEB_DIR, 'samples', 'npm-lock-520pkgs.json'), 'utf8');

  console.log('[smoke] Loading minified JS ESM module...');
  const jsMod = await import(pathToFileURL(DIST_JS).href);
  const jsApi = wrapJsModule(jsMod);
  const jsOutputs = runSuiteOnBackend(jsApi, samples, npm520Json, 'js-esm');
  console.log(`[smoke] JS ESM PASSED (${jsOutputs.size} checks verified).`);

  await runFeatureSmoke(jsOutputs, samples);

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
