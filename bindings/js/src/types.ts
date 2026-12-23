/** Machine-readable error categories returned by `latticelog`. */
export type ErrorKind =
  | 'Syntax'
  | 'UnboundVariable'
  | 'StratificationCycle'
  | 'NonMonotoneLatticeRead'
  | 'TypeMismatch'
  | 'UnknownRelation'
  | 'UnknownLattice'
  | 'UnknownFunction'
  | 'DuplicateDeclaration'
  | 'DivisionByZero'
  | 'IntegerOverflow'
  | 'FloatNonFinite'
  | 'InvalidJson'
  | 'JsonPrecisionError'
  | 'DecodeError'
  | 'InvalidLatticeResult'
  | 'ResourceLimitExceeded'
  | 'EngineAborted'
  | 'ProvenanceDisabled'
  | 'EngineClosed'
  | 'Unknown'
  | (string & {});

/** Source span in a Datalog program or bounded JSON excerpt. */
export interface Span {
  readonly offset: number;
  readonly length: number;
  readonly line: number;
  readonly column: number;
}

/** Structured diagnostic payload emitted across the FFI error envelope. */
export interface LatticeErrorPayload {
  readonly code: string;
  readonly kind: ErrorKind;
  readonly message: string;
  readonly diagnostic: string;
  readonly hint?: string;
  readonly span?: Span;
}

/** Structured error thrown by all `@latticelog/core` APIs. */
export class LatticeError extends Error {
  readonly code: string;
  readonly kind: ErrorKind;
  readonly diagnostic: string;
  readonly hint?: string;
  readonly span?: Span;

  constructor(payload: LatticeErrorPayload) {
    super(payload.message);
    this.name = 'LatticeError';
    this.code = payload.code;
    this.kind = payload.kind;
    this.diagnostic = payload.diagnostic;
    if (payload.hint !== undefined) {
      this.hint = payload.hint;
    }
    if (payload.span !== undefined) {
      this.span = payload.span;
    }
    Object.setPrototypeOf(this, new.target.prototype);
  }
}

/** Integer JSON encoding strategy for `query()` and `queryJsonRaw()`. */
export type JsonIntEncoding = 'string' | 'number';

/** Hard resource budgets, widening/narrowing controls, and provenance toggle. */
export interface EngineConfig {
  /** Maximum total fixpoint rounds allowed in a single `run()` call (default `10000`). */
  maxIterations?: number;
  /** Maximum live distinct primary-key facts across all tables (default `1000000`). */
  maxFacts?: number;
  /** Shared arena cell budget across pools and SoA pages (default `4000000`). */
  maxArenaCells?: number;
  /** Cap on primary-key and secondary hash index entries (default `4000000`). */
  maxIndexEntries?: number;
  /** Maximum total UTF-16 byte size of interned strings (default `32000000`). */
  maxStringBytes?: number;
  /** Maximum provenance nodes allocated when `enableProvenance` is true (default `1000000`). */
  maxProofNodes?: number;
  /** Per-key lattice upgrades before widening fires inside recursive strata (default `3`). */
  widenDelay?: number;
  /** Descending narrowing iterations per widened stratum (`0` disables narrowing, default `0`). */
  narrowIterations?: number;
  /** Record Why-Provenance derivation DAGs for `explain()` (default `false`). */
  enableProvenance?: boolean;
  /** Sorted widening thresholds applied to built-in `Interval` widening (exact Int64). */
  widenThresholds?: ReadonlyArray<number | bigint | string>;
}

/** Execution telemetry and resource usage snapshot returned by `run()` and `stats()`. */
export interface RunStats {
  readonly iterations: number;
  readonly totalFacts: number;
  readonly wideningApplied: number;
  readonly narrowingApplied: number;
  readonly strataEvaluated: number;
  readonly indexEntries: number;
  readonly arenaCells: number;
  readonly stringBytes: number;
  readonly proofNodes: number;
}

/** Relation key column schema entry. */
export interface ColSchema {
  readonly name: string;
  readonly type: string;
}

/** Lattice value column schema entry. */
export interface LatticeSchema {
  readonly name: string;
  readonly kind: string;
}

/** Compiled relation schema inside `PlanSummary`. */
export interface RelSchema {
  readonly name: string;
  readonly id: number;
  readonly keyCols: ReadonlyArray<ColSchema>;
  readonly lattice: LatticeSchema | null;
}

/** Compiled SCC stratum summary inside `PlanSummary`. */
export interface StratumPlan {
  readonly stratum: number;
  readonly relations: ReadonlyArray<string>;
  readonly isRecursive: boolean;
  readonly ruleCount: number;
}

/** Static validation and compiled execution plan summary. */
export interface PlanSummary {
  readonly relations: ReadonlyArray<RelSchema>;
  readonly strata: ReadonlyArray<StratumPlan>;
  readonly ruleCount: number;
  readonly factCount: number;
  readonly indexes: ReadonlyArray<string>;
}

/** Options for `query()` and `queryJsonRaw()`. */
export interface QueryOptions {
  /** Default integer encoding (`"string"` is lossless for 64-bit integers; `"number"` checks `±(2^53 - 1)`). */
  intEncoding?: JsonIntEncoding;
  /** Per-column integer encoding overrides. */
  colEncodings?: Readonly<Record<string, JsonIntEncoding>>;
}

/** Options for `loadJsonRows()`. */
export interface LoadRowsOptions {
  /** Reject unknown object keys with `E013` when `true` (default `false`). */
  strictKeys?: boolean;
}

/** Options for `loadJsonDoc()`. */
export interface LoadDocOptions {
  /** Prefix prepended to the 4 document-graph tables (`j_node`, `j_prop`, `j_elem`, `j_val`). */
  prefix?: string;
  /** Explicit iterative nesting depth limit (must be positive, default `256`). */
  maxDepth?: number;
}

