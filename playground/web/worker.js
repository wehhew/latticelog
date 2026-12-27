// Dedicated Web Worker isolating MoonBit Wasm-GC / JS ESM evaluations from the
// browser main thread, with structured `DatalogError` serialization aligned with
// `@latticelog/core` (`$datalogError: true` + `kind`).

import { loadRuntime } from './runtime.js';

const ALLOWED_METHODS = new Set([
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
]);

let activeRuntime = null;
let activePreferred = 'auto';
let initSeq = 0;

export function serializeWorkerError(err, fallbackCode = 'E_WORKER', fallbackKind = 'WorkerError') {
  if (err && typeof err === 'object') {
    const code = typeof err.code === 'string' && err.code ? err.code : fallbackCode;
    const kind = typeof err.kind === 'string' && err.kind ? err.kind : fallbackKind;
    const message = typeof err.message === 'string' && err.message ? err.message : String(err);
    const diagnostic =
      typeof err.diagnostic === 'string' && err.diagnostic
        ? err.diagnostic
        : `error[${code}]: ${message}`;
    const out = {
      $datalogError: true,
      name: 'DatalogError',
      code,
      kind,
      message,
      diagnostic,
    };
    if (typeof err.hint === 'string' && err.hint.length > 0) {
      out.hint = err.hint;
    }
    if (err.span && typeof err.span === 'object') {
      out.span = err.span;
    }
    if (typeof err.source === 'string') {
      out.source = err.source;
    }
    return out;
  }
  const msg = String(err ?? 'Unknown worker error');
  return {
    $datalogError: true,
    name: 'DatalogError',
    code: fallbackCode,
    kind: fallbackKind,
    message: msg,
    diagnostic: `error[${fallbackCode}]: ${msg}`,
  };
}

if (typeof self !== 'undefined' && typeof self.addEventListener === 'function') {
  self.addEventListener('message', async (event) => {
    const msg = event?.data;
    if (!msg || typeof msg !== 'object') return;
    const { id, type } = msg;

    try {
      if (type === 'init') {
        const preferred = msg.preferred === 'wasm-gc' || msg.preferred === 'js-esm' ? msg.preferred : 'auto';
        const seq = ++initSeq;
        const rt = await loadRuntime(preferred);
        // Only commit if this init succeeded AND wasn't superseded by a newer init request.
        if (seq === initSeq) {
          activePreferred = preferred;
          activeRuntime = rt;
        }
        self.postMessage({
          id,
          ok: true,
          backend: rt.backend,
          version: rt.version,
        });
        return;
      }

      if (type === 'call') {
        const { method, args } = msg;
        if (!ALLOWED_METHODS.has(method)) {
          throw serializeWorkerError(
            { code: 'E_RPC', kind: 'RpcError', message: `Unsupported worker method: ${String(method)}` },
            'E_RPC',
            'RpcError',
          );
        }
        if (!activeRuntime) {
          const seq = ++initSeq;
          const rt = await loadRuntime(activePreferred);
          if (seq === initSeq) {
            activeRuntime = rt;
          }
        }
        const fn = activeRuntime.api[method];
        const t0 = performance.now();
        const result = fn(...(Array.isArray(args) ? args : []));
        const elapsedMs = performance.now() - t0;
        self.postMessage({
          id,
          ok: true,
          result,
          elapsedMs,
          backend: activeRuntime.backend,
        });
        return;
      }

      throw serializeWorkerError(
        { code: 'E_RPC', kind: 'RpcError', message: `Unknown worker message type: ${String(type)}` },
        'E_RPC',
        'RpcError',
      );
    } catch (err) {
      self.postMessage({
        id,
        ok: false,
        error: serializeWorkerError(err),
      });
    }
  });
}
