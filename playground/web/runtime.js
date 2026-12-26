// Zero-dependency MoonBit browser runtime loader for wehhew/latticelog v0.2.2.
// Prefers Wasm-GC (`use-js-builtin-string`, ~453.5 KB raw / ~181.9 KB gzip-9)
// with automatic zero-download feature probe fallback to minified ES Module JS
// (`--target js --release` + esbuild@0.28.2, ~566.4 KB raw / ~151.7 KB gzip-9).

const WASM_URL = new URL('./dist/latticelog_playground.wasm', import.meta.url);
const JS_ESM_URL = new URL('./dist/latticelog_playground.js', import.meta.url);

// Minimal 53-byte Wasm-GC probe exercising:
//   1. Wasm-GC struct type (`0x5f 0x00`)
//   2. `builtins: ['js-string']` (`wasm:js-string` `.length`)
//   3. `importedStringConstants: '_'` (`global (ref extern)`)
// Runtimes lacking these features (e.g. Safari or Node < 24) fail in-memory
// before any `.wasm` network download occurs.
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

const COMPILE_OPTS = {
  builtins: ['js-string'],
  importedStringConstants: '_',
};

let wasmJsStringSupported = null;

const cache = {
  'wasm-gc': null,
  'js-esm': null,
};

export async function supportsWasmGcJsString() {
  if (wasmJsStringSupported !== null) return wasmJsStringSupported;
  if (typeof WebAssembly !== 'object' || typeof WebAssembly.instantiate !== 'function') {
    wasmJsStringSupported = false;
    return false;
  }
  try {
    await WebAssembly.instantiate(WASM_JS_STRING_PROBE, {}, COMPILE_OPTS);
    wasmJsStringSupported = true;
  } catch {
    wasmJsStringSupported = false;
  }
  return wasmJsStringSupported;
}

async function initWasmGc() {
  if (cache['wasm-gc']) return cache['wasm-gc'];
  if (!(await supportsWasmGcJsString())) {
    throw new Error('Wasm-GC js-string builtins unavailable in this runtime');
  }
  const resp = await fetch(WASM_URL);
  if (!resp.ok) {
    throw new Error(`Failed to fetch Wasm-GC binary: HTTP ${resp.status}`);
  }
  const bytes = await resp.arrayBuffer();
  const { instance } = await WebAssembly.instantiate(bytes, {}, COMPILE_OPTS);
  const exp = instance.exports;
  if (typeof exp.engine_version !== 'function') {
    throw new Error('Wasm-GC module missing expected exports');
  }
  const api = {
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
  cache['wasm-gc'] = { backend: 'wasm-gc', version: api.engine_version(), api };
  return cache['wasm-gc'];
}

async function initJsEsm() {
  if (cache['js-esm']) return cache['js-esm'];
  const mod = await import(JS_ESM_URL.href);
  const api = {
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
  cache['js-esm'] = { backend: 'js-esm', version: api.engine_version(), api };
  return cache['js-esm'];
}

export async function loadRuntime(preferred = 'auto') {
  if (preferred === 'js-esm') {
    return await initJsEsm();
  }
  if (preferred === 'wasm-gc') {
    return await initWasmGc();
  }
  try {
    return await initWasmGc();
  } catch (err) {
    console.info('[latticelog] Wasm-GC js-string builtins unavailable, falling back to JS ESM:', err.message);
    return await initJsEsm();
  }
}
