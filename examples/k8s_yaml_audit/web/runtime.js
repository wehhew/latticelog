// Zero-dependency MoonBit browser runtime loader for the offline
// Kubernetes YAML RBAC Auditor (yuxuan-fan/moonmark + wehhew/latticelog).
// Prefers Wasm-GC (`use-js-builtin-string`) with automatic zero-download
// 53-byte feature-probe fallback to minified ES Module JS.

const WASM_URL = new URL('./dist/latticelog_k8s_yaml_audit.wasm', import.meta.url);
const JS_ESM_URL = new URL('./dist/latticelog_k8s_yaml_audit.js', import.meta.url);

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
  if (typeof exp.k8s_load !== 'function') {
    throw new Error('Wasm-GC module missing expected k8s_load export');
  }
  const api = {
    engine_version: () => exp.engine_version(),
    k8s_rules_dsl: () => exp.k8s_rules_dsl(),
    k8s_load: (rawYaml, defaultNs) => exp.k8s_load(String(rawYaml ?? ''), String(defaultNs ?? '')),
    k8s_toggle_exempt: (ns, sa, exempt) => exp.k8s_toggle_exempt(String(ns ?? ''), String(sa ?? ''), Number(exempt) | 0),
    k8s_explain: (rel, keyJson) => exp.k8s_explain(String(rel ?? ''), String(keyJson ?? '')),
  };
  cache['wasm-gc'] = { backend: 'wasm-gc', version: api.engine_version(), api };
  return cache['wasm-gc'];
}

async function initJsEsm() {
  if (cache['js-esm']) return cache['js-esm'];
  const mod = await import(JS_ESM_URL.href);
  if (typeof mod.k8s_load !== 'function') {
    throw new Error('JS ESM module missing expected k8s_load export');
  }
  const api = {
    engine_version: () => mod.engine_version(),
    k8s_rules_dsl: () => mod.k8s_rules_dsl(),
    k8s_load: (rawYaml, defaultNs) => mod.k8s_load(String(rawYaml ?? ''), String(defaultNs ?? '')),
    k8s_toggle_exempt: (ns, sa, exempt) => mod.k8s_toggle_exempt(String(ns ?? ''), String(sa ?? ''), Number(exempt) | 0),
    k8s_explain: (rel, keyJson) => mod.k8s_explain(String(rel ?? ''), String(keyJson ?? '')),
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
    console.info('[latticelog × moonmark] Wasm-GC js-string builtins unavailable, falling back to JS ESM:', err.message);
    return await initJsEsm();
  }
}
