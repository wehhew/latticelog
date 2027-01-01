// Shared pure-ES2022 universal zero-import linear Wasm (`--target wasm`) runtime loader.
// Contains ZERO `node:*` imports, ZERO DOM globals, and ZERO imports of `./bridge-js.js`.

import {
  type BridgeAdapter,
  assertInt32Range,
  assertStringArg,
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
import {
  type WasmBufferSource,
  type WasmModuleLike,
  type WasmResponseLike,
  type WasmSource,
  type WasmUrlLike,
  cancelResponseBodyQuietly,
  fetchWasmResponse,
  hasNonWasmContentType,
  isBufferSource,
  isCompiledWasmModule,
  isPromiseLike,
  isResponseLike,
  isStreamableResponse,
  isUrlLike,
} from "./wasm-shared.js";

export type {
  WasmBufferSource,
  WasmModuleLike,
  WasmResponseLike,
  WasmSource,
  WasmUrlLike,
};
export {
  DatalogError,
  Engine,
  fetchWasmResponse,
  isBufferSource,
  isCompiledWasmModule,
  isPromiseLike,
  isResponseLike,
  isUrlLike,
};

export interface WasmLinearRuntime {
  readonly backend: "wasm-linear";
  abiVersion(): number;
  memoryByteLength(): number;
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

interface LinearMemoryLike {
  readonly buffer: ArrayBuffer;
}

interface RawLinearExports {
  readonly memory: LinearMemoryLike;
  ll_abi_version(): number;
  ll_alloc(len: number): number;
  ll_free(ptr: number, len: number): void;
  ll_exec(op: number, handle: number, ptr: number, len: number): bigint;
}

interface WebAssemblyLinearGlobalLike {
  Module: {
    new (bytes: Uint8Array | ArrayBuffer): unknown;
    imports(mod: unknown): ReadonlyArray<{ module?: string; name?: string; kind?: string }>;
  };
  Instance: new (
    mod: unknown,
    imports?: Record<string, unknown>,
  ) => { readonly exports: Record<string, unknown> };
  CompileError?: new (...args: unknown[]) => Error;
  instantiate(
    source: unknown,
    imports?: Record<string, unknown>,
  ): Promise<
    | { readonly instance: { readonly exports: Record<string, unknown> } }
    | { readonly exports: Record<string, unknown> }
  >;
  instantiateStreaming?: (
    source: unknown,
    imports?: Record<string, unknown>,
  ) => Promise<{ readonly instance: { readonly exports: Record<string, unknown> } }>;
}

interface TextEncoderLike {
  encode(input?: string): Uint8Array;
}

interface TextDecoderLike {
  decode(input?: ArrayBufferView | ArrayBuffer): string;
}

const OP_VERSION = 0;
const OP_VALIDATE_PROGRAM = 1;
const OP_VALIDATE_PROGRAM_WITH = 2;
const OP_ENGINE_NEW = 3;
const OP_ENGINE_DISPOSE = 4;
const OP_ENGINE_LOAD_PROGRAM = 5;
const OP_ENGINE_ADD_FACT = 6;
const OP_ENGINE_ADD_FACTS = 7;
const OP_ENGINE_LOAD_JSON_ROWS = 8;
const OP_ENGINE_LOAD_JSON_SHRED = 9;
const OP_ENGINE_LOAD_JSON_DOC = 10;
const OP_ENGINE_RETRACT = 11;
const OP_ENGINE_RETRACT_KEY = 12;
const OP_ENGINE_RUN = 13;
const OP_ENGINE_QUERY = 14;
const OP_ENGINE_EXPLAIN = 15;
const OP_ENGINE_FORK = 16;
const OP_ENGINE_CLEAR_DERIVED = 17;
const OP_ENGINE_RESET = 18;
const OP_ENGINE_STATS = 19;
const OP_ENGINE_EXPLAIN_PLAN = 20;
const OP_ENGINE_IS_ABORTED = 21;
const OP_VALIDATE_PROGRAM_DIAGNOSTICS = 22;

const INT32_MAX = 2_147_483_647;

// Minimal valid WebAssembly 1.0 MVP module (8-byte magic + version header)
const WASM_MVP_PROBE = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
]);

