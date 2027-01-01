import {
  type BridgeAdapter,
  type BridgeBackendKind,
  assertInt32Range,
  assertStringArg,
} from "./bridge-types.js";
import {
  DatalogError,
  type RawErrorEnvelope,
  fromBridgeError,
  makeBridgeValidationError,
} from "./errors.js";
import type {
  DiagnosticItem,
  DiagnosticReport,
  EngineConfig,
  IntEncoding,
  KeyOptions,
  LoadJsonDocOptions,
  LoadJsonRowsOptions,
  PlanSummary,
  ProofDag,
  QueryOptions,
  RelDeclSpan,
  RunStats,
  ShredSpec,
  ValidateProgramOptions,
} from "./types.js";
import { decodeTaggedValue, serializeDatalogJson } from "./values.js";

const INT32_MAX = 2_147_483_647;
const ENGINE_INTERNAL_BRAND = Symbol("latticelog.engine.internal");

interface HeldEngineHandle {
  readonly bridge: BridgeAdapter;
  readonly handle: number;
}

interface FinalizationRegistryLike<T> {
  register(target: object, heldValue: T, unregisterToken?: object): void;
  unregister(unregisterToken: object): boolean;
}

const FinalizationRegistryCtor = (
  globalThis as unknown as {
    FinalizationRegistry?: new <T>(
      cleanup: (heldValue: T) => void,
    ) => FinalizationRegistryLike<T>;
  }
).FinalizationRegistry;

const handleRegistry: FinalizationRegistryLike<HeldEngineHandle> | null =
  typeof FinalizationRegistryCtor === "function"
    ? new FinalizationRegistryCtor<HeldEngineHandle>((held) => {
        try {
          held.bridge.engineDispose(held.handle);
        } catch {
          // Best-effort GC cleanup; explicit dispose() is preferred.
        }
      })
    : null;

let defaultBridge: BridgeAdapter | null = null;

/** Internal hook called synchronously by `index.ts` (never imported by `wasm*` or `proof`). */
export function registerDefaultBridge(bridge: BridgeAdapter): void {
  defaultBridge = bridge;
}

function getDefaultBridge(): BridgeAdapter {
  if (defaultBridge === null) {
    throw makeBridgeValidationError(
      "E_WASM_INIT_REQUIRED",
      "WasmInitRequired",
      "No default JS bridge registered; import Engine from '@latticelog/core' or initialize asynchronously via createWasmEngine() / loadWasmRuntime() from '@latticelog/core/wasm'",
    );
  }
  return defaultBridge;
}

function parseEnvelope<T extends Record<string, unknown>>(rawJson: string): T {
  const parsed = JSON.parse(rawJson) as ({ ok: true } & T) | RawErrorEnvelope;
  if (!parsed || parsed.ok !== true) {
    throw fromBridgeError(parsed as RawErrorEnvelope);
  }
  return parsed;
}

function mapIntEncodingToBridge(enc: IntEncoding): "number" | "string" | "tagged" {
  if (enc === "bigint" || enc === "tagged") return "tagged";
  if (enc === "number" || enc === "string") return enc;
  throw makeBridgeValidationError(
    "E015",
    "DecodeError",
    `invalid intEncoding \`${String(enc)}\` (expected 'bigint', 'number', 'string', or 'tagged')`,
  );
}

function encodePayloadArg(value: unknown, argName: string): string {
  if (typeof value === "string") return value;
  if (value === undefined) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `missing required argument \`${argName}\``,
    );
  }
  return serializeDatalogJson(value);
}

export function validateProgramWithBridge(
  bridge: BridgeAdapter,
  src: string,
): PlanSummary {
  const env = parseEnvelope<{ plan: PlanSummary }>(
    bridge.validateProgram(assertStringArg(src, "src")),
  );
  return env.plan;
}

