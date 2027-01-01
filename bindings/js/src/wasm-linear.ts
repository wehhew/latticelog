// Type-declaration entry emitting pure ES2022 `./dist/wasm-linear.d.ts` (zero DOM or @types/node globals).

import type { EngineConfig } from "./types.js";
import type { Engine } from "./engine.js";
import type { WasmLinearRuntime, WasmSource } from "./wasm-linear-shared.js";

export declare function supportsWasmLinearRuntime(): boolean;
export declare function loadWasmLinearRuntime(
  source?: WasmSource,
): Promise<WasmLinearRuntime>;
export declare function createWasmLinearEngine(
  config?: EngineConfig,
  source?: WasmSource,
): Promise<Engine>;

export { DatalogError, Engine } from "./engine.js";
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
  DiagnosticItem,
  DiagnosticReport,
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
  RelDeclSpan,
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
