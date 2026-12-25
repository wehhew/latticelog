import {
  type BridgeAdapter,
  type RawBridgeExports,
  createBridgeAdapter,
} from "./bridge-types.js";
import {
  DatalogError,
  Engine,
  createEngineWithBridge,
  validateProgramWithBridge,
  versionWithBridge,
} from "./engine.js";
import { makeBridgeValidationError } from "./errors.js";
import type { EngineConfig, PlanSummary } from "./types.js";

/** Pure ES2022 structural binary source type (zero DOM or `@types/node` globals). */
export type WasmBufferSource = ArrayBuffer | ArrayBufferView;

/** Pure ES2022 structural URL-like source (compatible with `URL` in Node, Workers, and Browsers). */
export interface WasmUrlLike {
  readonly href: string;
  readonly protocol?: string;
}

/** Pure ES2022 structural Response-like source (compatible with Fetch `Response`). */
export interface WasmResponseLike {
  arrayBuffer(): Promise<ArrayBuffer>;
}

/** Pure ES2022 structural pre-compiled WebAssembly.Module placeholder. */
export interface WasmModuleLike {
  readonly [Symbol.toStringTag]?: string;
}

export type WasmSource =
  | WasmBufferSource
  | WasmModuleLike
  | WasmUrlLike
  | WasmResponseLike
  | string;

export interface WasmRuntime {
  readonly backend: "wasm-gc";
  version(): string;
  validateProgram(src: string): PlanSummary;
  createEngine(config?: EngineConfig): Engine;
}

interface WebAssemblyGlobalLike {
  Module: {
    new (bytes: Uint8Array | ArrayBuffer, options?: Record<string, unknown>): unknown;
    imports(mod: unknown): ReadonlyArray<unknown>;
  };
  Instance: new (
    mod: unknown,
    imports?: Record<string, unknown>,
  ) => { readonly exports: Record<string, unknown> };
  instantiate(
    source: unknown,
    imports?: Record<string, unknown>,
    options?: Record<string, unknown>,
  ): Promise<
    | { readonly instance: { readonly exports: Record<string, unknown> } }
    | { readonly exports: Record<string, unknown> }
  >;
}

const WASM_COMPILE_OPTIONS = {
  builtins: ["js-string"],
  importedStringConstants: "_",
} as const;

// Minimal valid Wasm module importing:
//   (import "wasm:js-string" "length" (func (param externref) (result i32)))
//   (import "_" "a" (global externref))
// A true Wasm-GC js-string-builtins runtime resolves BOTH imports internally so
// WebAssembly.Module.imports(mod).length === 0 and synchronous Instance(mod, {}) succeeds.
const WASM_GC_JS_STRING_PROBE = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic + version
  0x01, 0x06, 0x01, 0x60, 0x01, 0x6f, 0x01, 0x7f, // type 0: (externref) -> i32
  0x02, 0x20, 0x02, // import section (32 bytes, 2 imports)
  // import 1: "wasm:js-string" "length" func type 0
  0x0e, 0x77, 0x61, 0x73, 0x6d, 0x3a, 0x6a, 0x73, 0x2d, 0x73, 0x74, 0x72, 0x69,
  0x6e, 0x67, 0x06, 0x6c, 0x65, 0x6e, 0x67, 0x74, 0x68, 0x00, 0x00,
  // import 2: "_" "a" global externref immutable
  0x01, 0x5f, 0x01, 0x61, 0x03, 0x6f, 0x00,
]);

let cachedSupport: boolean | null = null;

function getWebAssemblyGlobal(): WebAssemblyGlobalLike | undefined {
  return (globalThis as unknown as { WebAssembly?: WebAssemblyGlobalLike })
    .WebAssembly;
}

/**
 * Zero-network probe verifying runtime support for Wasm-GC `js-string` builtins
 * and `importedStringConstants` (Node 24+, Chrome 130+, Firefox 134+).
 * Memoized after the first call.
 */
