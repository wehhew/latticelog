import { makeBridgeValidationError } from "./errors.js";

const INT64_MIN = -(1n << 63n);
const INT64_MAX = (1n << 63n) - 1n;
const INT32_MIN = -2_147_483_648;
const INT32_MAX = 2_147_483_647;
// Allows valid depth-64 ShredRule + depth-64 Coalesce (~266 JSON levels) and maxDepth=256 JSON docs
// to reach the MoonBit bridge codec while still preventing unbounded JS call-stack recursion.
const MAX_SERIALIZE_DEPTH = 512;

const FLOAT_BRAND = Symbol.for("@latticelog/core/FloatValue");
const SET_BRAND = Symbol.for("@latticelog/core/ValSet");
const INTERVAL_BRAND = Symbol.for("@latticelog/core/IntervalValue");
const TOP_BRAND = Symbol.for("@latticelog/core/TopValue");
const CUSTOM_BRAND = Symbol.for("@latticelog/core/CustomValue");

export interface FloatValue {
  readonly [FLOAT_BRAND]: true;
  readonly kind: "float";
  readonly value: number;
}

export interface ValSet {
  readonly [SET_BRAND]: true;
  readonly kind: "set";
  readonly elements: ReadonlyArray<DatalogValue>;
  readonly size: number;
  [Symbol.iterator](): IterableIterator<DatalogValue>;
}

export type IntervalValue =
  | {
      readonly [INTERVAL_BRAND]: true;
      readonly kind: "interval";
      readonly empty: true;
    }
  | {
      readonly [INTERVAL_BRAND]: true;
      readonly kind: "interval";
      readonly empty: false;
      readonly lo: bigint | null;
      readonly hi: bigint | null;
    };

export interface TopValue {
  readonly [TOP_BRAND]: true;
  readonly kind: "top";
}

export interface CustomValue {
  readonly [CUSTOM_BRAND]: true;
  readonly kind: "custom";
  readonly tag: number;
  readonly payload: string;
}

export type DatalogValue =
  | bigint
  | number
  | boolean
  | string
  | FloatValue
  | ValSet
  | IntervalValue
  | TopValue
  | CustomValue
  | ReadonlyArray<DatalogValue>;

function checkInt64Range(v: bigint): bigint {
  if (v < INT64_MIN || v > INT64_MAX) {
    throw makeBridgeValidationError(
      "E014",
      "JsonPrecisionError",
      `integer ${v.toString(10)} overflows signed Int64 range [-2^63, 2^63 - 1]`,
    );
  }
  return v;
}

/** Validates and returns an exact signed 64-bit integer (`bigint`). */
export function int(v: bigint | number | string): bigint {
  if (typeof v === "bigint") {
    return checkInt64Range(v);
  }
  if (typeof v === "number") {
    if (!Number.isFinite(v)) {
      throw makeBridgeValidationError(
        "E012",
        "FloatNonFinite",
        `non-finite number ${String(v)} cannot convert to Int64`,
      );
    }
    if (!Number.isSafeInteger(v)) {
      throw makeBridgeValidationError(
        "E014",
        "JsonPrecisionError",
        `JS number ${String(v)} is not an exact safe integer; pass a bigint or decimal string to int()`,
      );
    }
    return BigInt(Object.is(v, -0) ? 0 : v);
  }
  if (typeof v === "string") {
    if (!/^-?[0-9]+$/.test(v)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        `invalid decimal integer string "${v}"`,
      );
    }
    return checkInt64Range(BigInt(v));
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    `expected bigint, safe integer number, or decimal string for int()`,
  );
}

/** Constructs an explicit finite IEEE-754 `Float` wrapper (preserves integer-valued floats like `1.0`). */
export function float(n: number): FloatValue {
  if (typeof n !== "number" || !Number.isFinite(n)) {
    throw makeBridgeValidationError(
      "E012",
      "FloatNonFinite",
      `non-finite float ${String(n)} rejected`,
    );
  }
  const value = Object.is(n, -0) ? 0 : n;
  return Object.freeze({
    [FLOAT_BRAND]: true as const,
    kind: "float" as const,
    value,
  });
}

