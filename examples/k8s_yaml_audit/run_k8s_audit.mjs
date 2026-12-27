#!/usr/bin/env node
/**
 * Zero-Python offline Kubernetes YAML RBAC auditor runner.
 *
 * Uses the compiled pure-MoonBit `wehhew/latticelog_k8s_yaml_audit` module
 * (`yuxuan-fan/moonmark@0.36.3` YAML 1.2 + `wehhew/latticelog@0.2.2` Datalog).
 *
 * Usage:
 *   node run_k8s_audit.mjs [path/to/manifest.yaml] [--namespace <ns>] [--exempt <ns>/<sa>] [--backend wasm-gc|js] [--json]
 */
import fs from 'node:fs';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';

const EXAMPLE_DIR = path.dirname(fileURLToPath(import.meta.url));
const WASM_CANDIDATES = [
  path.join(EXAMPLE_DIR, '_build', 'wasm-gc', 'release', 'build', 'wehhew', 'latticelog_k8s_yaml_audit', 'latticelog_k8s_yaml_audit.wasm'),
  path.join(EXAMPLE_DIR, '_build', 'wasm-gc', 'release', 'build', 'latticelog_k8s_yaml_audit.wasm'),
  path.join(EXAMPLE_DIR, '_build', 'wasm-gc', 'debug', 'build', 'wehhew', 'latticelog_k8s_yaml_audit', 'latticelog_k8s_yaml_audit.wasm'),
  path.join(EXAMPLE_DIR, '_build', 'wasm-gc', 'debug', 'build', 'latticelog_k8s_yaml_audit.wasm'),
];
const JS_CANDIDATES = [
  path.join(EXAMPLE_DIR, '_build', 'js', 'release', 'build', 'wehhew', 'latticelog_k8s_yaml_audit', 'latticelog_k8s_yaml_audit.js'),
  path.join(EXAMPLE_DIR, '_build', 'js', 'release', 'build', 'latticelog_k8s_yaml_audit.js'),
  path.join(EXAMPLE_DIR, '_build', 'js', 'debug', 'build', 'wehhew', 'latticelog_k8s_yaml_audit', 'latticelog_k8s_yaml_audit.js'),
  path.join(EXAMPLE_DIR, '_build', 'js', 'debug', 'build', 'latticelog_k8s_yaml_audit.js'),
];
const WASM_COMPILE_OPTS = { builtins: ['js-string'], importedStringConstants: '_' };

function firstExisting(paths) {
  for (const p of paths) {
    if (fs.existsSync(p)) return p;
  }
  return null;
}

function parseArgs(argv) {
  let manifestPath = path.join(EXAMPLE_DIR, 'sample_rbac.yaml');
  let defaultNs = '';
  let exemptNs = '';
  let exemptSa = '';
  let backend = 'auto';
  let jsonOut = false;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--json') {
      jsonOut = true;
    } else if (arg === '--backend') {
      backend = argv[++i] ?? 'auto';
    } else if (arg === '--namespace' || arg === '-n') {
      defaultNs = argv[++i] ?? '';
    } else if (arg === '--exempt') {
      const spec = argv[++i] ?? '';
      const slash = spec.indexOf('/');
      if (slash >= 0) {
        exemptNs = spec.slice(0, slash);
        exemptSa = spec.slice(slash + 1);
      } else {
        exemptSa = spec;
      }
    } else if (!arg.startsWith('-')) {
      manifestPath = path.resolve(arg);
    }
  }
  return { manifestPath, defaultNs, exemptNs, exemptSa, backend, jsonOut };
}

function formatSubject(kind, ns, name, bindingKind) {
  if (ns) return `${ns}/${name}`;
  if (kind === 'Group') return `<cluster>/${name}`;
  if (bindingKind === 'RoleBinding') return `<default-ns>/${name}`;
  return `<unspecified-ns>/${name}`;
}

