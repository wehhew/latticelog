import * as jsFfi from '#latticelog-ffi-js';
import { CoreLatticeEngine, validateProgramWithRuntime } from './engine.js';
import type { EngineConfig, PlanSummary } from './types.js';

/** Underlying `wehhew/latticelog` core version (`0.2.2`). */
export const VERSION: string = '0.2.2';

let pendingForkHandle: number | undefined;

/**
 * Synchronous, zero-dependency Lattice Datalog engine backed by the compiled
 * pure-JS ESM kernel. Works identically in Node.js, Bun, Deno, Cloudflare Workers,
 * and every modern browser without async initialization.
 */
export class LatticeEngine extends CoreLatticeEngine {
  constructor(config?: EngineConfig) {
    if (pendingForkHandle !== undefined) {
      const h = pendingForkHandle;
      pendingForkHandle = undefined;
      super(jsFfi, 'js', undefined, h);
    } else {
      super(jsFfi, 'js', config);
    }
  }

  /** Deep-clones this engine for isolated counterfactual What-If evaluation. */
  override fork(): LatticeEngine {
    pendingForkHandle = this._forkRawHandle();
    try {
      return new LatticeEngine();
    } finally {
      pendingForkHandle = undefined;
    }
  }
}

/**
 * Statically validates a Datalog program (syntax, types, stratification, and
 * E006 loop-safety) and returns its compiled `PlanSummary`.
 */
export function validateProgram(dsl: string): PlanSummary {
  return validateProgramWithRuntime(jsFfi, dsl);
}

/** Returns the number of live engine handles held by the default JS ESM backend. */
export function activeHandles(): number {
  return jsFfi.abi_active_handles();
}

export { LatticeError } from './types.js';
export type {
  AggProofSummary,
  BackendKind,
  ColSchema,
  CustomValue,
  EdbFactProofNode,
  EngineConfig,
  ErrorKind,
  FfiRuntime,
  IntervalValue,
  JsonIntEncoding,
  KeyOptions,
  LatticeErrorPayload,
  LatticeJoinProofNode,
  LatticeSchema,
  LoadDocOptions,
  LoadRowsOptions,
  NarrowedProofNode,
  NegatedAbsenceProofNode,
  PlanSummary,
  ProofDag,
  ProofNode,
  ProofValue,
  QueryOptions,
  RelSchema,
  RuleDerivationProofNode,
  RunStats,
  Span,
  StratumPlan,
  TopValue,
  WidenedProofNode,
} from './types.js';
export type {
  ShredConstValue,
  ShredExpr,
  ShredRule,
  ShredSpec,
  ShredStep,
} from './shred.js';
