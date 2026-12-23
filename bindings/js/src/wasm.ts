import { CoreLatticeEngine, validateProgramWithRuntime } from './engine.js';
import {
  LatticeError,
  type EngineConfig,
  type FfiRuntime,
  type PlanSummary,
} from './types.js';

// Minimal 53-byte Wasm-GC module verifying struct + wasm:js-string + importedStringConstants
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

/** WebAssembly compilation options required when pre-compiling `latticelog_core.wasm`. */
export const WASM_COMPILE_OPTIONS: Readonly<{
  readonly builtins: ReadonlyArray<'js-string'>;
  readonly importedStringConstants: '_';
}> = {
  builtins: ['js-string'],
  importedStringConstants: '_',
};

const WASM_COMPILE_OPTS = WASM_COMPILE_OPTIONS as unknown as Record<
  string,
  unknown
>;

const REQUIRED_EXPORTS: ReadonlyArray<keyof FfiRuntime> = [
  'abi_version',
  'abi_validate_program',
  'abi_active_handles',
  'abi_engine_new',
  'abi_engine_fork',
  'abi_engine_close',
  'abi_engine_clear_derived',
  'abi_engine_reset',
  'abi_engine_is_aborted',
  'abi_engine_stats',
  'abi_engine_explain_plan',
  'abi_engine_load_program',
  'abi_engine_load_json_rows',
  'abi_engine_load_json_shred',
  'abi_engine_load_json_doc',
  'abi_engine_retract_key_json',
  'abi_engine_run',
  'abi_engine_query_json',
  'abi_engine_explain_json',
];

type WasmBytesSource =
  | ArrayBuffer
  | ArrayBufferView
  | Response
  | URL
  | string;

/** Input accepted by `loadWasmRuntime()` and `createWasmEngine()`. */
export type WasmSource = WasmBytesSource | WebAssembly.Module;

/** Instantiated Wasm-GC runtime exposing engine creation and handle telemetry. */
export interface WasmRuntime {
  readonly backend: 'wasm-gc';
  readonly version: string;
  readonly ffi: FfiRuntime;
  createEngine(config?: EngineConfig): CoreLatticeEngine;
  validateProgram(dsl: string): PlanSummary;
  activeHandles(): number;
}

let cachedSupportPromise: Promise<boolean> | null = null;
let cachedDefaultRuntimePromise: Promise<WasmRuntime> | null = null;

function isNodeLike(): boolean {
  const g = globalThis as { process?: { versions?: { node?: string } } };
  return typeof g.process === 'object' && typeof g.process?.versions?.node === 'string';
}

function toExactArrayBuffer(view: ArrayBufferView): ArrayBuffer {
  const out = new Uint8Array(new ArrayBuffer(view.byteLength));
  out.set(new Uint8Array(view.buffer, view.byteOffset, view.byteLength));
  return out.buffer;
}

function isResponse(value: unknown): value is Response {
  return typeof Response !== 'undefined' && value instanceof Response;
}

const REMOTE_SCHEME_RE = /^(?:https?|data|blob):/i;
const FILE_SCHEME_RE = /^file:/i;

type FsPromisesLike = {
  readFile(p: URL | string): Promise<ArrayBufferView>;
};

async function loadNodeFsPromises(): Promise<FsPromisesLike> {
  const fsSpec = ['node', 'fs/promises'].join(':');
  const proc = (
    globalThis as {
      process?: { getBuiltinModule?: (id: string) => unknown };
    }
  ).process;
  if (typeof proc?.getBuiltinModule === 'function') {
    const builtin = proc.getBuiltinModule(fsSpec) as FsPromisesLike | undefined;
    if (builtin && typeof builtin.readFile === 'function') {
      return builtin;
    }
  }
  const dynamicImport = (specifier: string) =>
    import(/* @vite-ignore */ specifier) as Promise<FsPromisesLike>;
  return dynamicImport(fsSpec);
}

async function resolveWasmBytes(
  source?: WasmBytesSource,
): Promise<BufferSource> {
  if (source instanceof ArrayBuffer) {
    return source;
  }
  if (ArrayBuffer.isView(source)) {
    return toExactArrayBuffer(source);
  }
  if (isResponse(source)) {
    if (!source.ok) {
      throw new Error(`Failed to load Wasm-GC module: HTTP ${source.status}`);
    }
    return source.arrayBuffer();
  }

  const target =
    source === undefined
      ? new URL('./latticelog_core.wasm', import.meta.url)
      : source;

  const isLocalFile =
    (target instanceof URL && target.protocol === 'file:') ||
    (typeof target === 'string' && !REMOTE_SCHEME_RE.test(target));

  if (isNodeLike() && isLocalFile) {
    const fsMod = await loadNodeFsPromises();
    const fsTarget =
      typeof target === 'string' && FILE_SCHEME_RE.test(target)
        ? new URL(target)
        : target;
    return toExactArrayBuffer(await fsMod.readFile(fsTarget));
  }

  const resp = await fetch(target);
  if (!resp.ok) {
    throw new Error(`Failed to fetch Wasm-GC module: HTTP ${resp.status}`);
  }
  return resp.arrayBuffer();
}