/** Options for `retractKey()`, `explain()`, and `explainJsonRaw()`. */
export interface KeyOptions {
  /** Reject unknown object keys when `key` is an object (default `false`). */
  strictKeys?: boolean;
}

/** Canonical JSON sentinel for `Interval` values. */
export interface IntervalValue {
  readonly $interval:
    | 'empty'
    | {
        readonly lo: string | number | null;
        readonly hi: string | number | null;
      };
}

/** Canonical JSON sentinel for `Top` (`Flat<T>` conflict) values. */
export interface TopValue {
  readonly $top: true;
}

/** Canonical JSON sentinel for `Custom` lattice values. */
export interface CustomValue {
  readonly $custom: number;
  readonly payload: string;
}

/** Canonical JSON representation of any `latticelog` value inside Proof DAGs and queries. */
export type ProofValue =
  | string
  | number
  | boolean
  | null
  | ReadonlyArray<ProofValue>
  | IntervalValue
  | TopValue
  | CustomValue;

/** Aggregate evaluation summary inside a `RuleDerivation` proof node. */
export interface AggProofSummary {
  readonly op: string;
  readonly rel: string;
  readonly group_key: ReadonlyArray<ProofValue>;
  readonly matched_count: number;
  readonly result: ProofValue;
}

export interface EdbFactProofNode {
  readonly type: 'EdbFact';
  readonly rel: string;
  readonly key: ReadonlyArray<ProofValue>;
  readonly value?: ProofValue;
  readonly epoch: number;
}

export interface RuleDerivationProofNode {
  readonly type: 'RuleDerivation';
  readonly rule_id: number;
  readonly rule_name: string;
  readonly head: {
    readonly rel: string;
    readonly key: ReadonlyArray<ProofValue>;
    readonly value?: ProofValue;
  };
  readonly premises: ReadonlyArray<number>;
  readonly negations: ReadonlyArray<number>;
  readonly aggregates: ReadonlyArray<AggProofSummary>;
}

export interface LatticeJoinProofNode {
  readonly type: 'LatticeJoin';
  readonly rel: string;
  readonly key: ReadonlyArray<ProofValue>;
  readonly value: ProofValue;
  readonly inputs: ReadonlyArray<number>;
}

export interface WidenedProofNode {
  readonly type: 'Widened';
  readonly rel: string;
  readonly key: ReadonlyArray<ProofValue>;
  readonly prev_node: number;
  readonly trigger_node: number;
  readonly prev_value: ProofValue;
  readonly trigger_value: ProofValue;
  readonly joined_value: ProofValue;
  readonly widened_value: ProofValue;
  readonly upgrades_count: number;
  readonly threshold_k: number;
}

export interface NarrowedProofNode {
  readonly type: 'Narrowed';
  readonly rel: string;
  readonly key: ReadonlyArray<ProofValue>;
  readonly prior_node: number;
  readonly rhs_node: number;
  readonly prior_value: ProofValue;
  readonly rhs_value: ProofValue;
  readonly narrowed_value: ProofValue;
  readonly step: number;
}

export interface NegatedAbsenceProofNode {
  readonly type: 'NegatedAbsence';
  readonly rel: string;
  readonly key_pattern: ReadonlyArray<ProofValue>;
  readonly val_pattern?: ProofValue;
  readonly stratum: number;
  readonly epoch: number;
  readonly reason: 'absent_in_stratum' | 'bottom_value' | 'value_mismatch';
  readonly expected?: ProofValue;
  readonly actual?: ProofValue;
}

/** Discriminated union of all 6 Why-Provenance proof node kinds. */
export type ProofNode =
  | EdbFactProofNode
  | RuleDerivationProofNode
  | LatticeJoinProofNode
  | WidenedProofNode
  | NarrowedProofNode
  | NegatedAbsenceProofNode;

/** Flat deduplicated Why-Provenance DAG returned by `explain()`. */
export interface ProofDag {
  readonly version: 1;
  readonly root: number;
  readonly nodes: Readonly<Record<string, ProofNode>>;
}

/** Execution backend identifier. */
export type BackendKind = 'js' | 'wasm-gc';

/** Low-level 19-function handle-table FFI ABI shared by JS ESM and Wasm-GC backends. */
export interface FfiRuntime {
  abi_version(): string;
  abi_validate_program(dsl: string): string;
  abi_active_handles(): number;
  abi_engine_new(configJson: string): string;
  abi_engine_fork(handle: number): string;
  abi_engine_close(handle: number): number;
  abi_engine_clear_derived(handle: number): string;
  abi_engine_reset(handle: number): string;
  abi_engine_is_aborted(handle: number): string;
  abi_engine_stats(handle: number): string;
  abi_engine_explain_plan(handle: number): string;
  abi_engine_load_program(handle: number, dsl: string): string;
  abi_engine_load_json_rows(
    handle: number,
    rel: string,
    rowsJson: string,
    strictKeys: number,
  ): string;
  abi_engine_load_json_shred(
    handle: number,
    dataJson: string,
    specJson: string,
  ): string;
  abi_engine_load_json_doc(
    handle: number,
    docJson: string,
    prefix: string,
    maxDepth: number,
  ): string;
  abi_engine_retract_key_json(
    handle: number,
    rel: string,
    keyJson: string,
    strictKeys: number,
  ): string;
  abi_engine_run(handle: number): string;
  abi_engine_query_json(
    handle: number,
    rel: string,
    optsJson: string,
  ): string;
  abi_engine_explain_json(
    handle: number,
    rel: string,
    keyJson: string,
    strictKeys: number,
  ): string;
}