/** Constructs a `ValSet` wrapper corresponding to `Value::Set`. */
export function valSet(elements: Iterable<DatalogValue>): ValSet {
  const arr = Object.freeze(Array.from(elements));
  return Object.freeze({
    [SET_BRAND]: true as const,
    kind: "set" as const,
    elements: arr,
    size: arr.length,
    [Symbol.iterator](): IterableIterator<DatalogValue> {
      return arr[Symbol.iterator]();
    },
  });
}

/** Constructs an empty `Interval` sentinel (`Value::IntervalEmpty`). */
export function intervalEmpty(): IntervalValue {
  return Object.freeze({
    [INTERVAL_BRAND]: true as const,
    kind: "interval" as const,
    empty: true as const,
  });
}

/** Constructs a closed or half-open integer `Interval` (`[lo, hi]`, `null` = unbounded). */
export function interval(
  lo: bigint | number | null,
  hi: bigint | number | null,
): IntervalValue {
  const loBig = lo === null ? null : int(lo);
  const hiBig = hi === null ? null : int(hi);
  if (loBig !== null && hiBig !== null && loBig > hiBig) {
    return intervalEmpty();
  }
  return Object.freeze({
    [INTERVAL_BRAND]: true as const,
    kind: "interval" as const,
    empty: false as const,
    lo: loBig,
    hi: hiBig,
  });
}

/** Constructs a `Flat<T>` `Top` sentinel (`Value::Top`). */
export function top(): TopValue {
  return Object.freeze({
    [TOP_BRAND]: true as const,
    kind: "top" as const,
  });
}

function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i += 1) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

/** Constructs a `Custom(tag, payload)` sentinel (`Value::Custom`). */
export function custom(tag: number, payload: string | Uint8Array): CustomValue {
  if (
    typeof tag !== "number" ||
    !Number.isInteger(tag) ||
    tag < INT32_MIN ||
    tag > INT32_MAX
  ) {
    throw makeBridgeValidationError(
      "E014",
      "JsonPrecisionError",
      `custom tag ${String(tag)} must be an Int32 integer`,
    );
  }
  let hex: string;
  if (payload instanceof Uint8Array) {
    hex = bytesToHex(payload);
  } else if (typeof payload === "string") {
    if (payload.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(payload)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        `custom payload must be an even-length hex string or Uint8Array`,
      );
    }
    hex = payload.toLowerCase();
  } else {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `custom payload must be a hex string or Uint8Array`,
    );
  }
  return Object.freeze({
    [CUSTOM_BRAND]: true as const,
    kind: "custom" as const,
    tag,
    payload: hex,
  });
}

export function isFloatValue(v: unknown): v is FloatValue {
  return (
    typeof v === "object" &&
    v !== null &&
    (v as Record<symbol, unknown>)[FLOAT_BRAND] === true
  );
}

export function isValSet(v: unknown): v is ValSet {
  return (
    typeof v === "object" &&
    v !== null &&
    (v as Record<symbol, unknown>)[SET_BRAND] === true
  );
}

export function isIntervalValue(v: unknown): v is IntervalValue {
  return (
    typeof v === "object" &&
    v !== null &&
    (v as Record<symbol, unknown>)[INTERVAL_BRAND] === true
  );
}

export function isTopValue(v: unknown): v is TopValue {
  return (
    typeof v === "object" &&
    v !== null &&
    (v as Record<symbol, unknown>)[TOP_BRAND] === true
  );
}

export function isCustomValue(v: unknown): v is CustomValue {
  return (
    typeof v === "object" &&
    v !== null &&
    (v as Record<symbol, unknown>)[CUSTOM_BRAND] === true
  );
}

function formatFloatJson(n: number): string {
  if (!Number.isFinite(n)) {
    throw makeBridgeValidationError(
      "E012",
      "FloatNonFinite",
      `non-finite float ${String(n)} rejected`,
    );
  }
  const c = Object.is(n, -0) ? 0 : n;
  const s = String(c);
  return /[.eE]/.test(s) ? s : `${s}.0`;
}

