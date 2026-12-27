// Node.js (`node` export condition) Wasm-GC entry.
// Contains ZERO imports of `./bridge-js.js`.

import type { Engine } from "./engine.js";
import { makeBridgeValidationError } from "./errors.js";
import type { EngineConfig } from "./types.js";
import {
  DatalogError,
  Engine as SharedEngine,
  type WasmRuntime,
  type WasmSource,
  assertWasmRuntimeSupported,
  fetchWasmResponse,
  instantiateWasmFromResolved,
  instantiateWasmFromResponse,
  isBufferSource,
  isCompiledWasmModule,
  isPromiseLike,
  isResponseLike,
  isUrlLike,
  supportsWasmRuntime,
} from "./wasm-shared.js";

let defaultRuntimePromise: Promise<WasmRuntime> | null = null;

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
    return readNodeFile(new UrlCtor("./latticelog_core.wasm", import.meta.url));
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
      "Promise passed to loadWasmRuntime() must resolve to a Response-like object",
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
    "unsupported WasmSource passed to loadWasmRuntime()",
  );
}

/** Instantiates the Wasm-GC runtime in Node.js (defaults to bundled `./latticelog_core.wasm`). */
export async function loadWasmRuntime(
  source?: WasmSource,
): Promise<WasmRuntime> {
  const unwrapped = isPromiseLike(source) ? await source : source;
  if (isCompiledWasmModule(unwrapped)) {
    return instantiateWasmFromResolved(unwrapped);
  }
  assertWasmRuntimeSupported();
  if (isPromiseLike(source) && !isResponseLike(unwrapped)) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "Promise passed to loadWasmRuntime() must resolve to a Response-like object or WebAssembly.Module",
    );
  }
  const resolved = await resolveNodeWasmSource(unwrapped as WasmSource | undefined);
  if (isResponseLike(resolved)) {
    return instantiateWasmFromResponse(resolved);
  }
  return instantiateWasmFromResolved(resolved);
}

/**
 * Convenience helper instantiating a Wasm-GC runtime in Node.js and creating one `Engine`.
 * Caches the default runtime when `source` is omitted so repeated calls avoid
 * recompiling the bundled Wasm module.
 */
export async function createWasmEngine(
  config?: EngineConfig,
  source?: WasmSource,
): Promise<Engine> {
  if (source !== undefined) {
    const rt = await loadWasmRuntime(source);
    return rt.createEngine(config);
  }
  if (defaultRuntimePromise === null) {
    defaultRuntimePromise = loadWasmRuntime().catch((err) => {
      defaultRuntimePromise = null;
      throw err;
    });
  }
  const rt = await defaultRuntimePromise;
  return rt.createEngine(config);
}

export { DatalogError, SharedEngine as Engine, supportsWasmRuntime };
export type { SerializedDatalogError } from "./errors.js";
export type {
  WasmBufferSource,
  WasmModuleLike,
  WasmResponseLike,
  WasmRuntime,
  WasmSource,
  WasmUrlLike,
} from "./wasm-shared.js";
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
