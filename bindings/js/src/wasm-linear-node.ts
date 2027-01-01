// Node.js (`node` export condition) universal zero-import linear Wasm entry.
// Contains ZERO imports of `./bridge-js.js`.

import type { Engine } from "./engine.js";
import { makeBridgeValidationError } from "./errors.js";
import type { EngineConfig } from "./types.js";
import {
  DatalogError,
  Engine as SharedEngine,
  type WasmLinearRuntime,
  type WasmSource,
  assertWasmLinearRuntimeSupported,
  fetchWasmResponse,
  instantiateWasmLinearFromResolved,
  instantiateWasmLinearFromResponse,
  isBufferSource,
  isCompiledWasmModule,
  isPromiseLike,
  isResponseLike,
  isUrlLike,
  supportsWasmLinearRuntime,
} from "./wasm-linear-shared.js";

let defaultRuntimePromise: Promise<WasmLinearRuntime> | null = null;

async function readNodeFile(pathOrFileUrl: unknown): Promise<Uint8Array> {
  const fsModName = "node:fs/promises";
  const fs = (await import(fsModName)) as {
    readFile(p: unknown): Promise<Uint8Array>;
  };
  return fs.readFile(pathOrFileUrl);
}

async function resolveNodeWasmSource(source?: WasmSource): Promise<unknown> {
  if (source === undefined) {
    const UrlCtor = (
      globalThis as unknown as {
        URL: new (s: string, base: string) => { href: string };
      }
    ).URL;
    return readNodeFile(
      new UrlCtor("./latticelog_universal.wasm", import.meta.url),
    );
  }
  if (isCompiledWasmModule(source) || isBufferSource(source)) {
    return source;
  }
  if (isPromiseLike(source)) {
    const awaited = await source;
    if (isResponseLike(awaited)) {
      return awaited;
    }
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "Promise passed to loadWasmLinearRuntime() must resolve to a Response-like object or WebAssembly.Module",
    );
  }
  if (isResponseLike(source)) {
    return source;
  }
  if (isUrlLike(source)) {
    if (source.protocol === "http:" || source.protocol === "https:") {
      return fetchWasmResponse(source.href);
    }
    return readNodeFile(source);
  }
  if (typeof source === "string") {
    if (source.startsWith("http://") || source.startsWith("https://")) {
      return fetchWasmResponse(source);
    }
    if (source.startsWith("file://")) {
      const UrlCtor = (
        globalThis as unknown as { URL: new (s: string) => unknown }
      ).URL;
      return readNodeFile(new UrlCtor(source));
    }
    return readNodeFile(source);
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    "unsupported WasmSource passed to loadWasmLinearRuntime()",
  );
}

/**
 * Instantiates the universal zero-import linear Wasm runtime in Node.js
 * (works on Node >= 20.19; defaults to bundled `./latticelog_universal.wasm`).
 */
export async function loadWasmLinearRuntime(
  source?: WasmSource,
): Promise<WasmLinearRuntime> {
  const unwrapped = isPromiseLike(source) ? await source : source;
  if (isCompiledWasmModule(unwrapped)) {
    return instantiateWasmLinearFromResolved(unwrapped);
  }
  assertWasmLinearRuntimeSupported();
  if (isPromiseLike(source) && !isResponseLike(unwrapped)) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "Promise passed to loadWasmLinearRuntime() must resolve to a Response-like object or WebAssembly.Module",
    );
  }
  const resolved = await resolveNodeWasmSource(
    unwrapped as WasmSource | undefined,
  );
  if (isResponseLike(resolved)) {
    return instantiateWasmLinearFromResponse(resolved);
  }
  return instantiateWasmLinearFromResolved(resolved);
}

/**
 * Convenience helper instantiating a universal linear Wasm runtime in Node.js
 * and creating one `Engine`. Caches the default runtime when `source` is omitted.
 */
export async function createWasmLinearEngine(
  config?: EngineConfig,
  source?: WasmSource,
): Promise<Engine> {
  if (source !== undefined) {
    const rt = await loadWasmLinearRuntime(source);
    return rt.createEngine(config);
  }
  if (defaultRuntimePromise === null) {
    defaultRuntimePromise = loadWasmLinearRuntime().catch((err) => {
      defaultRuntimePromise = null;
      throw err;
    });
  }
  const rt = await defaultRuntimePromise;
  return rt.createEngine(config);
}

export { DatalogError, SharedEngine as Engine, supportsWasmLinearRuntime };
export type { SerializedDatalogError } from "./errors.js";
export type {
  WasmBufferSource,
  WasmLinearRuntime,
  WasmModuleLike,
  WasmResponseLike,
  WasmSource,
  WasmUrlLike,
} from "./wasm-linear-shared.js";
export {
  custom,
  float,
  int,
  interval,
  intervalEmpty,
  isCustomValue,
  isFloatValue,
  isIntervalValue,
  isTopValue,
  isValSet,
  reviveDatalogValue,
  top,
  valSet,
} from "./values.js";
export type {
  CustomValue,
  DatalogValue,
  FloatValue,
  IntervalValue,
  TopValue,
  ValSet,
} from "./values.js";
export { shredExpr, shredRule, shredSpec, shredStep } from "./shred.js";
export type {
  ColType,
  CustomFnSpec,
  EngineConfig,
  ErrorKind,
  ErrorKindName,
  IntEncoding,
  KeyOptions,
  LatticeKind,
  LoadJsonDocOptions,
  LoadJsonRowsOptions,
  PlanSummary,
  ProofAggregate,
  ProofDag,
  ProofHead,
  ProofNode,
  QueryOptions,
  RelSchema,
  RunStats,
  ShredExpr,
  ShredRule,
  ShredSpec,
  ShredStep,
  Span,
  StratumPlan,
  ValidateProgramOptions,
} from "./types.js";