export function validateProgramWithOptionsBridge(
  bridge: BridgeAdapter,
  src: string,
  options?: ValidateProgramOptions,
): PlanSummary {
  const optionsJson =
    options === undefined ? "" : serializeDatalogJson(options);
  const env = parseEnvelope<{ plan: PlanSummary }>(
    bridge.validateProgramWith(assertStringArg(src, "src"), optionsJson),
  );
  return env.plan;
}

export function validateProgramDiagnosticsWithBridge(
  bridge: BridgeAdapter,
  src: string,
  options?: ValidateProgramOptions,
): DiagnosticReport {
  const optionsJson =
    options === undefined ? "" : serializeDatalogJson(options);
  const env = parseEnvelope<{
    plan?: PlanSummary;
    diagnostics: ReadonlyArray<DiagnosticItem>;
    decl_spans: ReadonlyArray<RelDeclSpan>;
  }>(
    bridge.validateProgramDiagnostics(assertStringArg(src, "src"), optionsJson),
  );
  return env.plan !== undefined
    ? {
        plan: env.plan,
        diagnostics: env.diagnostics,
        decl_spans: env.decl_spans,
      }
    : {
        diagnostics: env.diagnostics,
        decl_spans: env.decl_spans,
      };
}

export function versionWithBridge(bridge: BridgeAdapter): string {
  return bridge.version();
}

export function createEngineWithBridge(
  bridge: BridgeAdapter,
  config?: EngineConfig,
): Engine {
  const configJson =
    config === undefined ? "" : serializeDatalogJson(config);
  const env = parseEnvelope<{ handle: number }>(bridge.engineNew(configJson));
  return new Engine(
    config,
    ENGINE_INTERNAL_BRAND as unknown as undefined,
    bridge,
    env.handle,
  );
}

/**
 * Isolated Lattice Datalog engine handle supporting monotone fixed-point evaluation,
 * static E006 verification, `fork()` What-If simulation, and Why-Provenance Proof DAGs.
 *
 * Shared across both `@latticelog/core` (sync JS ESM) and `@latticelog/core/wasm`
 * (Wasm-GC), so `wasmEngine instanceof Engine === true`.
 */
export class Engine {
  #handle: number;
  readonly #bridge: BridgeAdapter;
  readonly #token: object;

  static {
    const sym = (Symbol as unknown as { dispose?: unknown }).dispose;
    if (typeof sym === "symbol") {
      (Engine.prototype as unknown as Record<symbol, () => void>)[sym] =
        Engine.prototype.dispose;
    }
  }

  constructor(
    config?: EngineConfig,
    internalBrand?: unknown,
    explicitBridge?: BridgeAdapter,
    existingHandle?: number,
  ) {
    if (
      internalBrand === ENGINE_INTERNAL_BRAND &&
      explicitBridge !== undefined &&
      existingHandle !== undefined
    ) {
      this.#bridge = explicitBridge;
      this.#handle = existingHandle;
    } else {
      const bridge = getDefaultBridge();
      const configJson =
        config === undefined ? "" : serializeDatalogJson(config);
      const env = parseEnvelope<{ handle: number }>(
        bridge.engineNew(configJson),
      );
      this.#bridge = bridge;
      this.#handle = env.handle;
    }
    this.#token = {};
    handleRegistry?.register(
      this,
      { bridge: this.#bridge, handle: this.#handle },
      this.#token,
    );
  }

  /** Active execution backend (`"js"`, `"wasm-gc"`, or `"wasm-linear"`). */
  get backend(): BridgeBackendKind {
    return this.#bridge.backend;
  }

  /** Returns `true` after `dispose()` has released this handle. */
  get isDisposed(): boolean {
    return this.#handle < 0;
  }

  #liveHandle(): number {
    if (this.#handle < 0) {
      throw makeBridgeValidationError(
        "E_DISPOSED",
        "EngineDisposed",
        "engine handle is invalid or already disposed",
      );
    }
    return this.#handle;
  }

