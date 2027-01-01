// Pure ES2022 public types for @latticelog/core (zero DOM or @types/node globals).

export type ErrorKind =
  | "Syntax"
  | "UnboundVariable"
  | "StratificationCycle"
  | "NonMonotoneLatticeRead"
  | "TypeMismatch"
  | "UnknownRelation"
  | "UnknownLattice"
  | "UnknownFunction"
  | "DuplicateDeclaration"
  | "DivisionByZero"
  | "IntegerOverflow"
  | "FloatNonFinite"
  | "InvalidJson"
  | "JsonPrecisionError"
  | "DecodeError"
  | "InvalidLatticeResult"
  | "ResourceLimitExceeded"
  | "EngineAborted"
  | "ProvenanceDisabled"
  | "EngineDisposed"
  | "WasmUnsupported"
  | "WasmInitRequired";

export type ErrorKindName = ErrorKind | (string & {});

export interface Span {
  readonly offset: number;
  readonly length: number;
  readonly line: number;
  readonly column: number;
}

export type ColType =
  | "Int"
  | "Float"
  | "Bool"
  | "Str"
  | "Set"
  | "Interval"
  | "Any";

export type LatticeKind =
  | "MinInt"
  | "MaxInt"
  | "MinFloat"
  | "MaxFloat"
  | "BoolOr"
  | "BoolAnd"
  | "SetUnion"
  | "Interval"
  | readonly ["Flat", ColType]
  | readonly ["Custom", string];

export interface RelSchema {
  readonly name: string;
  readonly id: number;
  readonly key_cols: ReadonlyArray<readonly [string, ColType]>;
  readonly lattice?: readonly [string, LatticeKind];
}

export interface StratumPlan {
  readonly stratum: number;
  readonly relations: ReadonlyArray<string>;
  readonly is_recursive: boolean;
  readonly rule_count: number;
}

export interface PlanSummary {
  readonly relations: ReadonlyArray<RelSchema>;
  readonly strata: ReadonlyArray<StratumPlan>;
  readonly rule_count: number;
  readonly fact_count: number;
  readonly indexes: ReadonlyArray<string>;
}

export interface RunStats {
  readonly iterations: number;
  readonly strata_evaluated: number;
  readonly total_facts: number;
  readonly arena_cells: number;
  readonly index_entries: number;
  readonly string_bytes: number;
  readonly proof_nodes: number;
  readonly widening_applied: number;
  readonly narrowing_applied: number;
}

export interface EngineConfig {
  readonly maxIterations?: number;
  readonly maxFacts?: number;
  readonly maxArenaCells?: number;
  readonly maxIndexEntries?: number;
  readonly maxStringBytes?: number;
  readonly maxProofNodes?: number;
  readonly widenDelay?: number;
  readonly narrowIterations?: number;
  readonly enableProvenance?: boolean;
  readonly widenThresholds?: ReadonlyArray<number | bigint | string>;
}

export interface CustomFnSpec {
  readonly name: string;
  readonly arity: number;
  readonly isMonotone: boolean;
}

export interface ValidateProgramOptions {
  readonly customLattices?: ReadonlyArray<string>;
  readonly customFns?: ReadonlyArray<CustomFnSpec>;
}

export interface DiagnosticItem {
  readonly code: string;
  readonly kind: ErrorKindName;
  readonly message: string;
  readonly diagnostic: string;
  readonly span?: Span;
  readonly source?: string;
  readonly hint?: string;
}

export interface RelDeclSpan {
  readonly name: string;
  readonly is_lattice: boolean;
  readonly span: Span;
  readonly name_span: Span;
}

export interface DiagnosticReport {
  readonly plan?: PlanSummary;
  readonly diagnostics: ReadonlyArray<DiagnosticItem>;
  readonly decl_spans: ReadonlyArray<RelDeclSpan>;
}

export type IntEncoding = "bigint" | "number" | "string" | "tagged";

export interface QueryOptions {
  readonly intEncoding?: IntEncoding;
  readonly colEncodings?: Readonly<Record<string, IntEncoding>>;
}

export interface LoadJsonRowsOptions {
  readonly strictKeys?: boolean;
}

export interface LoadJsonDocOptions {
  readonly prefix?: string;
  readonly maxDepth?: number;
}

export interface KeyOptions {
  readonly strictKeys?: boolean;
}

/**
 * Canonical `ShredSpec` v1 path navigation step (tagged by `op`; strict keys).
 */
