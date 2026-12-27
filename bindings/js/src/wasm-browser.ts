// Browser & Edge Worker (`workerd`/`browser`/`import`/`default`) Wasm-GC entry.
// Contains ZERO `node:*` imports and ZERO imports of `./bridge-js.js`.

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

async function resolveBrowserWasmSource(source?: WasmSource): Promise<unknown> {
  if (source === undefined) {
    const UrlCtor = (
      globalThis as unknown as {
        URL?: new (s: string, base: string) => { href: string };
      }
    ).URL;
    if (typeof UrlCtor !== "function") {
      throw makeBridgeValidationError(
        "E015",
        "DecodeError",
        "URL constructor unavailable; pass an explicit ArrayBuffer, Uint8Array, or WebAssembly.Module to loadWasmRuntime()",
      );
    }
    const url = new UrlCtor("./latticelog_core.wasm", import.meta.url);
    return fetchWasmResponse(url.href);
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
    return fetchWasmResponse(source.href);
  }
  if (typeof source === "string") {
    return fetchWasmResponse(source);
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    "unsupported WasmSource passed to loadWasmRuntime()",
  );
}

/** Instantiates the Wasm-GC runtime for browsers and edge workers. */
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
  const resolved = await resolveBrowserWasmSource(unwrapped as WasmSource | undefined);
  if (isResponseLike(resolved)) {
    return instantiateWasmFromResponse(resolved);
  }
  return instantiateWasmFromResolved(resolved);
}

/**
 * Convenience helper instantiating a Wasm-GC runtime and creating one `Engine`.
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