let cachedLinearSupport: boolean | null = null;
let cachedTextEncoder: TextEncoderLike | null | undefined = undefined;
let cachedTextDecoder: TextDecoderLike | null | undefined = undefined;

function getWebAssemblyGlobal(): WebAssemblyLinearGlobalLike | undefined {
  return (globalThis as unknown as { WebAssembly?: WebAssemblyLinearGlobalLike })
    .WebAssembly;
}

function isCompileError(
  err: unknown,
  WA?: WebAssemblyLinearGlobalLike,
): boolean {
  if (
    WA &&
    typeof WA.CompileError === "function" &&
    err instanceof WA.CompileError
  ) {
    return true;
  }
  return (
    typeof err === "object" &&
    err !== null &&
    (err as { name?: unknown }).name === "CompileError"
  );
}

function getTextEncoder(): TextEncoderLike | null {
  if (cachedTextEncoder !== undefined) return cachedTextEncoder;
  const Ctor = (
    globalThis as unknown as { TextEncoder?: new () => TextEncoderLike }
  ).TextEncoder;
  cachedTextEncoder = typeof Ctor === "function" ? new Ctor() : null;
  return cachedTextEncoder;
}

function getTextDecoder(): TextDecoderLike | null {
  if (cachedTextDecoder !== undefined) return cachedTextDecoder;
  const Ctor = (
    globalThis as unknown as { TextDecoder?: new () => TextDecoderLike }
  ).TextDecoder;
  cachedTextDecoder = typeof Ctor === "function" ? new Ctor() : null;
  return cachedTextDecoder;
}

function encodeUtf8Fallback(str: string): Uint8Array {
  const bytes: number[] = [];
  for (let i = 0; i < str.length; i += 1) {
    const cu = str.charCodeAt(i);
    if (cu < 0x80) {
      bytes.push(cu);
    } else if (cu < 0x800) {
      bytes.push(0xc0 | (cu >> 6), 0x80 | (cu & 0x3f));
    } else if (cu >= 0xd800 && cu <= 0xdbff) {
      if (i + 1 < str.length) {
        const lo = str.charCodeAt(i + 1);
        if (lo >= 0xdc00 && lo <= 0xdfff) {
          const cp = 0x10000 + (((cu - 0xd800) << 10) | (lo - 0xdc00));
          bytes.push(
            0xf0 | (cp >> 18),
            0x80 | ((cp >> 12) & 0x3f),
            0x80 | ((cp >> 6) & 0x3f),
            0x80 | (cp & 0x3f),
          );
          i += 1;
          continue;
        }
      }
      bytes.push(0xef, 0xbf, 0xbd);
    } else if (cu >= 0xdc00 && cu <= 0xdfff) {
      bytes.push(0xef, 0xbf, 0xbd);
    } else {
      bytes.push(
        0xe0 | (cu >> 12),
        0x80 | ((cu >> 6) & 0x3f),
        0x80 | (cu & 0x3f),
      );
    }
  }
  return new Uint8Array(bytes);
}

