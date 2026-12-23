/// <reference lib="esnext.disposable" />

import type { ShredSpec } from './shred.js';
import {
  LatticeError,
  type BackendKind,
  type EngineConfig,
  type FfiRuntime,
  type KeyOptions,
  type LatticeErrorPayload,
  type LoadDocOptions,
  type LoadRowsOptions,
  type PlanSummary,
  type ProofDag,
  type QueryOptions,
  type RunStats,
} from './types.js';

interface ErrEnvelope {
  readonly ok: false;
  readonly error: LatticeErrorPayload;
}

interface OkHandleEnvelope {
  readonly ok: true;
  readonly handle: number;
}

interface OkPlanEnvelope {
  readonly ok: true;
  readonly plan: PlanSummary;
}

interface OkStatsEnvelope {
  readonly ok: true;
  readonly stats: RunStats;
}

interface OkInsertedEnvelope {
  readonly ok: true;
  readonly inserted: number;
}

interface OkRootIdEnvelope {
  readonly ok: true;
  readonly rootId: string;
}

interface OkRetractedEnvelope {
  readonly ok: true;
  readonly retracted: boolean;
}

interface OkAbortedEnvelope {
  readonly ok: true;
  readonly aborted: boolean;
}

interface OkUnitEnvelope {
  readonly ok: true;
}

type CleanupHeld = {
  readonly runtime: FfiRuntime;
  readonly handle: number;
};

const DISPOSE_SYMBOL: typeof Symbol.dispose = (
  (Symbol as unknown as { dispose?: symbol }).dispose ??
  Symbol.for('Symbol.dispose')
) as typeof Symbol.dispose;

const engineFinalizer: FinalizationRegistry<CleanupHeld> | null =
  typeof FinalizationRegistry === 'function'
    ? new FinalizationRegistry<CleanupHeld>((held) => {
        held.runtime.abi_engine_close(held.handle);
      })
    : null;

function serializeJsonValue(value: unknown): string {
  if (typeof value === 'string') {
    return value;
  }
  if (value === undefined) {
    return 'null';
  }
  return (
    JSON.stringify(value, (_k, v) =>
      typeof v === 'bigint' ? v.toString() : v,
    ) ?? 'null'
  );
}

function serializeConfig(config?: EngineConfig): string {
  if (config === undefined) {
    return '{}';
  }
  return (
    JSON.stringify(config, (_k, v) =>
      typeof v === 'bigint' ? v.toString() : v,
    ) ?? 'null'
  );
}

function serializeQueryOptions(options?: QueryOptions): string {
  if (options === undefined) {
    return '{}';
  }
  return JSON.stringify(options) ?? 'null';
}

function parseEnvelope<T extends { readonly ok: true }>(raw: string): T {
  const parsed = JSON.parse(raw) as T | ErrEnvelope;
  if (!parsed || parsed.ok !== true) {
    const errPayload = (parsed as ErrEnvelope | null)?.error;
    if (errPayload && typeof errPayload.code === 'string') {
      throw new LatticeError(errPayload);
    }
    throw new LatticeError({
      code: 'E_FFI',
      kind: 'Unknown',
      message: `Unexpected FFI response: ${raw.slice(0, 200)}`,
      diagnostic: `error[E_FFI]: Unexpected FFI response: ${raw.slice(0, 200)}`,
    });
  }
  return parsed;
}

function throwClosedError(method: string): never {
  throw new LatticeError({
    code: 'E_CLOSED',
    kind: 'EngineClosed',
    message: `Cannot call ${method}() on a closed LatticeEngine`,
    diagnostic: `error[E_CLOSED]: Cannot call ${method}() on a closed LatticeEngine\n  = hint: Avoid using an engine handle after close() or Symbol.dispose.`,
    hint: 'Avoid using an engine handle after close() or Symbol.dispose.',
  });
}

/** Validates a Datalog program statically against a specific `FfiRuntime`. */
export function validateProgramWithRuntime(
  runtime: FfiRuntime,
  dsl: string,
): PlanSummary {
  const res = parseEnvelope<OkPlanEnvelope>(
    runtime.abi_validate_program(String(dsl)),
  );
  return res.plan;
}

/**
 * Stateful Lattice Datalog engine backed by either the default synchronous JS ESM
 * backend or an explicitly instantiated Wasm-GC runtime.
 */
export class CoreLatticeEngine implements Disposable {
  private readonly _runtime: FfiRuntime;
  private readonly _backend: BackendKind;
  private _handle: number;
  private _token: object | null;

