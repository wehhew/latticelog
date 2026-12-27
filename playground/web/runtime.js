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

const WORKER_URL = new URL('./worker.js', import.meta.url);

function defaultKindForCode(code) {
  if (code === 'E_TIMEOUT') return 'Timeout';
  if (code === 'E_CANCELLED') return 'Cancelled';
  if (code === 'E_RPC') return 'RpcError';
  if (code === 'E_WORKER_CRASH') return 'WorkerCrash';
  return 'WorkerError';
}

export class WorkerDatalogError extends Error {
  constructor({
    code = 'E_WORKER',
    kind = null,
    message = 'Worker evaluation failed',
    diagnostic = null,
    hint = null,
    span = null,
    source = null,
  } = {}) {
    super(message);
    this.name = 'DatalogError';
    this.code = String(code);
    this.kind = kind ? String(kind) : defaultKindForCode(this.code);
    this.diagnostic = diagnostic ? String(diagnostic) : `error[${this.code}]: ${this.message}`;
    if (hint) this.hint = String(hint);
    if (span && typeof span === 'object') this.span = span;
    if (typeof source === 'string') this.source = source;
  }

  toJSON() {
    const out = {
      $datalogError: true,
      name: 'DatalogError',
      code: this.code,
      kind: this.kind,
      message: this.message,
      diagnostic: this.diagnostic,
    };
    if (this.hint) out.hint = this.hint;
    if (this.span) out.span = this.span;
    if (typeof this.source === 'string') out.source = this.source;
    return out;
  }

  static fromJSON(obj) {
    if (obj instanceof WorkerDatalogError) return obj;
    if (obj && typeof obj === 'object') {
      return new WorkerDatalogError({
        code: obj.code || 'E_WORKER',
        kind: obj.kind || null,
        message: obj.message || String(obj),
        diagnostic: obj.diagnostic || null,
        hint: obj.hint || null,
        span: obj.span || null,
        source: typeof obj.source === 'string' ? obj.source : null,
      });
    }
    return new WorkerDatalogError({ message: String(obj ?? 'Unknown error') });
  }
}

export class WorkerRuntimeClient {
  constructor({
    preferred = 'auto',
    timeoutMs = 10000,
    workerFactory = null,
    onBusyChange = null,
  } = {}) {
    this.preferred = preferred;
    this.timeoutMs = Number.isFinite(Number(timeoutMs)) ? Math.max(0, Number(timeoutMs)) : 10000;
    this._customWorkerFactory = typeof workerFactory === 'function';
    this.workerFactory = this._customWorkerFactory
      ? workerFactory
      : () => new Worker(WORKER_URL, { type: 'module' });
    this.onBusyChange = typeof onBusyChange === 'function' ? onBusyChange : null;

    this.worker = null;
    this._workerListeners = null;
    this._workerEverReady = false;
    this.fallbackRt = null;
    this.usingWorker = false;
    this.backend = null;
    this.version = null;
    this.generation = 0;
    this._nextId = 1;
    this._pending = new Map();
    this._busy = false;
    this._initPromise = null;
    this._initSeq = 0;
  }

  _syncBusy() {
    const busy = this._pending.size > 0;
    if (busy !== this._busy) {
      this._busy = busy;
      if (this.onBusyChange) this.onBusyChange(busy);
    }
  }

  setTimeoutMs(ms) {
    const n = Number(ms);
    this.timeoutMs = Number.isFinite(n) && n >= 0 ? n : 10000;
  }

  isBusy() {
    return this._pending.size > 0;
  }

  _spawnWorker() {
    if (this.worker) return this.worker;
    const w = this.workerFactory();
    const onMessage = (ev) => {
      if (this.worker !== w) return;
      const msg = ev?.data;
      if (!msg || typeof msg !== 'object') return;
      const entry = this._pending.get(msg.id);
      if (!entry) return;
      this._pending.delete(msg.id);
      if (entry.timer !== null) clearTimeout(entry.timer);
      this._syncBusy();
      if (msg.ok) {
        entry.resolve(msg);
      } else {
        const err = WorkerDatalogError.fromJSON(msg.error);
        err._fromWorkerRpc = true;
        entry.reject(err);
      }
    };
    const onError = (ev) => {
      if (this.worker !== w) return;
      const errMsg = ev?.message || 'Worker crashed unexpectedly';
      this._resetWorker(
        new WorkerDatalogError({
          code: 'E_WORKER_CRASH',
          kind: 'WorkerCrash',
          message: errMsg,
          diagnostic: `error[E_WORKER_CRASH]: ${errMsg}`,
        }),
      );
    };
    if (typeof w.addEventListener === 'function') {
      w.addEventListener('message', onMessage);
      w.addEventListener('error', onError);
    } else {
      w.onmessage = onMessage;
      w.onerror = onError;
    }
    this.worker = w;
    this._workerListeners = { onMessage, onError };
    this.usingWorker = true;
    return w;
  }