function sanitizeLoneSurrogates(s: string): string {
  const n = s.length;
  let firstBad = -1;
  for (let i = 0; i < n; i += 1) {
    const u = s.charCodeAt(i);
    if (u >= 0xd800 && u <= 0xdbff) {
      if (i + 1 < n) {
        const lo = s.charCodeAt(i + 1);
        if (lo >= 0xdc00 && lo <= 0xdfff) {
          i += 1;
          continue;
        }
      }
      firstBad = i;
      break;
    } else if (u >= 0xdc00 && u <= 0xdfff) {
      firstBad = i;
      break;
    }
  }
  if (firstBad < 0) return s;
  let out = s.slice(0, firstBad);
  for (let i = firstBad; i < n; i += 1) {
    const u = s.charCodeAt(i);
    if (u >= 0xd800 && u <= 0xdbff) {
      if (i + 1 < n) {
        const lo = s.charCodeAt(i + 1);
        if (lo >= 0xdc00 && lo <= 0xdfff) {
          out += s.slice(i, i + 2);
          i += 1;
          continue;
        }
      }
      out += "\uFFFD";
    } else if (u >= 0xdc00 && u <= 0xdfff) {
      out += "\uFFFD";
    } else {
      out += s[i];
    }
  }
  return out;
}

/**
 * Inbound RFC 8259 raw JSON writer preserving exact Int64 (`bigint`),
 * explicit `Float` markers (`float()` and non-safe JS numbers formatted with `.0`/exp),
 * `ValSet`, `Interval`, `Top`, and `Custom` sentinels.
 */
export function serializeDatalogJson(value: unknown, depth = 0): string {
  if (depth > MAX_SERIALIZE_DEPTH) {
    throw makeBridgeValidationError(
      "E017",
      "ResourceLimitExceeded",
      `JSON serialization depth exceeds ${MAX_SERIALIZE_DEPTH}`,
    );
  }
  if (value === null) return "null";
  const t = typeof value;
  if (t === "bigint") {
    return checkInt64Range(value as bigint).toString(10);
  }
  if (t === "number") {
    const n = value as number;
    if (!Number.isFinite(n)) {
      throw makeBridgeValidationError(
        "E012",
        "FloatNonFinite",
        `non-finite number ${String(n)} rejected`,
      );
    }
    if (Number.isSafeInteger(n)) {
      return Object.is(n, -0) ? "0" : String(n);
    }
    return formatFloatJson(n);
  }
  if (t === "boolean") return (value as boolean) ? "true" : "false";
  if (t === "string") return JSON.stringify(sanitizeLoneSurrogates(value as string));
  if (t === "undefined") {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "`undefined` is not a valid JSON/Datalog value",
    );
  }
  if (isFloatValue(value)) {
    return formatFloatJson(value.value);
  }
  if (isValSet(value)) {
    const parts: string[] = [];
    for (let i = 0; i < value.elements.length; i += 1) {
      parts.push(serializeDatalogJson(value.elements[i], depth + 1));
    }
    return `[${parts.join(",")}]`;
  }
  if (isIntervalValue(value)) {
    if (value.empty) return '{"$interval":"empty"}';
    const loStr =
      value.lo === null ? "null" : checkInt64Range(value.lo).toString(10);
    const hiStr =
      value.hi === null ? "null" : checkInt64Range(value.hi).toString(10);
    return `{"$interval":{"lo":${loStr},"hi":${hiStr}}}`;
  }
  if (isTopValue(value)) {
    return '{"$top":true}';
  }
  if (isCustomValue(value)) {
    return `{"$custom":${String(value.tag)},"payload":${JSON.stringify(value.payload)}}`;
  }
  if (Array.isArray(value)) {
    const parts: string[] = [];
    for (let i = 0; i < value.length; i += 1) {
      parts.push(serializeDatalogJson(value[i], depth + 1));
    }
    return `[${parts.join(",")}]`;
  }
  if (t === "object") {
    const obj = value as Record<string, unknown>;
    const keys = Object.keys(obj);
    const parts: string[] = [];
    for (let i = 0; i < keys.length; i += 1) {
      const k = keys[i];
      const v = obj[k];
      if (v === undefined) continue;
      parts.push(
        `${JSON.stringify(sanitizeLoneSurrogates(k))}:${serializeDatalogJson(v, depth + 1)}`,
      );
    }
    return `{${parts.join(",")}}`;
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    `unsupported value type "${t}" in Datalog JSON serialization`,
  );
}