  protected constructor(
    runtime: FfiRuntime,
    backend: BackendKind,
    config?: EngineConfig,
    existingHandle?: number,
  ) {
    this._runtime = runtime;
    this._backend = backend;
    if (existingHandle !== undefined) {
      this._handle = existingHandle;
    } else {
      const res = parseEnvelope<OkHandleEnvelope>(
        runtime.abi_engine_new(serializeConfig(config)),
      );
      this._handle = res.handle;
    }
    this._token = {};
    if (engineFinalizer) {
      engineFinalizer.register(
        this,
        { runtime: this._runtime, handle: this._handle },
        this._token,
      );
    }
  }

  /** @internal */
  static _createWithRuntime(
    runtime: FfiRuntime,
    backend: BackendKind,
    config?: EngineConfig,
  ): CoreLatticeEngine {
    return new CoreLatticeEngine(runtime, backend, config);
  }

  /** Active execution backend (`"js"` or `"wasm-gc"`). */
  get backend(): BackendKind {
    return this._backend;
  }

  /** Whether this engine handle has been closed. */
  get closed(): boolean {
    return this._handle === 0;
  }

  private _requireHandle(method: string): number {
    if (this._handle === 0) {
      throwClosedError(method);
    }
    return this._handle;
  }

  /** Parses, checks (including E006 loop-safety), compiles, and loads a Datalog program. */
  loadProgram(dsl: string): void {
    const h = this._requireHandle('loadProgram');
    parseEnvelope<OkUnitEnvelope>(
      this._runtime.abi_engine_load_program(h, String(dsl)),
    );
  }

  /**
   * Ingests structured JSON row objects (`[{...}]`) into relation `rel`.
   * Accepts either a pre-serialized RFC 8259 JSON string or a JS array of objects.
   */
  loadJsonRows(
    rel: string,
    rows: string | ReadonlyArray<unknown>,
    options?: LoadRowsOptions,
  ): number {
    const h = this._requireHandle('loadJsonRows');
    const strictKeys = options?.strictKeys ? 1 : 0;
    const res = parseEnvelope<OkInsertedEnvelope>(
      this._runtime.abi_engine_load_json_rows(
        h,
        String(rel),
        serializeJsonValue(rows),
        strictKeys,
      ),
    );
    return res.inserted;
  }

  /**
   * Selectively shreds an arbitrary nested JSON document into Datalog tables
   * according to `spec`. Both `data` and `spec` accept raw JSON strings or objects.
   */
  loadJsonShred(data: string | unknown, spec: string | ShredSpec): number {
    const h = this._requireHandle('loadJsonShred');
    const res = parseEnvelope<OkInsertedEnvelope>(
      this._runtime.abi_engine_load_json_shred(
        h,
        serializeJsonValue(data),
        serializeJsonValue(spec),
      ),
    );
    return res.inserted;
  }

  /**
   * Loads a lossless 4-table JSON document graph (`<prefix>j_node`, `<prefix>j_prop`, `<prefix>j_elem`, `<prefix>j_val`)
   * and returns the root node ID as an exact decimal `Int64` string.
   */
  loadJsonDoc(doc: string | unknown, options?: LoadDocOptions): string {
    const h = this._requireHandle('loadJsonDoc');
    const prefix = options?.prefix ?? '';
    const maxDepth = options?.maxDepth ?? 256;
    if (
      typeof maxDepth !== 'number' ||
      !Number.isInteger(maxDepth) ||
      maxDepth < -2147483648 ||
      maxDepth > 2147483647
    ) {
      throw new LatticeError({
        code: 'E014',
        kind: 'JsonPrecisionError',
        message: `loadJsonDoc maxDepth must be a 32-bit signed integer, got ${String(maxDepth)}`,
        diagnostic: `error[E014]: loadJsonDoc maxDepth must be a 32-bit signed integer, got ${String(maxDepth)}`,
      });
    }
    const res = parseEnvelope<OkRootIdEnvelope>(
      this._runtime.abi_engine_load_json_doc(
        h,
        serializeJsonValue(doc),
        String(prefix),
        maxDepth,
      ),
    );
    return res.rootId;
  }

  /**
   * Retracts an EDB fact by primary key (`[...]` or `{...}`) from relation `rel`.
   * Returns `true` if a matching fact was present and removed.
   */
  retractKey(
    rel: string,
    key: string | unknown,
    options?: KeyOptions,
  ): boolean {
    const h = this._requireHandle('retractKey');
    const strictKeys = options?.strictKeys ? 1 : 0;
    const res = parseEnvelope<OkRetractedEnvelope>(
      this._runtime.abi_engine_retract_key_json(
        h,
        String(rel),
        serializeJsonValue(key),
        strictKeys,
      ),
    );
    return res.retracted;
  }

  /** Runs monotone semi-naive fixed-point evaluation and returns telemetry stats. */
  run(): RunStats {
    const h = this._requireHandle('run');
    const res = parseEnvelope<OkStatsEnvelope>(this._runtime.abi_engine_run(h));
    return res.stats;
  }