function decodeUtf8Fallback(bytes: Uint8Array): string {
  const chunks: string[] = [];
  let i = 0;
  const n = bytes.length;
  while (i < n) {
    const b0 = bytes[i]!;
    if (b0 < 0x80) {
      chunks.push(String.fromCharCode(b0));
      i += 1;
    } else if (b0 >= 0xc2 && b0 <= 0xdf) {
      if (i + 1 < n) {
        const b1 = bytes[i + 1]!;
        if ((b1 & 0xc0) === 0x80) {
          chunks.push(String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f)));
          i += 2;
          continue;
        }
      }
      chunks.push("\uFFFD");
      i += 1;
    } else if (b0 >= 0xe0 && b0 <= 0xef) {
      if (i + 1 < n) {
        const b1 = bytes[i + 1]!;
        const okB1 =
          b0 === 0xe0
            ? b1 >= 0xa0 && b1 <= 0xbf
            : b0 === 0xed
              ? b1 >= 0x80 && b1 <= 0x9f
              : (b1 & 0xc0) === 0x80;
        if (okB1) {
          if (i + 2 < n) {
            const b2 = bytes[i + 2]!;
            if ((b2 & 0xc0) === 0x80) {
              chunks.push(
                String.fromCharCode(
                  ((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f),
                ),
              );
              i += 3;
              continue;
            }
          }
          chunks.push("\uFFFD");
          i += 2;
          continue;
        }
      }
      chunks.push("\uFFFD");
      i += 1;
    } else if (b0 >= 0xf0 && b0 <= 0xf4) {
      if (i + 1 < n) {
        const b1 = bytes[i + 1]!;
        const okB1 =
          b0 === 0xf0
            ? b1 >= 0x90 && b1 <= 0xbf
            : b0 === 0xf4
              ? b1 >= 0x80 && b1 <= 0x8f
              : (b1 & 0xc0) === 0x80;
        if (okB1) {
          if (i + 2 < n) {
            const b2 = bytes[i + 2]!;
            if ((b2 & 0xc0) === 0x80) {
              if (i + 3 < n) {
                const b3 = bytes[i + 3]!;
                if ((b3 & 0xc0) === 0x80) {
                  const cp =
                    ((b0 & 0x07) << 18) |
                    ((b1 & 0x3f) << 12) |
                    ((b2 & 0x3f) << 6) |
                    (b3 & 0x3f);
                  chunks.push(String.fromCodePoint(cp));
                  i += 4;
                  continue;
                }
              }
              chunks.push("\uFFFD");
              i += 3;
              continue;
            }
          }
          chunks.push("\uFFFD");
          i += 2;
          continue;
        }
      }
      chunks.push("\uFFFD");
      i += 1;
    } else {
      chunks.push("\uFFFD");
      i += 1;
    }
  }
  return chunks.join("");
}

function encodeUtf8(str: string): Uint8Array {
  const enc = getTextEncoder();
  return enc ? enc.encode(str) : encodeUtf8Fallback(str);
}

function decodeUtf8(bytes: Uint8Array): string {
  const dec = getTextDecoder();
  return dec ? dec.decode(bytes) : decodeUtf8Fallback(bytes);
}

/**
 * Zero-network probe verifying standard WebAssembly 1.0 MVP runtime support
 * (works across Node 20/22/24, Cloudflare Workers, Safari, Chrome, Firefox, Bun, Deno).
 *
 * Like `supportsWasmRuntime()`, never poisons its cache on CSP `CompileError`.
 */
export function supportsWasmLinearRuntime(): boolean {
  if (cachedLinearSupport !== null) return cachedLinearSupport;
  const WA = getWebAssemblyGlobal();
  if (
    !WA ||
    typeof WA.Module !== "function" ||
    typeof WA.Instance !== "function"
  ) {
    cachedLinearSupport = false;
    return false;
  }
  try {
    const mod = new WA.Module(WASM_MVP_PROBE);
    new WA.Instance(mod, {});
    cachedLinearSupport = true;
    return true;
  } catch (err) {
    if (!isCompileError(err, WA)) {
      cachedLinearSupport = false;
    }
    return false;
  }
}

export function assertWasmLinearRuntimeSupported(): void {
  if (!supportsWasmLinearRuntime()) {
    throw makeBridgeValidationError(
      "E_WASM_UNSUPPORTED",
      "WasmUnsupported",
      "current JS runtime does not support WebAssembly 1.0; use the default '@latticelog/core' JS ESM entry",
    );
  }
}

function toUint8Array(buf: WasmBufferSource): Uint8Array {
  if (buf instanceof ArrayBuffer) {
    return new Uint8Array(buf);
  }
  return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
}

type FrameArg =
  | { readonly kind: "str"; readonly bytes: Uint8Array }
  | { readonly kind: "bool"; readonly value: boolean }
  | { readonly kind: "i32"; readonly value: number };

