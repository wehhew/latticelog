import { makeBridgeValidationError } from "./errors.js";

const INT32_MIN = -2_147_483_648;
const INT32_MAX = 2_147_483_647;

export interface RawBridgeExports {
  ll_version(): string;
  ll_validate_program(src: string): string;
  ll_validate_program_with(src: string, options_json: string): string;
  ll_validate_program_diagnostics(src: string, options_json: string): string;
  ll_engine_new(config_json: string): string;
  ll_engine_dispose(handle: number): void;
  ll_engine_load_program(handle: number, src: string): string;
  ll_engine_add_fact(handle: number, rel: string, tuple_json: string): string;
  ll_engine_add_facts(handle: number, rel: string, tuples_json: string): string;
  ll_engine_load_json_rows(
    handle: number,
    rel: string,
    rows_json: string,
    strict_keys: boolean | number,
  ): string;
  ll_engine_load_json_shred(
    handle: number,
    data_json: string,
    spec_json: string,
  ): string;
  ll_engine_load_json_doc(
    handle: number,
    data_json: string,
    prefix: string,
    max_depth: number,
  ): string;
  ll_engine_retract(handle: number, rel: string, tuple_json: string): string;
  ll_engine_retract_key(
    handle: number,
    rel: string,
    key_json: string,
    strict_keys: boolean | number,
  ): string;
  ll_engine_run(handle: number): string;
  ll_engine_query(
    handle: number,
    rel: string,
    int_encoding: string,
    col_encodings_json: string,
  ): string;
  ll_engine_explain(
    handle: number,
    rel: string,
    key_json: string,
    strict_keys: boolean | number,
  ): string;
  ll_engine_fork(handle: number): string;
  ll_engine_clear_derived(handle: number): string;
  ll_engine_reset(handle: number): string;
  ll_engine_stats(handle: number): string;
  ll_engine_explain_plan(handle: number): string;
  ll_engine_is_aborted(handle: number): string;
}

export type BridgeBackendKind = "js" | "wasm-gc" | "wasm-linear";

export interface BridgeAdapter {
  readonly backend: BridgeBackendKind;
  version(): string;
  validateProgram(src: string): string;
  validateProgramWith(src: string, optionsJson: string): string;
  validateProgramDiagnostics(src: string, optionsJson: string): string;
  engineNew(configJson: string): string;
  engineDispose(handle: number): void;
  engineLoadProgram(handle: number, src: string): string;
  engineAddFact(handle: number, rel: string, tupleJson: string): string;
  engineAddFacts(handle: number, rel: string, tuplesJson: string): string;
  engineLoadJsonRows(
    handle: number,
    rel: string,
    rowsJson: string,
    strictKeys: boolean,
  ): string;
  engineLoadJsonShred(
    handle: number,
    dataJson: string,
    specJson: string,
  ): string;
  engineLoadJsonDoc(
    handle: number,
    dataJson: string,
    prefix: string,
    maxDepth: number,
  ): string;
  engineRetract(handle: number, rel: string, tupleJson: string): string;
  engineRetractKey(
    handle: number,
    rel: string,
    keyJson: string,
    strictKeys: boolean,
  ): string;
  engineRun(handle: number): string;
  engineQuery(
    handle: number,
    rel: string,
    intEncoding: string,
    colEncodingsJson: string,
  ): string;
  engineExplain(
    handle: number,
    rel: string,
    keyJson: string,
    strictKeys: boolean,
  ): string;
  engineFork(handle: number): string;
  engineClearDerived(handle: number): string;
  engineReset(handle: number): string;
  engineStats(handle: number): string;
  engineExplainPlan(handle: number): string;
  engineIsAborted(handle: number): string;
}

export function assertStringArg(v: unknown, name: string): string {
  if (typeof v !== "string") {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `expected string for \`${name}\`, got ${typeof v}`,
    );
  }
  return v;
}

export function assertInt32Range(
  v: unknown,
  name: string,
  min = INT32_MIN,
  max = INT32_MAX,
): number {
  if (typeof v !== "number" || !Number.isInteger(v) || v < min || v > max) {
    throw makeBridgeValidationError(
      "E014",
      "JsonPrecisionError",
      `expected Int32 in [${min}, ${max}] for \`${name}\`, got ${String(v)}`,
    );
  }
  return v;
}