  _resetWorker(reasonErr) {
    const oldWorker = this.worker;
    const oldListeners = this._workerListeners;
    this.worker = null;
    this._workerListeners = null;
    this._initPromise = null;
    this.generation += 1;
    if (oldWorker) {
      if (oldListeners && typeof oldWorker.removeEventListener === 'function') {
        try {
          oldWorker.removeEventListener('message', oldListeners.onMessage);
          oldWorker.removeEventListener('error', oldListeners.onError);
        } catch {
          // Ignore listener detach errors
        }
      } else {
        oldWorker.onmessage = null;
        oldWorker.onerror = null;
      }
      if (typeof oldWorker.terminate === 'function') {
        try {
          oldWorker.terminate();
        } catch {
          // Ignore terminate errors
        }
      }
    }
    const entries = Array.from(this._pending.values());
    this._pending.clear();
    for (const entry of entries) {
      if (entry.timer !== null) clearTimeout(entry.timer);
      entry.reject(reasonErr);
    }
    this._syncBusy();
  }

  _postRpc(payload, timeoutMs) {
    const w = this._spawnWorker();
    const id = this._nextId++;
    return new Promise((resolve, reject) => {
      let timer = null;
      if (timeoutMs > 0) {
        timer = setTimeout(() => {
          this._resetWorker(
            new WorkerDatalogError({
              code: 'E_TIMEOUT',
              kind: 'Timeout',
              message: `Evaluation timed out after ${timeoutMs} ms; worker terminated and reset.`,
              diagnostic: `error[E_TIMEOUT]: Evaluation exceeded ${timeoutMs} ms timeout.\nhelp: Simplify the rule, raise the timeout, or add a bound.`,
            }),
          );
        }, timeoutMs);
      }
      this._pending.set(id, { resolve, reject, timer });
      this._syncBusy();
      try {
        w.postMessage({ ...payload, id });
      } catch (err) {
        this._pending.delete(id);
        if (timer !== null) clearTimeout(timer);
        this._syncBusy();
        reject(WorkerDatalogError.fromJSON(err));
      }
    });
  }

  async init(preferred = this.preferred) {
    const seq = ++this._initSeq;
    const canTryWorker = this._customWorkerFactory || typeof Worker === 'function';
    if (canTryWorker) {
      let p = null;
      try {
        p = this._postRpc({ type: 'init', preferred }, Math.max(this.timeoutMs, 15000));
        this._initPromise = p;
        const res = await p;
        if (seq === this._initSeq) {
          this.preferred = preferred;
          this.backend = res.backend;
          this.version = res.version;
          this._workerEverReady = true;
          this.usingWorker = true;
        }
        return { backend: res.backend, version: res.version, usingWorker: true };
      } catch (err) {
        // Never downgrade to main thread on clean RPC errors, cancel/timeout, or once a Worker has booted.
        if (
          (err && err._fromWorkerRpc) ||
          err?.code === 'E_CANCELLED' ||
          err?.code === 'E_TIMEOUT' ||
          this._workerEverReady ||
          this._customWorkerFactory
        ) {
          throw err;
        }
        if (this.worker) {
          this._resetWorker(err);
        }
        console.info('[latticelog] Module Worker unavailable, falling back to direct runtime:', err?.message);
      } finally {
        if (this._initPromise === p) this._initPromise = null;
      }
    }
    this.usingWorker = false;
    const rt = await loadRuntime(preferred);
    if (seq === this._initSeq) {
      this.preferred = preferred;
      this.fallbackRt = rt;
      this.backend = rt.backend;
      this.version = rt.version;
    }
    return { backend: rt.backend, version: rt.version, usingWorker: false };
  }

  async call(method, args = [], { timeoutMs } = {}) {
    const effTimeout = timeoutMs !== undefined ? Math.max(0, Number(timeoutMs) || 0) : this.timeoutMs;
    if (this.usingWorker) {
      if (this._initPromise) {
        await this._initPromise;
      } else if (!this.worker) {
        await this.init(this.preferred);
      }
      // Re-check usingWorker after awaiting init in case initial boot fell back to direct runtime.
      if (this.usingWorker) {
        const res = await this._postRpc({ type: 'call', method, args }, effTimeout);
        if (res.backend) this.backend = res.backend;
        return { result: res.result, elapsedMs: res.elapsedMs ?? 0, backend: this.backend };
      }
    }
    if (!this.fallbackRt) {
      this.fallbackRt = await loadRuntime(this.preferred);
      this.backend = this.fallbackRt.backend;
      this.version = this.fallbackRt.version;
    }
    const t0 = performance.now();
    const result = this.fallbackRt.api[method](...args);
    const elapsedMs = performance.now() - t0;
    return { result, elapsedMs, backend: this.backend };
  }

  async cancel(reason = 'Evaluation cancelled by user.') {
    if (!this.usingWorker) return;
    this._resetWorker(
      new WorkerDatalogError({
        code: 'E_CANCELLED',
        kind: 'Cancelled',
        message: reason,
        diagnostic: `error[E_CANCELLED]: ${reason}`,
      }),
    );
    // Cleanly respawn fresh worker so next run is instant while preserving usingWorker=true.
    try {
      await this.init(this.preferred);
    } catch {
      // Next call() will retry init inside the worker
    }
  }

  dispose() {
    if (this.worker) {
      this._resetWorker(
        new WorkerDatalogError({
          code: 'E_CANCELLED',
          kind: 'Cancelled',
          message: 'Worker client disposed.',
        }),
      );
    }
  }
}

export function createWorkerRuntime(options = {}) {
  return new WorkerRuntimeClient(options);
}