function validateWasmExports(exportsObj: WebAssembly.Exports): FfiRuntime {
  const rec = exportsObj as unknown as Record<string, unknown>;
  for (const name of REQUIRED_EXPORTS) {
    if (typeof rec[name] !== 'function') {
      throw new Error(`Wasm-GC module is missing required FFI export: ${name}`);
    }
  }
  return exportsObj as unknown as FfiRuntime;
}

/**
 * Zero-network 53-byte capability probe checking whether the current JS runtime
 * supports Wasm-GC structs + `wasm:js-string` builtins + `importedStringConstants`
 * (Node.js 24+, Chrome 130+, Firefox 134+, Edge 130+).
 */
export function isWasmGcSupported(): Promise<boolean> {
  if (cachedSupportPromise === null) {
    cachedSupportPromise = (async () => {
      if (typeof WebAssembly === 'undefined') {
        return false;
      }
      try {
        const inst = WebAssembly.instantiate as unknown as (
          bytes: BufferSource,
          imports: WebAssembly.Imports,
          compileOptions: Record<string, unknown>,
        ) => Promise<WebAssembly.WebAssemblyInstantiatedSource>;
        await inst(WASM_JS_STRING_PROBE, {}, WASM_COMPILE_OPTS);
        return true;
      } catch {
        return false;
      }
    })();
  }
  return cachedSupportPromise;
}

/**
 * Loads and instantiates the optional Wasm-GC backend (`latticelog_core.wasm`).
 *
 * - Pass an `ArrayBuffer`, `Uint8Array`, or pre-compiled `WebAssembly.Module` for
 *   Cloudflare Workers, Vite, or bundled environments.
 * - Omit `wasmSource` to auto-load the co-located `latticelog_core.wasm` via
 *   `node:fs/promises` on Node.js or `fetch()` in browsers.
 */
export async function loadWasmRuntime(
  wasmSource?: WasmSource,
): Promise<WasmRuntime> {
  let instance: WebAssembly.Instance;
  if (wasmSource instanceof WebAssembly.Module) {
    const instFn = WebAssembly.instantiate as unknown as (
      mod: WebAssembly.Module,
      imports: WebAssembly.Imports,
    ) => Promise<WebAssembly.Instance>;
    instance = await instFn(wasmSource, {});
  } else {
    const bytes = await resolveWasmBytes(
      wasmSource as WasmBytesSource | undefined,
    );
    const instFn = WebAssembly.instantiate as unknown as (
      buf: BufferSource,
      imports: WebAssembly.Imports,
      compileOptions: Record<string, unknown>,
    ) => Promise<WebAssembly.WebAssemblyInstantiatedSource>;
    const result = await instFn(bytes, {}, WASM_COMPILE_OPTS);
    instance = result.instance;
  }

  const ffi = validateWasmExports(instance.exports);
  const version = ffi.abi_version();
  return {
    backend: 'wasm-gc',
    version,
    ffi,
    createEngine(config?: EngineConfig): CoreLatticeEngine {
      return CoreLatticeEngine._createWithRuntime(ffi, 'wasm-gc', config);
    },
    validateProgram(dsl: string): PlanSummary {
      return validateProgramWithRuntime(ffi, dsl);
    },
    activeHandles(): number {
      return ffi.abi_active_handles();
    },
  };
}

/**
 * Convenience helper creating a `LatticeEngine` backed by the Wasm-GC runtime.
 * Caches the default instantiated runtime across calls when `wasmSource` is omitted.
 */
export async function createWasmEngine(
  config?: EngineConfig,
  wasmSource?: WasmSource,
): Promise<CoreLatticeEngine> {
  let runtime: WasmRuntime;
  if (wasmSource !== undefined) {
    runtime = await loadWasmRuntime(wasmSource);
  } else {
    if (cachedDefaultRuntimePromise === null) {
      cachedDefaultRuntimePromise = loadWasmRuntime().catch((err) => {
        cachedDefaultRuntimePromise = null;
        throw err;
      });
    }
    runtime = await cachedDefaultRuntimePromise;
  }
  return runtime.createEngine(config);
}

export { CoreLatticeEngine as LatticeEngine, LatticeError };
export type {
  BackendKind,
  EngineConfig,
  FfiRuntime,
  KeyOptions,
  LoadDocOptions,
  LoadRowsOptions,
  PlanSummary,
  ProofDag,
  ProofNode,
  QueryOptions,
  RunStats,
} from './types.js';
