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
  fetchWasmBytes,
  instantiateWasmFromResolved,
  isBufferSource,
  isCompiledWasmModule,
  isResponseLike,
  isUrlLike,
  supportsWasmRuntime,
} from "./wasm-shared.js";

async function resolveBrowserWasmSource(source?: WasmSource): Promise<unknown> {
  if (source === undefined) {
    const UrlCtor = (globalThis as unknown as { URL?: new (s: string, base: string) => { href: string } }).URL;
    if (typeof UrlCtor !== "function") {
      throw makeBridgeValidationError(
        "E015",
        "DecodeError",
        "URL constructor unavailable; pass an explicit ArrayBuffer, Uint8Array, or WebAssembly.Module to loadWasmRuntime()",
      );
    }
    const url = new UrlCtor("./latticelog_core.wasm", import.meta.url);
    return fetchWasmBytes(url.href);
  }
  if (isCompiledWasmModule(source) || isBufferSource(source)) {
    return source;
  }
  if (isResponseLike(source)) {
    return source.arrayBuffer();
  }
  if (isUrlLike(source)) {
    return fetchWasmBytes(source.href);
  }
  if (typeof source === "string") {
    return fetchWasmBytes(source);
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
  assertWasmRuntimeSupported();
  const resolved = await resolveBrowserWasmSource(source);
  return instantiateWasmFromResolved(resolved);
}

/** Convenience helper instantiating a Wasm-GC runtime and creating one `Engine`. */
export async function createWasmEngine(
  config?: EngineConfig,
  source?: WasmSource,
): Promise<Engine> {
  const rt = await loadWasmRuntime(source);
  return rt.createEngine(config);
}

export { DatalogError, SharedEngine as Engine, supportsWasmRuntime };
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
} from "./types.js";
