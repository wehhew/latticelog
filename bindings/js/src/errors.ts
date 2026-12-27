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

/**
 * Plain JSON- and `structuredClone`-safe representation of a `DatalogError`
 * suitable for Web Worker `postMessage()` transport and `JSON.stringify()`.
 */
export interface SerializedDatalogError {
  readonly $datalogError: true;
  readonly name: "DatalogError";
  readonly code: string;
  readonly kind: ErrorKindName;
  readonly message: string;
  readonly diagnostic: string;
  readonly span?: Span;
  readonly source?: string;
  readonly hint?: string;
  readonly stack?: string;
}

function parseSpan(raw: unknown): Span | undefined {
  if (raw === undefined) return undefined;
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      "DatalogError.fromJSON: `span` must be an object with non-negative integer offset, length, line, column",
    );
  }
  const obj = raw as Record<string, unknown>;
  const { offset, length, line, column } = obj;
  if (
    typeof offset !== "number" ||
    !Number.isInteger(offset) ||
    offset < 0 ||
    typeof length !== "number" ||
    !Number.isInteger(length) ||
    length < 0 ||
    typeof line !== "number" ||
    !Number.isInteger(line) ||
    line < 0 ||
    typeof column !== "number" ||
    !Number.isInteger(column) ||
    column < 0
  ) {
    throw makeBridgeValidationError(
      "E015",
      "DecodeError",
      "DatalogError.fromJSON: `span` fields offset, length, line, column must be non-negative integers",
    );
  }
  return { offset, length, line, column };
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

  /** Serializes this error into a plain object safe for `JSON.stringify()` and `structuredClone()` / `postMessage()`. */
  toJSON(): SerializedDatalogError {
    const out: {
      $datalogError: true;
      name: "DatalogError";
      code: string;
      kind: ErrorKindName;
      message: string;
      diagnostic: string;
      span?: Span;
      source?: string;
      hint?: string;
      stack?: string;
    } = {
      $datalogError: true,
      name: "DatalogError",
      code: this.code,
      kind: this.kind,
      message: this.message,
      diagnostic: this.diagnostic,
    };
    if (this.span !== undefined) {
      out.span = {
        offset: this.span.offset,
        length: this.span.length,
        line: this.span.line,
        column: this.span.column,
      };
    }
    if (this.source !== undefined) out.source = this.source;
    if (this.hint !== undefined) out.hint = this.hint;
    if (typeof this.stack === "string") out.stack = this.stack;
    return out;
  }

  /** Reconstructs a `DatalogError` instance from `toJSON()` output after `structuredClone()` or `JSON.parse()`. */
  static fromJSON(raw: unknown): DatalogError {
    if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
      throw makeBridgeValidationError(
        "E015",
        "DecodeError",
        "DatalogError.fromJSON expects a serialized error object",
      );
    }
    const obj = raw as Record<string, unknown>;
    if (
      typeof obj.code !== "string" ||
      typeof obj.kind !== "string" ||
      typeof obj.message !== "string"
    ) {
      throw makeBridgeValidationError(
        "E015",
        "DecodeError",
        "DatalogError.fromJSON requires string fields `code`, `kind`, and `message`",
      );
    }
    const diagnostic =
      obj.diagnostic === undefined
        ? undefined
        : typeof obj.diagnostic === "string"
          ? obj.diagnostic
          : (() => {
              throw makeBridgeValidationError(
                "E015",
                "DecodeError",
                "DatalogError.fromJSON: `diagnostic` must be a string",
              );
            })();
    const source =
      obj.source === undefined
        ? undefined
        : typeof obj.source === "string"
          ? obj.source
          : (() => {
              throw makeBridgeValidationError(
                "E015",
                "DecodeError",
                "DatalogError.fromJSON: `source` must be a string",
              );
            })();
    const hint =
      obj.hint === undefined
        ? undefined
        : typeof obj.hint === "string"
          ? obj.hint
          : (() => {
              throw makeBridgeValidationError(
                "E015",
                "DecodeError",
                "DatalogError.fromJSON: `hint` must be a string",
              );
            })();
    if (obj.stack !== undefined && typeof obj.stack !== "string") {
      throw makeBridgeValidationError(
        "E015",
        "DecodeError",
        "DatalogError.fromJSON: `stack` must be a string",
      );
    }
    const span = parseSpan(obj.span);
    const err = new DatalogError({
      code: obj.code,
      kind: obj.kind,
      message: obj.message,
      diagnostic,
      span,
      source,
      hint,
    });
    if (typeof obj.stack === "string") {
      err.stack = obj.stack;
    }
    return err;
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