  /**
   * Hot-path query returning the raw JSON array string `[...]` directly from the
   * engine without re-parsing or re-stringifying.
   */
  queryJsonRaw(rel: string, options?: QueryOptions): string {
    const h = this._requireHandle('queryJsonRaw');
    const raw = this._runtime.abi_engine_query_json(
      h,
      String(rel),
      serializeQueryOptions(options),
    );
    if (raw.charCodeAt(0) === 91 /* '[' */) {
      return raw;
    }
    parseEnvelope<OkUnitEnvelope>(raw);
    return raw;
  }

  /** Queries all tuples of relation `rel` as parsed JSON row objects. */
  query<T = Record<string, unknown>>(
    rel: string,
    options?: QueryOptions,
  ): T[] {
    return JSON.parse(this.queryJsonRaw(rel, options)) as T[];
  }

  /**
   * Exports raw Why-Provenance DAG JSON for a primary key, or `null` when absent.
   * Avoids parsing when forwarding directly over HTTP/IPC/MCP.
   */
  explainJsonRaw(
    rel: string,
    key: string | unknown,
    options?: KeyOptions,
  ): string | null {
    const h = this._requireHandle('explainJsonRaw');
    const strictKeys = options?.strictKeys ? 1 : 0;
    const raw = this._runtime.abi_engine_explain_json(
      h,
      String(rel),
      serializeJsonValue(key),
      strictKeys,
    );
    if (raw === 'null') {
      return null;
    }
    if (!raw.startsWith('{"version":')) {
      const parsed = JSON.parse(raw) as ErrEnvelope | ProofDag;
      if (parsed && 'ok' in parsed && parsed.ok === false && parsed.error) {
        throw new LatticeError(parsed.error);
      }
    }
    return raw;
  }

  /** Exports a flat deduplicated Why-Provenance `ProofDag` for a primary key, or `null` when absent. */
  explain(
    rel: string,
    key: string | unknown,
    options?: KeyOptions,
  ): ProofDag | null {
    const raw = this.explainJsonRaw(rel, key, options);
    if (raw === null) {
      return null;
    }
    const parsed = JSON.parse(raw) as ProofDag | ErrEnvelope;
    if (parsed && 'ok' in parsed && parsed.ok === false) {
      throw new LatticeError(parsed.error);
    }
    return parsed as ProofDag;
  }

  /** Returns the compiled query plan summary (relations, strata, indexes). */
  explainPlan(): PlanSummary {
    const h = this._requireHandle('explainPlan');
    const res = parseEnvelope<OkPlanEnvelope>(
      this._runtime.abi_engine_explain_plan(h),
    );
    return res.plan;
  }

  /** Returns the latest execution telemetry snapshot. */
  stats(): RunStats {
    const h = this._requireHandle('stats');
    const res = parseEnvelope<OkStatsEnvelope>(
      this._runtime.abi_engine_stats(h),
    );
    return res.stats;
  }

  /** Returns whether the engine is locked in an aborted state after a runtime error. */
  isAborted(): boolean {
    const h = this._requireHandle('isAborted');
    const res = parseEnvelope<OkAbortedEnvelope>(
      this._runtime.abi_engine_is_aborted(h),
    );
    return res.aborted;
  }

  /** Clears derived tables and lifts any aborted lock while preserving EDB facts. */
  clearDerived(): void {
    const h = this._requireHandle('clearDerived');
    parseEnvelope<OkUnitEnvelope>(this._runtime.abi_engine_clear_derived(h));
  }

  /** Clears all schemas, rules, facts, proofs, and aborted state while preserving `EngineConfig`. */
  reset(): void {
    const h = this._requireHandle('reset');
    parseEnvelope<OkUnitEnvelope>(this._runtime.abi_engine_reset(h));
  }

  /** @internal */
  protected _forkRawHandle(): number {
    const h = this._requireHandle('fork');
    const res = parseEnvelope<OkHandleEnvelope>(
      this._runtime.abi_engine_fork(h),
    );
    return res.handle;
  }

  /** Deep-clones this engine for isolated counterfactual What-If evaluation. */
  fork(): CoreLatticeEngine {
    return new CoreLatticeEngine(
      this._runtime,
      this._backend,
      undefined,
      this._forkRawHandle(),
    );
  }

  /** Releases the underlying FFI engine handle (idempotent). */
  close(): void {
    const h = this._handle;
    if (h === 0) {
      return;
    }
    this._handle = 0;
    if (engineFinalizer && this._token !== null) {
      engineFinalizer.unregister(this._token);
    }
    this._token = null;
    this._runtime.abi_engine_close(h);
  }

  /** Explicit Resource Management (`using engine = new LatticeEngine()`). */
  [DISPOSE_SYMBOL](): void {
    this.close();
  }
}
