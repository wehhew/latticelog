import {
  type BridgeAdapter,
  type RawBridgeExports,
  createBridgeAdapter,
} from "./bridge-types.js";
import {
  DatalogError,
  Engine,
  createEngineWithBridge,
  validateProgramDiagnosticsWithBridge,
  validateProgramWithBridge,
  validateProgramWithOptionsBridge,
  versionWithBridge,
} from "./engine.js";
import { makeBridgeValidationError } from "./errors.js";
import type {
  DiagnosticReport,
  EngineConfig,
  PlanSummary,
  ValidateProgramOptions,
} from "./types.js";

/** Pure ES2022 structural binary source type (zero DOM or `@types/node` globals). */
export type WasmBufferSource = ArrayBuffer | ArrayBufferView;

/** Pure ES2022 structural URL-like source (compatible with `URL` in Node, Workers, and Browsers). */
export interface WasmUrlLike {
  readonly href: string;
  readonly protocol?: string;
}

/** Pure ES2022 structural Response-like source (compatible with Fetch `Response`). */
export interface WasmResponseLike {
  readonly ok?: boolean;
  readonly status?: number;
  readonly headers?: unknown;
  readonly body?: unknown;
  arrayBuffer(): Promise<ArrayBuffer>;
  clone?(): WasmResponseLike;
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
  | PromiseLike<WasmResponseLike | WasmModuleLike>
  | string;

export interface WasmRuntime {
  readonly backend: "wasm-gc";
  version(): string;
  validateProgram(src: string): PlanSummary;
  validateProgramWith(
    src: string,
    options?: ValidateProgramOptions,
  ): PlanSummary;
  validateProgramDiagnostics(
    src: string,
    options?: ValidateProgramOptions,
  ): DiagnosticReport;
  createEngine(config?: EngineConfig): Engine;
}

interface WebAssemblyGlobalLike {
  Module: {
    new (bytes: Uint8Array | ArrayBuffer, options?: Record<string, unknown>): unknown;
    imports(mod: unknown): ReadonlyArray<{ module?: string; name?: string; kind?: string }>;
  };
  Instance: new (
    mod: unknown,
    imports?: Record<string, unknown>,
  ) => { readonly exports: Record<string, unknown> };
  CompileError?: new (...args: unknown[]) => Error;
  LinkError?: new (...args: unknown[]) => Error;
  instantiate(
    source: unknown,
    imports?: Record<string, unknown>,
    options?: Record<string, unknown>,
  ): Promise<
    | { readonly instance: { readonly exports: Record<string, unknown> } }
    | { readonly exports: Record<string, unknown> }
  >;
  instantiateStreaming?: (
    source: unknown,
    imports?: Record<string, unknown>,
    options?: Record<string, unknown>,
  ) => Promise<{ readonly instance: { readonly exports: Record<string, unknown> } }>;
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

function isCompileError(err: unknown, WA?: WebAssemblyGlobalLike): boolean {
  if (WA && typeof WA.CompileError === "function" && err instanceof WA.CompileError) {
    return true;
  }
  return (
    typeof err === "object" &&
    err !== null &&
    (err as { name?: unknown }).name === "CompileError"
  );
}

/**
 * Zero-network probe verifying runtime support for Wasm-GC `js-string` builtins
 * and `importedStringConstants` (Node 24+, Chrome 130+, Firefox 134+).
 *
 * Memoizes definitive feature results, but NEVER poisons `cachedSupport` when
 * `WebAssembly.CompileError` is thrown (for example under strict CSP without
 * `'wasm-unsafe-eval'`), allowing precompiled `WebAssembly.Module` instantiation
 * and future probes to proceed cleanly.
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
  } catch (err) {
    // Under strict CSP without 'wasm-unsafe-eval', new WebAssembly.Module() throws
    // CompileError even on runtimes that support js-string builtins. Do not poison
    // the cache so precompiled modules and later checks remain unaffected.
    if (!isCompileError(err, WA)) {
      cachedSupport = false;
    }
    return false;
  }
}

export function isBufferSource(v: unknown): v is WasmBufferSource {
  return v instanceof ArrayBuffer || ArrayBuffer.isView(v);
}

export function isPromiseLike(v: unknown): v is PromiseLike<unknown> {
  return (
    (typeof v === "object" || typeof v === "function") &&
    v !== null &&
    typeof (v as { then?: unknown }).then === "function"
  );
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
  if (typeof v !== "object" || v === null) return false;
  const WA = getWebAssemblyGlobal();
  if (!WA || typeof WA.Module !== "function") return false;
  if (v instanceof (WA.Module as unknown as Function)) return true;
  if (
    Object.prototype.toString.call(v) === "[object WebAssembly.Module]" &&
    typeof WA.Module.imports === "function"
  ) {
    try {
      WA.Module.imports(v);
      return true;
    } catch {
      return false;
    }
  }
  return false;
}

function toUint8Array(buf: WasmBufferSource): Uint8Array {
  if (buf instanceof ArrayBuffer) {
    return new Uint8Array(buf);
  }
  return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
}

function makeWasmUnsupportedError(detail?: string): DatalogError {
  const base =
    "current JS runtime does not support Wasm-GC js-string builtins (requires Node >= 24, Chrome >= 130, or Firefox >= 134); use the default '@latticelog/core' JS ESM entry (or the upcoming universal linear Wasm entry)";
  return makeBridgeValidationError(
    "E_WASM_UNSUPPORTED",
    "WasmUnsupported",
    detail ? `${base} (${detail})` : base,
  );
}

function wrapWasmExports(exportsObj: Record<string, unknown>): WasmRuntime {
  const raw = exportsObj as unknown as RawBridgeExports;
  if (
    typeof raw.ll_version !== "function" ||
    typeof raw.ll_engine_new !== "function" ||
    typeof raw.ll_validate_program_with !== "function" ||
    typeof raw.ll_validate_program_diagnostics !== "function"
  ) {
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
    validateProgramWith: (src: string, options?: ValidateProgramOptions) =>
      validateProgramWithOptionsBridge(adapter, src, options),
    validateProgramDiagnostics: (
      src: string,
      options?: ValidateProgramOptions,
    ) => validateProgramDiagnosticsWithBridge(adapter, src, options),
    createEngine: (config?: EngineConfig) =>
      createEngineWithBridge(adapter, config),
  };
}

export function assertWasmRuntimeSupported(): void {
  if (!supportsWasmRuntime()) {
    throw makeWasmUnsupportedError();
  }
}

export function isStreamableResponse(resp: WasmResponseLike): boolean {
  const ResponseCtor = (
    globalThis as unknown as { Response?: new (...args: unknown[]) => unknown }
  ).Response;
  if (typeof ResponseCtor === "function") {
    return (
      resp instanceof ResponseCtor ||
      Object.prototype.toString.call(resp) === "[object Response]"
    );
  }
  return Object.prototype.toString.call(resp) === "[object Response]";
}

export function hasNonWasmContentType(resp: WasmResponseLike): boolean {
  const headers = resp.headers as
    | { get?: (name: string) => string | null }
    | undefined;
  if (headers && typeof headers.get === "function") {
    const ct = headers.get("content-type");
    if (typeof ct === "string" && ct.trim().length > 0) {
      const mime = ct.split(";")[0].trim().toLowerCase();
      return mime !== "application/wasm";
    }
  }
  return false;
}

export function cancelResponseBodyQuietly(resp: WasmResponseLike | null): void {
  if (resp === null) return;
  const body = resp.body as { cancel?: () => Promise<unknown> } | null | undefined;
  if (body && typeof body.cancel === "function") {
    try {
      void Promise.resolve(body.cancel()).catch(() => {});
    } catch {
      // ignore cancel errors
    }
  }
}

export async function instantiateWasmFromResponse(
  resp: WasmResponseLike,
): Promise<WasmRuntime> {
  assertWasmRuntimeSupported();
  if (resp.ok === false) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      `failed to fetch Wasm module (HTTP ${String(resp.status ?? "error")})`,
    );
  }
  const WA = getWebAssemblyGlobal()!;
  if (
    typeof WA.instantiateStreaming === "function" &&
    isStreamableResponse(resp) &&
    !hasNonWasmContentType(resp)
  ) {
    const fallbackResp = typeof resp.clone === "function" ? resp.clone() : null;
    try {
      const out = await WA.instantiateStreaming(resp, {}, WASM_COMPILE_OPTIONS);
      cancelResponseBodyQuietly(fallbackResp);
      return wrapWasmExports(out.instance.exports);
    } catch (err) {
      // Fallback to arrayBuffer() when streaming rejects with TypeError (e.g. missing MIME or cross-realm Response).
      if (fallbackResp !== null && err instanceof TypeError) {
        const bytes = toUint8Array(await fallbackResp.arrayBuffer());
        const out = await WA.instantiate(bytes, {}, WASM_COMPILE_OPTIONS);
        const exportsObj = "instance" in out ? out.instance.exports : out.exports;
        return wrapWasmExports(exportsObj);
      }
      cancelResponseBodyQuietly(fallbackResp);
      throw err;
    }
  }
  const bytes = toUint8Array(await resp.arrayBuffer());
  const out = await WA.instantiate(bytes, {}, WASM_COMPILE_OPTIONS);
  const exportsObj = "instance" in out ? out.instance.exports : out.exports;
  return wrapWasmExports(exportsObj);
}

export async function instantiateWasmFromResolved(
  resolved: WasmBufferSource | WasmResponseLike | unknown,
): Promise<WasmRuntime> {
  // Precompiled WebAssembly.Module bypasses the dynamic new WebAssembly.Module()
  // probe so strict-CSP hosts without 'wasm-unsafe-eval' can instantiate directly.
  if (isCompiledWasmModule(resolved)) {
    const WA = getWebAssemblyGlobal();
    if (!WA || typeof WA.instantiate !== "function") {
      throw makeWasmUnsupportedError();
    }
    try {
      const inst = await WA.instantiate(resolved, {});
      const exportsObj =
        "instance" in inst ? inst.instance.exports : inst.exports;
      return wrapWasmExports(exportsObj);
    } catch (err) {
      if (DatalogError.isDatalogError(err)) {
        throw err;
      }
      let inspectedImports = false;
      let hasJsStringImport = false;
      try {
        if (typeof WA.Module.imports === "function") {
          const imps = WA.Module.imports(resolved);
          inspectedImports = true;
          hasJsStringImport = imps.some(
            (imp) => imp.module === "wasm:js-string" || imp.module === "_",
          );
        }
      } catch {
        inspectedImports = false;
      }
      const detail = err instanceof Error ? err.message : String(err);
      if (inspectedImports) {
        if (hasJsStringImport) {
          throw makeWasmUnsupportedError(
            `precompiled WebAssembly.Module failed to link wasm:js-string builtins: ${detail}`,
          );
        }
        throw makeBridgeValidationError(
          "E015",
          "DecodeError",
          `precompiled WebAssembly.Module requires unsupported host imports: ${detail}`,
        );
      }
      if (
        (typeof WA.LinkError === "function" && err instanceof WA.LinkError) ||
        err instanceof TypeError
      ) {
        throw makeWasmUnsupportedError(
          `precompiled WebAssembly.Module failed to link wasm:js-string builtins: ${detail}`,
        );
      }
      throw err;
    }
  }
  if (isResponseLike(resolved)) {
    return instantiateWasmFromResponse(resolved);
  }
  assertWasmRuntimeSupported();
  const WA = getWebAssemblyGlobal()!;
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

export async function fetchWasmResponse(urlStr: string): Promise<WasmResponseLike> {
  const fetchFn = (
    globalThis as unknown as {
      fetch?: (input: string) => Promise<WasmResponseLike>;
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
  return resp;
}

export async function fetchWasmBytes(urlStr: string): Promise<ArrayBuffer> {
  const resp = await fetchWasmResponse(urlStr);
  return resp.arrayBuffer();
}

export { DatalogError, Engine };