  /** Idempotently releases the underlying engine handle. */
  dispose(): void {
    if (this.#handle < 0) return;
    const h = this.#handle;
    this.#handle = -1;
    handleRegistry?.unregister(this.#token);
    this.#bridge.engineDispose(h);
  }

  /** Loads and compiles a Lattice Datalog program into this engine. */
  loadProgram(src: string): void {
    parseEnvelope(
      this.#bridge.engineLoadProgram(
        this.#liveHandle(),
        assertStringArg(src, "src"),
      ),
    );
  }

  /** Atomically inserts one positional tuple `[...]` or named object `{...}` into `rel`. */
  addFact(rel: string, tuple: ReadonlyArray<unknown> | Record<string, unknown>): boolean {
    const h = this.#liveHandle();
    const json = serializeDatalogJson(tuple);
    const env = parseEnvelope<{ added: boolean }>(
      this.#bridge.engineAddFact(h, assertStringArg(rel, "rel"), json),
    );
    return env.added;
  }

  /** Atomically inserts a batch of positional tuples or named objects into `rel`. */
  addFacts(
    rel: string,
    tuples: ReadonlyArray<ReadonlyArray<unknown> | Record<string, unknown>>,
  ): number {
    const h = this.#liveHandle();
    if (!Array.isArray(tuples)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "addFacts expects an array of tuples",
      );
    }
    const json = serializeDatalogJson(tuples);
    const env = parseEnvelope<{ added: number }>(
      this.#bridge.engineAddFacts(h, assertStringArg(rel, "rel"), json),
    );
    return env.added;
  }