function strArg(v: unknown, name: string): FrameArg {
  return { kind: "str", bytes: encodeUtf8(assertStringArg(v, name)) };
}

function boolArg(v: boolean): FrameArg {
  return { kind: "bool", value: Boolean(v) };
}

function i32Arg(v: unknown, name: string, min?: number, max?: number): FrameArg {
  return { kind: "i32", value: assertInt32Range(v, name, min, max) };
}

function wrapWasmLinearExports(
  exportsObj: Record<string, unknown>,
): WasmLinearRuntime {
  const raw = exportsObj as unknown as RawLinearExports;
  if (
    !raw.memory ||
    !(raw.memory.buffer instanceof ArrayBuffer) ||
    typeof raw.ll_abi_version !== "function" ||
    typeof raw.ll_alloc !== "function" ||
    typeof raw.ll_free !== "function" ||
    typeof raw.ll_exec !== "function"
  ) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      "loaded universal linear WebAssembly module does not export expected memory / ll_abi_version / ll_alloc / ll_free / ll_exec symbols",
    );
  }

  const abiVer = raw.ll_abi_version();
  if (abiVer !== 1) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      `unsupported universal linear Wasm ABI version ${String(abiVer)} (expected 1)`,
    );
  }

  const MAX_IO_BYTES = 67_108_864;

  function execOp(op: number, handle: number, args: readonly FrameArg[]): string {
    let totalLen = 0;
    for (const a of args) {
      if (a.kind === "str") totalLen += 4 + a.bytes.byteLength;
      else if (a.kind === "bool") totalLen += 1;
      else totalLen += 4;
    }
    if (totalLen > MAX_IO_BYTES) {
      throw makeBridgeValidationError(
        "E017",
        "ResourceLimitExceeded",
        `universal linear Wasm input frame (${totalLen} B) exceeds ${MAX_IO_BYTES} B limit`,
      );
    }

    let inPtr = 0;
    if (totalLen > 0) {
      inPtr = raw.ll_alloc(totalLen) >>> 0;
      if (inPtr === 0) {
        throw makeBridgeValidationError(
          "E017",
          "ResourceLimitExceeded",
          `universal linear Wasm ll_alloc(${totalLen}) failed`,
        );
      }
    }

    let outPtr = 0;
    let outLen = 0;
    try {
      if (totalLen > 0) {
        const memBuf = raw.memory.buffer;
        const u8 = new Uint8Array(memBuf, inPtr, totalLen);
        const dv = new DataView(memBuf, inPtr, totalLen);
        let pos = 0;
        for (const a of args) {
          if (a.kind === "str") {
            dv.setInt32(pos, a.bytes.byteLength, true);
            pos += 4;
            u8.set(a.bytes, pos);
            pos += a.bytes.byteLength;
          } else if (a.kind === "bool") {
            u8[pos] = a.value ? 1 : 0;
            pos += 1;
          } else {
            dv.setInt32(pos, a.value, true);
            pos += 4;
          }
        }
      }

      const packed = raw.ll_exec(op, handle, inPtr, totalLen);
      const u = BigInt.asUintN(64, packed);
      outPtr = Number(u >> 32n);
      outLen = Number(u & 0xffffffffn);
      if (outLen === 0 || outPtr === 0) {
        return "";
      }
      // Refresh buffer view AFTER ll_exec in case linear memory grew.
      const outView = new Uint8Array(raw.memory.buffer, outPtr, outLen);
      return decodeUtf8(outView);
    } finally {
      if (inPtr !== 0) {
        raw.ll_free(inPtr, totalLen);
      }
      if (outPtr !== 0) {
        raw.ll_free(outPtr, outLen);
      }
    }
  }

  const adapter: BridgeAdapter = {
    backend: "wasm-linear",
    version: () => execOp(OP_VERSION, 0, []),
    validateProgram: (src) =>
      execOp(OP_VALIDATE_PROGRAM, 0, [strArg(src, "src")]),
    validateProgramWith: (src, optionsJson) =>
      execOp(OP_VALIDATE_PROGRAM_WITH, 0, [
        strArg(src, "src"),
        strArg(optionsJson, "options"),
      ]),
    validateProgramDiagnostics: (src, optionsJson) =>
      execOp(OP_VALIDATE_PROGRAM_DIAGNOSTICS, 0, [
        strArg(src, "src"),
        strArg(optionsJson, "options"),
      ]),
    engineNew: (configJson) =>
      execOp(OP_ENGINE_NEW, 0, [strArg(configJson, "config")]),
    engineDispose: (handle) => {
      execOp(OP_ENGINE_DISPOSE, assertInt32Range(handle, "handle"), []);
    },
    engineLoadProgram: (handle, src) =>
      execOp(OP_ENGINE_LOAD_PROGRAM, assertInt32Range(handle, "handle"), [
        strArg(src, "src"),
      ]),
    engineAddFact: (handle, rel, tupleJson) =>
      execOp(OP_ENGINE_ADD_FACT, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(tupleJson, "tuple"),
      ]),
    engineAddFacts: (handle, rel, tuplesJson) =>
      execOp(OP_ENGINE_ADD_FACTS, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(tuplesJson, "tuples"),
      ]),
    engineLoadJsonRows: (handle, rel, rowsJson, strictKeys) =>
      execOp(OP_ENGINE_LOAD_JSON_ROWS, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(rowsJson, "rows"),
        boolArg(strictKeys),
      ]),
    engineLoadJsonShred: (handle, dataJson, specJson) =>
      execOp(OP_ENGINE_LOAD_JSON_SHRED, assertInt32Range(handle, "handle"), [
        strArg(dataJson, "data"),
        strArg(specJson, "spec"),
      ]),
    engineLoadJsonDoc: (handle, dataJson, prefix, maxDepth) =>
      execOp(OP_ENGINE_LOAD_JSON_DOC, assertInt32Range(handle, "handle"), [
        strArg(dataJson, "data"),
        strArg(prefix, "prefix"),
        i32Arg(maxDepth, "maxDepth", 1, INT32_MAX),
      ]),
    engineRetract: (handle, rel, tupleJson) =>
      execOp(OP_ENGINE_RETRACT, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(tupleJson, "tuple"),
      ]),
    engineRetractKey: (handle, rel, keyJson, strictKeys) =>
      execOp(OP_ENGINE_RETRACT_KEY, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(keyJson, "key"),
        boolArg(strictKeys),
      ]),
    engineRun: (handle) =>
      execOp(OP_ENGINE_RUN, assertInt32Range(handle, "handle"), []),
    engineQuery: (handle, rel, intEncoding, colEncodingsJson) =>
      execOp(OP_ENGINE_QUERY, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(intEncoding, "intEncoding"),
        strArg(colEncodingsJson, "colEncodings"),
      ]),
    engineExplain: (handle, rel, keyJson, strictKeys) =>
      execOp(OP_ENGINE_EXPLAIN, assertInt32Range(handle, "handle"), [
        strArg(rel, "rel"),
        strArg(keyJson, "key"),
        boolArg(strictKeys),
      ]),
    engineFork: (handle) =>
      execOp(OP_ENGINE_FORK, assertInt32Range(handle, "handle"), []),
    engineClearDerived: (handle) =>
      execOp(OP_ENGINE_CLEAR_DERIVED, assertInt32Range(handle, "handle"), []),
    engineReset: (handle) =>
      execOp(OP_ENGINE_RESET, assertInt32Range(handle, "handle"), []),
    engineStats: (handle) =>
      execOp(OP_ENGINE_STATS, assertInt32Range(handle, "handle"), []),
    engineExplainPlan: (handle) =>
      execOp(OP_ENGINE_EXPLAIN_PLAN, assertInt32Range(handle, "handle"), []),
    engineIsAborted: (handle) =>
      execOp(OP_ENGINE_IS_ABORTED, assertInt32Range(handle, "handle"), []),
  };

  return {
    backend: "wasm-linear",
    abiVersion: () => abiVer,
    memoryByteLength: () => raw.memory.buffer.byteLength,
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

function assertZeroHostImports(
  WA: WebAssemblyLinearGlobalLike,
  mod: unknown,
): void {
  if (typeof WA.Module?.imports === "function") {
    const imps = WA.Module.imports(mod);
    if (imps.length !== 0) {
      const sample = imps
        .slice(0, 3)
        .map((imp) => `${imp.module ?? "?"}.${imp.name ?? "?"}`)
        .join(", ");
      throw makeBridgeValidationError(
        "E015",
        "DecodeError",
        `universal linear WebAssembly module requires ${imps.length} unsupported host import(s) (${sample})`,
      );
    }
  }
}

export async function instantiateWasmLinearFromResolved(
  resolved: unknown,
): Promise<WasmLinearRuntime> {
  const WA = getWebAssemblyGlobal();
  if (!WA || typeof WA.instantiate !== "function") {
    throw makeBridgeValidationError(
      "E_WASM_UNSUPPORTED",
      "WasmUnsupported",
      "WebAssembly global unavailable in current JS runtime",
    );
  }
  if (isCompiledWasmModule(resolved)) {
    assertZeroHostImports(WA, resolved);
    try {
      const instOrObj = await WA.instantiate(resolved, {});
      const inst =
        "instance" in instOrObj && instOrObj.instance
          ? instOrObj.instance
          : (instOrObj as { readonly exports: Record<string, unknown> });
      return wrapWasmLinearExports(inst.exports);
    } catch (err) {
      if (DatalogError.isDatalogError(err)) throw err;
      const detail = err instanceof Error ? err.message : String(err);
      if (err instanceof TypeError) {
        throw makeBridgeValidationError(
          "E015",
          "DecodeError",
          `precompiled WebAssembly.Module requires unsupported host imports: ${detail}`,
        );
      }
      throw err;
    }
  }
  if (isBufferSource(resolved)) {
    const bytes = toUint8Array(resolved);
    try {
      const res = await WA.instantiate(bytes, {});
      const inst =
        "instance" in res && res.instance
          ? res.instance
          : (res as { readonly exports: Record<string, unknown> });
      return wrapWasmLinearExports(inst.exports);
    } catch (err) {
      if (DatalogError.isDatalogError(err)) throw err;
      if (err instanceof TypeError) {
        const detail = err instanceof Error ? err.message : String(err);
        throw makeBridgeValidationError(
          "E015",
          "DecodeError",
          `universal linear WebAssembly module failed to link without host imports: ${detail}`,
        );
      }
      throw err;
    }
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    "unsupported WasmSource passed to loadWasmLinearRuntime()",
  );
}

export async function instantiateWasmLinearFromResponse(
  res: WasmResponseLike,
): Promise<WasmLinearRuntime> {
  if (res.ok === false) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      `failed to fetch universal linear Wasm binary (HTTP ${String(res.status ?? "error")})`,
    );
  }
  const WA = getWebAssemblyGlobal();
  if (!WA || typeof WA.instantiate !== "function") {
    throw makeBridgeValidationError(
      "E_WASM_UNSUPPORTED",
      "WasmUnsupported",
      "WebAssembly global unavailable in current JS runtime",
    );
  }
  if (
    typeof WA.instantiateStreaming === "function" &&
    isStreamableResponse(res) &&
    !hasNonWasmContentType(res)
  ) {
    const fallback = typeof res.clone === "function" ? res.clone() : null;
    try {
      const streamed = await WA.instantiateStreaming(res, {});
      cancelResponseBodyQuietly(fallback);
      return wrapWasmLinearExports(streamed.instance.exports);
    } catch (streamErr) {
      if (fallback !== null && streamErr instanceof TypeError) {
        const buf = await fallback.arrayBuffer();
        return instantiateWasmLinearFromResolved(buf);
      }
      cancelResponseBodyQuietly(fallback);
      throw streamErr;
    }
  }
  const buf = await res.arrayBuffer();
  return instantiateWasmLinearFromResolved(buf);
}