export type ShredStep =
  | { readonly op: "field"; readonly name: string }
  | { readonly op: "index"; readonly index: number }
  | { readonly op: "eachElem" }
  | { readonly op: "eachElemIndexed"; readonly bind: string }
  | { readonly op: "eachEntry"; readonly bind: string };

/**
 * Canonical `ShredSpec` v1 column/binding expression (tagged by `op`; strict keys).
 * `SelfVal` uses canonical tag `"self"`; `coalesce` requires >= 1 candidate (`depth <= 64`,
 * per-expression nodes `<= 4,096`, spec-wide expression nodes `<= 65,536`).
 */
export type ShredExpr =
  | { readonly op: "self" }
  | { readonly op: "field"; readonly name: string }
  | { readonly op: "path"; readonly segments: ReadonlyArray<string> }
  | { readonly op: "ctx"; readonly name: string }
  | { readonly op: "const"; readonly value: unknown }
  | { readonly op: "coalesce"; readonly exprs: ReadonlyArray<ShredExpr> };

/**
 * Canonical `ShredSpec` v1 extraction rule (strict keys; explicit `null` rejected with `E013`).
 * `bind` is an ordered array of `[name, expr]` pairs; rule tree nesting is bounded by depth `<= 64`
 * and total rules `<= 4,096` (`E017 ResourceLimitExceeded`).
 */
export interface ShredRule {
  readonly path?: ReadonlyArray<ShredStep>;
  readonly rel?: string;
  readonly cols?: ReadonlyArray<ShredExpr>;
  readonly bind?: ReadonlyArray<readonly [string, ShredExpr]>;
  readonly children?: ReadonlyArray<ShredRule>;
  readonly optional?: boolean;
}

/**
 * Canonical `ShredSpec` v1 top-level wire object shared across `@latticelog/core` and `latticelog-mcp`.
 * `maxDepth`, when specified, must be a positive `Int32` (`1..2147483647`, default `256`).
 */
export interface ShredSpec {
  readonly rules: ReadonlyArray<ShredRule>;
  readonly maxDepth?: number;
}

export interface ProofHead {
  readonly rel: string;
  readonly key: ReadonlyArray<unknown>;
  readonly value?: unknown;
}

export interface ProofAggregate {
  readonly op: string;
  readonly rel: string;
  readonly group_key?: ReadonlyArray<unknown>;
  readonly matched_count?: number;
  readonly result: unknown;
}

export type ProofNode =
  | {
      readonly type: "EdbFact";
      readonly rel: string;
      readonly key: ReadonlyArray<unknown>;
      readonly value?: unknown;
      readonly epoch?: number;
    }
  | {
      readonly type: "RuleDerivation";
      readonly rule_id: number;
      readonly rule_name?: string;
      readonly head: ProofHead;
      readonly premises: ReadonlyArray<number>;
      readonly negations?: ReadonlyArray<number>;
      readonly aggregates?: ReadonlyArray<ProofAggregate>;
    }
  | {
      readonly type: "LatticeJoin";
      readonly rel: string;
      readonly key: ReadonlyArray<unknown>;
      readonly value: unknown;
      readonly inputs: ReadonlyArray<number>;
    }
  | {
      readonly type: "Widened";
      readonly rel: string;
      readonly key: ReadonlyArray<unknown>;
      readonly prev_node: number;
      readonly trigger_node: number;
      readonly prev_value: unknown;
      readonly trigger_value: unknown;
      readonly joined_value: unknown;
      readonly widened_value: unknown;
      readonly upgrades_count: number;
      readonly threshold_k: number;
    }
  | {
      readonly type: "Narrowed";
      readonly rel: string;
      readonly key: ReadonlyArray<unknown>;
      readonly prior_node: number;
      readonly rhs_node: number;
      readonly prior_value: unknown;
      readonly rhs_value: unknown;
      readonly narrowed_value: unknown;
      readonly step: number;
    }
  | {
      readonly type: "NegatedAbsence";
      readonly rel: string;
      readonly key_pattern: ReadonlyArray<unknown>;
      readonly val_pattern?: unknown;
      readonly stratum?: number;
      readonly epoch?: number;
      readonly reason?: string;
      readonly expected?: unknown;
      readonly actual?: unknown;
    };

export interface ProofDag {
  readonly version: number;
  readonly root: number;
  readonly nodes: Readonly<Record<string, ProofNode>>;
}