export function createBridgeAdapter(
  raw: RawBridgeExports,
  backend: BridgeBackendKind,
): BridgeAdapter {
  const boolArg = (b: boolean): boolean | number =>
    backend === "wasm-gc" ? (b ? 1 : 0) : Boolean(b);

  return {
    backend,
    version: () => raw.ll_version(),
    validateProgram: (src) => raw.ll_validate_program(assertStringArg(src, "src")),
    validateProgramWith: (src, optionsJson) =>
      raw.ll_validate_program_with(
        assertStringArg(src, "src"),
        assertStringArg(optionsJson, "options"),
      ),
    validateProgramDiagnostics: (src, optionsJson) =>
      raw.ll_validate_program_diagnostics(
        assertStringArg(src, "src"),
        assertStringArg(optionsJson, "options"),
      ),
    engineNew: (configJson) =>
      raw.ll_engine_new(assertStringArg(configJson, "config")),
    engineDispose: (handle) => {
      raw.ll_engine_dispose(assertInt32Range(handle, "handle"));
    },
    engineLoadProgram: (handle, src) =>
      raw.ll_engine_load_program(
        assertInt32Range(handle, "handle"),
        assertStringArg(src, "src"),
      ),
    engineAddFact: (handle, rel, tupleJson) =>
      raw.ll_engine_add_fact(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(tupleJson, "tuple"),
      ),
    engineAddFacts: (handle, rel, tuplesJson) =>
      raw.ll_engine_add_facts(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(tuplesJson, "tuples"),
      ),
    engineLoadJsonRows: (handle, rel, rowsJson, strictKeys) =>
      raw.ll_engine_load_json_rows(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(rowsJson, "rows"),
        boolArg(Boolean(strictKeys)),
      ),
    engineLoadJsonShred: (handle, dataJson, specJson) =>
      raw.ll_engine_load_json_shred(
        assertInt32Range(handle, "handle"),
        assertStringArg(dataJson, "data"),
        assertStringArg(specJson, "spec"),
      ),
    engineLoadJsonDoc: (handle, dataJson, prefix, maxDepth) =>
      raw.ll_engine_load_json_doc(
        assertInt32Range(handle, "handle"),
        assertStringArg(dataJson, "data"),
        assertStringArg(prefix, "prefix"),
        assertInt32Range(maxDepth, "maxDepth", 1, INT32_MAX),
      ),
    engineRetract: (handle, rel, tupleJson) =>
      raw.ll_engine_retract(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(tupleJson, "tuple"),
      ),
    engineRetractKey: (handle, rel, keyJson, strictKeys) =>
      raw.ll_engine_retract_key(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(keyJson, "key"),
        boolArg(Boolean(strictKeys)),
      ),
    engineRun: (handle) =>
      raw.ll_engine_run(assertInt32Range(handle, "handle")),
    engineQuery: (handle, rel, intEncoding, colEncodingsJson) =>
      raw.ll_engine_query(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(intEncoding, "intEncoding"),
        assertStringArg(colEncodingsJson, "colEncodings"),
      ),
    engineExplain: (handle, rel, keyJson, strictKeys) =>
      raw.ll_engine_explain(
        assertInt32Range(handle, "handle"),
        assertStringArg(rel, "rel"),
        assertStringArg(keyJson, "key"),
        boolArg(Boolean(strictKeys)),
      ),
    engineFork: (handle) =>
      raw.ll_engine_fork(assertInt32Range(handle, "handle")),
    engineClearDerived: (handle) =>
      raw.ll_engine_clear_derived(assertInt32Range(handle, "handle")),
    engineReset: (handle) =>
      raw.ll_engine_reset(assertInt32Range(handle, "handle")),
    engineStats: (handle) =>
      raw.ll_engine_stats(assertInt32Range(handle, "handle")),
    engineExplainPlan: (handle) =>
      raw.ll_engine_explain_plan(assertInt32Range(handle, "handle")),
    engineIsAborted: (handle) =>
      raw.ll_engine_is_aborted(assertInt32Range(handle, "handle")),
  };
}
