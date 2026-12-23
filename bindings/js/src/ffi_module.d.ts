declare module '#latticelog-ffi-js' {
  export function abi_version(): string;
  export function abi_validate_program(dsl: string): string;
  export function abi_active_handles(): number;
  export function abi_engine_new(configJson: string): string;
  export function abi_engine_fork(handle: number): string;
  export function abi_engine_close(handle: number): number;
  export function abi_engine_clear_derived(handle: number): string;
  export function abi_engine_reset(handle: number): string;
  export function abi_engine_is_aborted(handle: number): string;
  export function abi_engine_stats(handle: number): string;
  export function abi_engine_explain_plan(handle: number): string;
  export function abi_engine_load_program(handle: number, dsl: string): string;
  export function abi_engine_load_json_rows(
    handle: number,
    rel: string,
    rowsJson: string,
    strictKeys: number,
  ): string;
  export function abi_engine_load_json_shred(
    handle: number,
    dataJson: string,
    specJson: string,
  ): string;
  export function abi_engine_load_json_doc(
    handle: number,
    docJson: string,
    prefix: string,
    maxDepth: number,
  ): string;
  export function abi_engine_retract_key_json(
    handle: number,
    rel: string,
    keyJson: string,
    strictKeys: number,
  ): string;
  export function abi_engine_run(handle: number): string;
  export function abi_engine_query_json(
    handle: number,
    rel: string,
    optsJson: string,
  ): string;
  export function abi_engine_explain_json(
    handle: number,
    rel: string,
    keyJson: string,
    strictKeys: number,
  ): string;
}
