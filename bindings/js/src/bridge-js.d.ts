// Ambient declaration for the minified MoonBit JS ESM foreign_library sibling module.
// Built into ./dist/bridge-js.js by scripts/build_npm_core.mjs; never imported by wasm or proof entries.

export declare function ll_version(): string;
export declare function ll_validate_program(src: string): string;
export declare function ll_validate_program_with(src: string, options_json: string): string;
export declare function ll_validate_program_diagnostics(src: string, options_json: string): string;
export declare function ll_engine_new(config_json: string): string;
export declare function ll_engine_dispose(handle: number): void;
export declare function ll_engine_load_program(handle: number, src: string): string;
export declare function ll_engine_add_fact(handle: number, rel: string, tuple_json: string): string;
export declare function ll_engine_add_facts(handle: number, rel: string, tuples_json: string): string;
export declare function ll_engine_load_json_rows(handle: number, rel: string, rows_json: string, strict_keys: boolean): string;
export declare function ll_engine_load_json_shred(handle: number, data_json: string, spec_json: string): string;
export declare function ll_engine_load_json_doc(handle: number, data_json: string, prefix: string, max_depth: number): string;
export declare function ll_engine_retract(handle: number, rel: string, tuple_json: string): string;
export declare function ll_engine_retract_key(handle: number, rel: string, key_json: string, strict_keys: boolean): string;
export declare function ll_engine_run(handle: number): string;
export declare function ll_engine_query(handle: number, rel: string, int_encoding: string, col_encodings_json: string): string;
export declare function ll_engine_explain(handle: number, rel: string, key_json: string, strict_keys: boolean): string;
export declare function ll_engine_fork(handle: number): string;
export declare function ll_engine_clear_derived(handle: number): string;
export declare function ll_engine_reset(handle: number): string;
export declare function ll_engine_stats(handle: number): string;
export declare function ll_engine_explain_plan(handle: number): string;
export declare function ll_engine_is_aborted(handle: number): string;