  /** Atomically loads structured JSON rows (object array or raw JSON string) into `rel`. */
  loadJsonRows(
    rel: string,
    rows: ReadonlyArray<Record<string, unknown>> | string,
    options?: LoadJsonRowsOptions,
  ): number {
    const h = this.#liveHandle();
    const rowsJson = encodePayloadArg(rows, "rows");
    const strictKeys = Boolean(options?.strictKeys ?? false);
    const env = parseEnvelope<{ added: number }>(
      this.#bridge.engineLoadJsonRows(
        h,
        assertStringArg(rel, "rel"),
        rowsJson,
        strictKeys,
      ),
    );
    return env.added;
  }

  /** Selectively shreds nested JSON data into Datalog relations via `spec`. */
  loadJsonShred(data: unknown, spec: ShredSpec | string): number {
    const h = this.#liveHandle();
    const dataJson = encodePayloadArg(data, "data");
    const specJson = encodePayloadArg(spec, "spec");
    const env = parseEnvelope<{ added: number }>(
      this.#bridge.engineLoadJsonShred(h, dataJson, specJson),
    );
    return env.added;
  }

  /** Losslessly ingests a JSON document into the 4-table document graph; returns decimal `rootId`. */
  loadJsonDoc(data: unknown, options?: LoadJsonDocOptions): string {
    const h = this.#liveHandle();
    const dataJson = encodePayloadArg(data, "data");
    const prefix = options?.prefix ?? "Doc";
    const maxDepth = options?.maxDepth ?? 64;
    assertStringArg(prefix, "prefix");
    assertInt32Range(maxDepth, "maxDepth", 1, INT32_MAX);
    const env = parseEnvelope<{ root_id: string }>(
      this.#bridge.engineLoadJsonDoc(h, dataJson, prefix, maxDepth),
    );
    return env.root_id;
  }

  /** Retracts an exact EDB tuple from `rel`. Safe to call while `isAborted()` is `true`. */
  retract(
    rel: string,
    tuple: ReadonlyArray<unknown> | Record<string, unknown>,
  ): boolean {
    const h = this.#liveHandle();
    const json = serializeDatalogJson(tuple);
    const env = parseEnvelope<{ retracted: boolean }>(
      this.#bridge.engineRetract(h, assertStringArg(rel, "rel"), json),
    );
    return env.retracted;
  }

  /** Retracts EDB facts matching a primary key from `rel`. Safe to call while `isAborted()` is `true`. */
  retractKey(
    rel: string,
    key: ReadonlyArray<unknown> | Record<string, unknown>,
    options?: KeyOptions,
  ): boolean {
    const h = this.#liveHandle();
    const json = serializeDatalogJson(key);
    const strictKeys = Boolean(options?.strictKeys ?? false);
    const env = parseEnvelope<{ retracted: boolean }>(
      this.#bridge.engineRetractKey(
        h,
        assertStringArg(rel, "rel"),
        json,
        strictKeys,
      ),
    );
    return env.retracted;
  }

  /** Runs monotone fixed-point evaluation to convergence and returns `RunStats`. */
  run(): RunStats {
    const env = parseEnvelope<{ stats: RunStats }>(
      this.#bridge.engineRun(this.#liveHandle()),
    );
    return env.stats;
  }

  #prepareQueryArgs(
    options: QueryOptions | undefined,
    defaultIntEncoding: IntEncoding,
  ): {
    bridgeEnc: "number" | "string" | "tagged";
    colEncodingsJson: string;
    decodedCols: Record<string, boolean>;
    defaultTagged: boolean;
  } {
    const intEncoding = options?.intEncoding ?? defaultIntEncoding;
    const bridgeEnc = mapIntEncodingToBridge(intEncoding);
    let colEncodingsJson = "";
    const decodedCols: Record<string, boolean> = Object.create(null) as Record<
      string,
      boolean
    >;
    const defaultTagged = bridgeEnc === "tagged";
    if (options?.colEncodings !== undefined) {
      if (
        typeof options.colEncodings !== "object" ||
        options.colEncodings === null ||
        Array.isArray(options.colEncodings)
      ) {
        throw makeBridgeValidationError(
          "E015",
          "DecodeError",
          "colEncodings must be a plain object mapping column names to encodings",
        );
      }
      const mapped: Record<string, string> = Object.create(null) as Record<
        string,
        string
      >;
      for (const [k, v] of Object.entries(options.colEncodings)) {
        const be = mapIntEncodingToBridge(v);
        mapped[k] = be;
        decodedCols[k] = be === "tagged";
      }
      colEncodingsJson = JSON.stringify(mapped);
    }
    return { bridgeEnc, colEncodingsJson, decodedCols, defaultTagged };
  }

  /** Queries all live rows in `rel` sorted canonically. Defaults to lossless `'bigint'` encoding. */
  query<Row extends Record<string, unknown> = Record<string, unknown>>(
    rel: string,
    options?: QueryOptions,
  ): Row[] {
    const h = this.#liveHandle();
    const { bridgeEnc, colEncodingsJson, decodedCols, defaultTagged } =
      this.#prepareQueryArgs(options, "bigint");
    const env = parseEnvelope<{ rows: Array<Record<string, unknown>> }>(
      this.#bridge.engineQuery(
        h,
        assertStringArg(rel, "rel"),
        bridgeEnc,
        colEncodingsJson,
      ),
    );
    const rows = env.rows;
    const anyTagged =
      defaultTagged || Object.values(decodedCols).some((flag) => flag);
    if (!anyTagged) {
      return rows as Row[];
    }
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i];
      const keys = Object.keys(row);
      for (let j = 0; j < keys.length; j += 1) {
        const col = keys[j];
        const useTagged = Object.hasOwn(decodedCols, col)
          ? decodedCols[col]
          : defaultTagged;
        if (useTagged) {
          row[col] = decodeTaggedValue(row[col]);
        }
      }
    }
    return rows as Row[];
  }

  /**
   * Queries all live rows in `rel` and returns the raw RFC 8259 JSON array string
   * directly from the bridge, skipping `JSON.parse()` and JS value hydration.
   * Defaults to lossless `'string'` integer encoding (matching core `Engine::query_json`).
   */
  queryJsonRaw(rel: string, options?: QueryOptions): string {
    const h = this.#liveHandle();
    const { bridgeEnc, colEncodingsJson } = this.#prepareQueryArgs(
      options,
      "string",
    );
    const raw = this.#bridge.engineQuery(
      h,
      assertStringArg(rel, "rel"),
      bridgeEnc,
      colEncodingsJson,
    );
    const okPrefix = '{"ok":true,"rows":';
    if (raw.startsWith(okPrefix) && raw.endsWith("}")) {
      return raw.slice(okPrefix.length, -1);
    }
    const env = parseEnvelope<{ rows: unknown }>(raw);
    return JSON.stringify(env.rows);
  }

  /** Exports the Why-Provenance Proof DAG for `key` in `rel` (or `null` if absent). */
  explain(
    rel: string,
    key: ReadonlyArray<unknown> | Record<string, unknown>,
    options?: KeyOptions,
  ): ProofDag | null {
    const h = this.#liveHandle();
    const json = serializeDatalogJson(key);
    const strictKeys = Boolean(options?.strictKeys ?? false);
    const env = parseEnvelope<{ proof: ProofDag | null }>(
      this.#bridge.engineExplain(
        h,
        assertStringArg(rel, "rel"),
        json,
        strictKeys,
      ),
    );
    return env.proof;
  }

  /** Forks an isolated deep copy of this engine (caller must `dispose()` the child). */
  fork(): Engine {
    const env = parseEnvelope<{ handle: number }>(
      this.#bridge.engineFork(this.#liveHandle()),
    );
    return new Engine(
      undefined,
      ENGINE_INTERNAL_BRAND as unknown as undefined,
      this.#bridge,
      env.handle,
    );
  }

  /**
   * Synchronously runs `fn` on an isolated `fork()` and guarantees disposal in `finally`.
   * Rejects Promise/thenable return values at both compile time and runtime (use `withForkAsync`).
   */
  withFork<T>(
    fn: (child: Engine) => T extends PromiseLike<unknown> ? never : T,
  ): T {
    const child = this.fork();
    try {
      const result = fn(child);
      if (
        result !== null &&
        (typeof result === "object" || typeof result === "function") &&
        typeof (result as { then?: unknown }).then === "function"
      ) {
        throw new TypeError(
          "Engine.withFork() callback returned a Promise/thenable; use Engine.withForkAsync() instead",
        );
      }
      return result as T;
    } finally {
      child.dispose();
    }
  }

  /** Asynchronously runs `fn` on an isolated `fork()` and guarantees disposal in `finally`. */
  async withForkAsync<T>(fn: (child: Engine) => Promise<T> | T): Promise<T> {
    const child = this.fork();
    try {
      return await fn(child);
    } finally {
      child.dispose();
    }
  }

  /** Clears derived IDB facts and any aborted state while preserving EDB facts and program. */
  clearDerived(): void {
    parseEnvelope(this.#bridge.engineClearDerived(this.#liveHandle()));
  }

  /** Clears loaded program, schemas, all EDB/IDB facts, proof arena, and aborted state. */
  reset(): void {
    parseEnvelope(this.#bridge.engineReset(this.#liveHandle()));
  }

  /** Returns the latest `RunStats` snapshot. Safe while `isAborted()` is `true`. */
  stats(): RunStats {
    const env = parseEnvelope<{ stats: RunStats }>(
      this.#bridge.engineStats(this.#liveHandle()),
    );
    return env.stats;
  }

  /** Returns the compiled `PlanSummary`. Safe while `isAborted()` is `true`. */
  explainPlan(): PlanSummary {
    const env = parseEnvelope<{ plan: PlanSummary }>(
      this.#bridge.engineExplainPlan(this.#liveHandle()),
    );
    return env.plan;
  }

  /** Reports whether this engine is currently locked in the aborted state. */
  isAborted(): boolean {
    const env = parseEnvelope<{ aborted: boolean }>(
      this.#bridge.engineIsAborted(this.#liveHandle()),
    );
    return env.aborted;
  }
}

type MaybeDisposable = typeof Symbol extends {
  readonly dispose: infer S extends symbol;
}
  ? { [K in S]: () => void }
  : {};

export interface Engine extends MaybeDisposable {}

export { DatalogError };