async function loadBackend(preferred) {
  const wasmFile = firstExisting(WASM_CANDIDATES);
  const jsFile = firstExisting(JS_CANDIDATES);

  if (preferred === 'wasm-gc' || (preferred === 'auto' && wasmFile)) {
    if (!wasmFile) {
      throw new Error('Wasm-GC artifact not found. Run: moon build --target wasm-gc --release --strip');
    }
    try {
      const bytes = fs.readFileSync(wasmFile);
      const { instance } = await WebAssembly.instantiate(bytes, {}, WASM_COMPILE_OPTS);
      return { name: 'wasm-gc', file: wasmFile, api: instance.exports };
    } catch (err) {
      if (preferred === 'wasm-gc' || !jsFile) {
        throw err;
      }
    }
  }

  if (jsFile) {
    const api = await import(pathToFileURL(jsFile).href);
    return { name: 'js', file: jsFile, api };
  }

  throw new Error(
    'No compiled artifact found. Build first inside examples/k8s_yaml_audit:\n' +
    '  moon build --target wasm-gc --release --strip\n' +
    '  moon build --target js --release'
  );
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const rawYaml = fs.readFileSync(opts.manifestPath, 'utf8');
  const runtime = await loadBackend(opts.backend);

  const t0 = performance.now();
  const rawResult =
    typeof runtime.api.audit_k8s_yaml_in_namespace === 'function'
      ? runtime.api.audit_k8s_yaml_in_namespace(rawYaml, opts.defaultNs, opts.exemptNs, opts.exemptSa)
      : runtime.api.audit_k8s_yaml(rawYaml, opts.exemptNs, opts.exemptSa);
  const elapsedMs = performance.now() - t0;

  const res = JSON.parse(rawResult);
  if (opts.jsonOut) {
    process.stdout.write(rawResult + '\n');
    if (!res.ok) process.exit(1);
    return;
  }

  if (!res.ok) {
    console.error(`[FAIL] stage=${res.stage} error=${res.error}`);
    process.exit(1);
  }

  console.log(`Backend       : ${runtime.name} (${path.relative(EXAMPLE_DIR, runtime.file)})`);
  console.log(`Manifest      : ${opts.manifestPath} (${Buffer.byteLength(rawYaml, 'utf8').toLocaleString('en-US')} B, ${res.doc_count} docs)`);
  if (opts.defaultNs) {
    console.log(`Default NS    : ${opts.defaultNs}`);
  }
  console.log(`Elapsed       : ${elapsedMs.toFixed(2)} ms`);
  console.log(`Facts / Proof : ${res.shredded_rows} shredded rows, ${res.total_facts} facts, ${res.proof_nodes} proof nodes (${res.explained_ok}/${res.explained_total} explained)`);
  if (opts.exemptSa) {
    console.log(`What-If fork(): exempt ${opts.exemptNs}/${opts.exemptSa} -> ${res.what_if_before} => ${res.what_if_after} findings (parent_unchanged=${res.parent_unchanged})`);
  }

  let hasUnspecifiedSaNs = false;
  console.log(`\nSubject Max Risk (${res.subject_max_risk.length}):`);
  for (const s of res.subject_max_risk) {
    if (!s.subj_ns && s.subj_kind === 'ServiceAccount') hasUnspecifiedSaNs = true;
    const label = formatSubject(s.subj_kind, s.subj_ns, s.subj_name, '');
    console.log(`  - ${s.subj_kind} ${label}: max_sev=${s.max_sev}`);
  }

  console.log(`\nHigh-Risk Bindings (${res.high_risk_bindings.length}):`);
  for (const b of res.high_risk_bindings) {
    const label = formatSubject(b.subj_kind, b.subj_ns, b.subj_name, b.b_kind);
    console.log(`  - [${b.risk_type}] ${b.subj_kind} ${label} via ${b.b_kind}/${b.b_name} -> ${b.role_kind}/${b.role_name} (${b.resource}:${b.verb})`);
  }

  if (hasUnspecifiedSaNs && !opts.defaultNs) {
    console.log(`\nNote: some namespaced Role/RoleBinding manifests omitted metadata.namespace; pass --namespace <ns> (matching kubectl apply -n <ns>) to assign their namespace.`);
  }

  if (res.sample_proof && res.sample_proof.nodes) {
    const nodeCount = Array.isArray(res.sample_proof.nodes)
      ? res.sample_proof.nodes.length
      : Object.keys(res.sample_proof.nodes).length;
    console.log(`\nSample explain() Proof DAG: root=#${res.sample_proof.root} (${nodeCount} nodes)`);
  }
}

main().catch((err) => {
  console.error(err instanceof Error ? err.message : String(err));
  process.exit(1);
});