export function supportsWasmRuntime(): boolean {
  if (cachedSupport !== null) return cachedSupport;
  const WA = getWebAssemblyGlobal();
  if (!WA || typeof WA.Module !== "function" || typeof WA.Instance !== "function") {
    cachedSupport = false;
    return false;
  }
  try {
    const mod = new WA.Module(WASM_GC_JS_STRING_PROBE, WASM_COMPILE_OPTIONS);
    if (typeof WA.Module.imports !== "function") {
      cachedSupport = false;
      return false;
    }
    if (WA.Module.imports(mod).length !== 0) {
      cachedSupport = false;
      return false;
    }
    new WA.Instance(mod, {});
    cachedSupport = true;
    return true;
  } catch {
    cachedSupport = false;
    return false;
  }
}

export function isBufferSource(v: unknown): v is WasmBufferSource {
  return v instanceof ArrayBuffer || ArrayBuffer.isView(v);
}

export function isResponseLike(v: unknown): v is WasmResponseLike {
  return (
    typeof v === "object" &&
    v !== null &&
    typeof (v as { arrayBuffer?: unknown }).arrayBuffer === "function"
  );
}

export function isUrlLike(v: unknown): v is WasmUrlLike {
  return (
    typeof v === "object" &&
    v !== null &&
    typeof (v as { href?: unknown }).href === "string"
  );
}

export function isCompiledWasmModule(v: unknown): boolean {
  const WA = getWebAssemblyGlobal();
  if (!WA || typeof WA.Module !== "function") return false;
  return v instanceof (WA.Module as unknown as Function);
}

function toUint8Array(buf: WasmBufferSource): Uint8Array {
  if (buf instanceof ArrayBuffer) {
    return new Uint8Array(buf);
  }
  return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
}

function wrapWasmExports(exportsObj: Record<string, unknown>): WasmRuntime {
  const raw = exportsObj as unknown as RawBridgeExports;
  if (typeof raw.ll_version !== "function" || typeof raw.ll_engine_new !== "function") {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      "loaded WebAssembly module does not export expected ll_* bridge symbols",
    );
  }
  const adapter: BridgeAdapter = createBridgeAdapter(raw, "wasm-gc");
  return {
    backend: "wasm-gc",
    version: () => versionWithBridge(adapter),
    validateProgram: (src: string) => validateProgramWithBridge(adapter, src),
    createEngine: (config?: EngineConfig) =>
      createEngineWithBridge(adapter, config),
  };
}

export function assertWasmRuntimeSupported(): void {
  if (!supportsWasmRuntime()) {
    throw makeBridgeValidationError(
      "E017",
      "ResourceLimitExceeded",
      "current JS runtime does not support Wasm-GC js-string builtins (requires Node >= 24, Chrome >= 130, or Firefox >= 134); use the default '@latticelog/core' JS ESM entry",
    );
  }
}

export async function instantiateWasmFromResolved(
  resolved: WasmBufferSource | unknown,
): Promise<WasmRuntime> {
  assertWasmRuntimeSupported();
  const WA = getWebAssemblyGlobal()!;
  if (isCompiledWasmModule(resolved)) {
    const inst = await WA.instantiate(resolved, {});
    const exportsObj =
      "instance" in inst ? inst.instance.exports : inst.exports;
    return wrapWasmExports(exportsObj);
  }
  if (isBufferSource(resolved)) {
    const bytes = toUint8Array(resolved);
    const out = await WA.instantiate(bytes, {}, WASM_COMPILE_OPTIONS);
    const exportsObj = "instance" in out ? out.instance.exports : out.exports;
    return wrapWasmExports(exportsObj);
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    "invalid WasmSource provided to loadWasmRuntime()",
  );
}

export async function fetchWasmBytes(urlStr: string): Promise<ArrayBuffer> {
  const fetchFn = (
    globalThis as unknown as {
      fetch?: (
        input: string,
      ) => Promise<{ ok?: boolean; status?: number; arrayBuffer(): Promise<ArrayBuffer> }>;
    }
  ).fetch;
  if (typeof fetchFn !== "function") {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      `global fetch() is unavailable to load Wasm URL "${urlStr}"; pass an ArrayBuffer, Uint8Array, or WebAssembly.Module`,
    );
  }
  const resp = await fetchFn(urlStr);
  if (resp.ok === false) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      `failed to fetch Wasm module from "${urlStr}" (HTTP ${String(resp.status ?? "error")})`,
    );
  }
  return resp.arrayBuffer();
}

export { DatalogError, Engine };
