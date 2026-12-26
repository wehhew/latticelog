import * as rawJsBridge from "./bridge-js.js";
import { createBridgeAdapter } from "./bridge-types.js";
import {
  DatalogError,
  Engine,
  registerDefaultBridge,
  validateProgramWithBridge,
  versionWithBridge,
} from "./engine.js";
import type { PlanSummary } from "./types.js";

const jsBridge = createBridgeAdapter(rawJsBridge, "js");
registerDefaultBridge(jsBridge);

/** Package version string synchronized with `wehhew/latticelog`. */
export const VERSION: string = "0.2.2";

/** Returns the underlying `wehhew/latticelog` core engine version string. */
export function version(): string {
  return versionWithBridge(jsBridge);
}

/** Statically lexes, parses, typechecks, and E006-validates a Lattice Datalog program. */
export function validateProgram(src: string): PlanSummary {
  return validateProgramWithBridge(jsBridge, src);
}

export { DatalogError, Engine };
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