function decodeBoundToBigInt(v: unknown): bigint | null {
  if (v === null || v === undefined) return null;
  if (typeof v === "bigint") return v;
  if (typeof v === "number") return BigInt(v);
  if (typeof v === "string") return BigInt(v);
  if (typeof v === "object" && v !== null && "$i64" in v) {
    const raw = (v as Record<string, unknown>).$i64;
    if (typeof raw === "string") return BigInt(raw);
  }
  throw makeBridgeValidationError(
    "E015",
    "DecodeError",
    `unexpected interval bound encoding in query response`,
  );
}

/**
 * Decodes tagged query cell values symmetrically back into JS `bigint`, `float()`,
 * `valSet()`, `interval()`, `intervalEmpty()`, `top()`, and `custom()`.
 */
export function decodeTaggedValue(v: unknown, depth = 0): unknown {
  if (depth > MAX_SERIALIZE_DEPTH) {
    throw makeBridgeValidationError(
      "E017",
      "ResourceLimitExceeded",
      `tagged query decoding depth exceeds ${MAX_SERIALIZE_DEPTH}`,
    );
  }
  if (v === null || typeof v !== "object") return v;
  if (Array.isArray(v)) {
    const elems: DatalogValue[] = [];
    for (let i = 0; i < v.length; i += 1) {
      elems.push(decodeTaggedValue(v[i], depth + 1) as DatalogValue);
    }
    return valSet(elems);
  }
  const obj = v as Record<string, unknown>;
  const keys = Object.keys(obj);
  if (keys.length === 1) {
    if ("$i64" in obj && typeof obj.$i64 === "string") {
      return BigInt(obj.$i64);
    }
    if ("$f64" in obj && typeof obj.$f64 === "number") {
      return float(obj.$f64);
    }
    if ("$top" in obj && obj.$top === true) {
      return top();
    }
    if ("$interval" in obj) {
      const iv = obj.$interval;
      if (iv === "empty") return intervalEmpty();
      if (typeof iv === "object" && iv !== null) {
        const ivObj = iv as Record<string, unknown>;
        return interval(
          decodeBoundToBigInt(ivObj.lo),
          decodeBoundToBigInt(ivObj.hi),
        );
      }
    }
  }
  if (
    keys.length === 2 &&
    typeof obj.$custom === "number" &&
    typeof obj.payload === "string"
  ) {
    return custom(obj.$custom, obj.payload);
  }
  return v;
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  if (typeof v !== "object" || v === null || Array.isArray(v)) return false;
  const proto = Object.getPrototypeOf(v);
  return (
    proto === null ||
    proto === Object.prototype ||
    Object.getPrototypeOf(proto) === null
  );
}

function isOwnEnumerable(obj: Record<string, unknown>, key: string): boolean {
  return Object.prototype.propertyIsEnumerable.call(obj, key);
}

function isValidRevivableIntervalBound(v: unknown): v is bigint | number | null {
  if (v === null) return true;
  if (typeof v === "bigint") {
    return v >= INT64_MIN && v <= INT64_MAX;
  }
  if (typeof v === "number") {
    return Number.isSafeInteger(v);
  }
  return false;
}

