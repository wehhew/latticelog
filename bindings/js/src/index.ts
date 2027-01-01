import * as rawJsBridge from "./bridge-js.js";
import { createBridgeAdapter } from "./bridge-types.js";
import {
  DatalogError,
  Engine,
  registerDefaultBridge,
  validateProgramDiagnosticsWithBridge,
  validateProgramWithBridge,
  validateProgramWithOptionsBridge,
  versionWithBridge,
} from "./engine.js";
import type {
  DiagnosticReport,
  PlanSummary,
  ValidateProgramOptions,
} from "./types.js";

const jsBridge = createBridgeAdapter(rawJsBridge, "js");
registerDefaultBridge(jsBridge);

/** `@latticelog/core` npm package version string (may advance patch releases independently of `version()`). */
export const VERSION: string = "0.3.0";

/** Returns the underlying `wehhew/latticelog` MoonBit core engine version string. */
export function version(): string {
  return versionWithBridge(jsBridge);
}

/** Statically lexes, parses, typechecks, and E006-validates a Lattice Datalog program. */
export function validateProgram(src: string): PlanSummary {
  return validateProgramWithBridge(jsBridge, src);
}

/**
 * Statically validates a Lattice Datalog program with declared custom lattices
 * and custom functions (no runtime closures required).
 */
export function validateProgramWith(
  src: string,
  options?: ValidateProgramOptions,
): PlanSummary {
  return validateProgramWithOptionsBridge(jsBridge, src, options);
}

/**
 * Statically validates a Lattice Datalog program and collects deterministic
 * multi-diagnostics, optional `plan`, and relation declaration spans (`decl_spans`).
 */
export function validateProgramDiagnostics(
  src: string,
  options?: ValidateProgramOptions,
): DiagnosticReport {
  return validateProgramDiagnosticsWithBridge(jsBridge, src, options);
}

export { DatalogError, Engine };
export type { SerializedDatalogError } from "./errors.js";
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
