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
  fetchWasmBytes,
  instantiateWasmFromResolved,
  isBufferSource,
  isCompiledWasmModule,
  isResponseLike,
  isUrlLike,
  supportsWasmRuntime,
} from "./wasm-shared.js";

async function readNodeFile(pathOrFileUrl: unknown): Promise<Uint8Array> {
  const fsModName = "node:fs/promises";
  const fs = (await import(fsModName)) as {
    readFile(p: unknown): Promise<Uint8Array>;
  };
  return fs.readFile(pathOrFileUrl);
}

async function resolveNodeWasmSource(source?: WasmSource): Promise<unknown> {
  if (source === undefined) {
    const UrlCtor = (globalThis as unknown as { URL: new (s: string, base: string) => { href: string } }).URL;
    return readNodeFile(new UrlCtor("./latticelog_core.wasm", import.meta.url));
  }
  if (isCompiledWasmModule(source) || isBufferSource(source)) {
    return source;
  }
  if (isResponseLike(source)) {
    return source.arrayBuffer();
  }
  if (isUrlLike(source)) {
    if (source.protocol === "http:" || source.protocol === "https:") {
      return fetchWasmBytes(source.href);
    }
    return readNodeFile(source);
  }
  if (typeof source === "string") {
    if (source.startsWith("http://") || source.startsWith("https://")) {
      return fetchWasmBytes(source);
    }
    if (source.startsWith("file://")) {
      const UrlCtor = (globalThis as unknown as { URL: new (s: string) => unknown }).URL;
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
  assertWasmRuntimeSupported();
  const resolved = await resolveNodeWasmSource(source);
  return instantiateWasmFromResolved(resolved);
}

/** Convenience helper instantiating a Wasm-GC runtime in Node.js and creating one `Engine`. */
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