function reviveDatalogValueInner(raw: unknown, depth: number): unknown {
  if (depth > MAX_SERIALIZE_DEPTH) {
    throw makeBridgeValidationError(
      "E017",
      "ResourceLimitExceeded",
      `reviveDatalogValue depth exceeds ${MAX_SERIALIZE_DEPTH}`,
    );
  }
  if (raw === null || typeof raw !== "object") return raw;
  if (
    isFloatValue(raw) ||
    isIntervalValue(raw) ||
    isTopValue(raw) ||
    isCustomValue(raw)
  ) {
    return raw;
  }
  if (isValSet(raw)) {
    const elems: DatalogValue[] = new Array(raw.elements.length);
    for (let i = 0; i < raw.elements.length; i += 1) {
      elems[i] = reviveDatalogValueInner(
        raw.elements[i],
        depth + 1,
      ) as DatalogValue;
    }
    return valSet(elems);
  }
  if (Array.isArray(raw)) {
    const out = new Array(raw.length);
    for (let i = 0; i < raw.length; i += 1) {
      out[i] = reviveDatalogValueInner(raw[i], depth + 1);
    }
    return out;
  }
  if (!isPlainObject(raw)) {
    return raw;
  }

  const obj = raw as Record<string, unknown>;
  const keys = Object.keys(obj);
  const kind = isOwnEnumerable(obj, "kind") ? obj.kind : undefined;

  if (
    kind === "float" &&
    keys.length === 2 &&
    isOwnEnumerable(obj, "value") &&
    typeof obj.value === "number" &&
    Number.isFinite(obj.value)
  ) {
    return float(obj.value);
  }
  if (
    kind === "set" &&
    isOwnEnumerable(obj, "elements") &&
    Array.isArray(obj.elements) &&
    ((keys.length === 3 &&
      isOwnEnumerable(obj, "size") &&
      obj.size === obj.elements.length) ||
      keys.length === 2)
  ) {
    const elems: DatalogValue[] = new Array(obj.elements.length);
    for (let i = 0; i < obj.elements.length; i += 1) {
      elems[i] = reviveDatalogValueInner(
        obj.elements[i],
        depth + 1,
      ) as DatalogValue;
    }
    return valSet(elems);
  }
  if (kind === "interval" && isOwnEnumerable(obj, "empty")) {
    if (keys.length === 2 && obj.empty === true) {
      return intervalEmpty();
    }
    if (
      keys.length === 4 &&
      obj.empty === false &&
      isOwnEnumerable(obj, "lo") &&
      isOwnEnumerable(obj, "hi") &&
      isValidRevivableIntervalBound(obj.lo) &&
      isValidRevivableIntervalBound(obj.hi)
    ) {
      return interval(obj.lo, obj.hi);
    }
  }
  if (kind === "top" && keys.length === 1) {
    return top();
  }
  if (
    kind === "custom" &&
    keys.length === 3 &&
    isOwnEnumerable(obj, "tag") &&
    isOwnEnumerable(obj, "payload") &&
    typeof obj.tag === "number" &&
    Number.isInteger(obj.tag) &&
    obj.tag >= INT32_MIN &&
    obj.tag <= INT32_MAX &&
    typeof obj.payload === "string" &&
    obj.payload.length % 2 === 0 &&
    /^[0-9a-fA-F]*$/.test(obj.payload)
  ) {
    return custom(obj.tag, obj.payload);
  }

  const out: Record<string, unknown> =
    Object.getPrototypeOf(raw) === null ? Object.create(null) : {};
  for (let i = 0; i < keys.length; i += 1) {
    const k = keys[i];
    Object.defineProperty(out, k, {
      value: reviveDatalogValueInner(obj[k], depth + 1),
      enumerable: true,
      writable: true,
      configurable: true,
    });
  }
  return out;
}

/**
 * Recursively restores all 5 `@latticelog/core` `DatalogValue` symbol brands
 * (`FloatValue`, `ValSet`, `IntervalValue`, `TopValue`, `CustomValue`) and
 * `ValSet[Symbol.iterator]` after `structuredClone()` / Web Worker `postMessage()`.
 *
 * Works on individual values, nested `ValSet`s, arrays (including `rows.map(reviveDatalogValue)`),
 * cross-realm plain objects, and queried row objects. Unrelated plain objects
 * (e.g. `{ kind: "user", name: "alice" }`) are preserved without throwing.
 */
export function reviveDatalogValue<T = unknown>(raw: T): T {
  return reviveDatalogValueInner(raw, 0) as T;
}

