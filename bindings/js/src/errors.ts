import type { ErrorKindName, Span } from "./types.js";

const DATALOG_ERROR_BRAND = Symbol.for("@latticelog/core/DatalogError");

export interface RawErrorEnvelope {
  readonly ok: false;
  readonly code: string;
  readonly kind: ErrorKindName;
  readonly message: string;
  readonly diagnostic?: string;
  readonly span?: Span;
  readonly source?: string;
  readonly hint?: string;
}

export class DatalogError extends Error {
  readonly code: string;
  readonly kind: ErrorKindName;
  readonly span?: Span;
  readonly source?: string;
  readonly hint?: string;
  readonly diagnostic: string;
  readonly [DATALOG_ERROR_BRAND] = true;

  constructor(opts: {
    readonly code: string;
    readonly kind: ErrorKindName;
    readonly message: string;
    readonly diagnostic?: string;
    readonly span?: Span;
    readonly source?: string;
    readonly hint?: string;
  }) {
    super(opts.message);
    this.name = "DatalogError";
    this.code = opts.code;
    this.kind = opts.kind;
    this.diagnostic = opts.diagnostic ?? `error[${opts.code}]: ${opts.message}`;
    if (opts.span !== undefined) this.span = opts.span;
    if (opts.source !== undefined) this.source = opts.source;
    if (opts.hint !== undefined) this.hint = opts.hint;
    Object.setPrototypeOf(this, new.target.prototype);
  }

  static isDatalogError(err: unknown): err is DatalogError {
    if (err instanceof DatalogError) return true;
    return (
      typeof err === "object" &&
      err !== null &&
      (err as Record<symbol, unknown>)[DATALOG_ERROR_BRAND] === true
    );
  }
}

export function fromBridgeError(env: RawErrorEnvelope): DatalogError {
  return new DatalogError({
    code: env.code,
    kind: env.kind,
    message: env.message,
    diagnostic: env.diagnostic,
    span: env.span,
    source: env.source,
    hint: env.hint,
  });
}

export function makeBridgeValidationError(
  code: string,
  kind: ErrorKindName,
  message: string,
  hint?: string,
): DatalogError {
  return new DatalogError({ code, kind, message, hint });
}
