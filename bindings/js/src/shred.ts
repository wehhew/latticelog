import { makeBridgeValidationError } from "./errors.js";
import type { ShredExpr, ShredRule, ShredSpec, ShredStep } from "./types.js";
import type { DatalogValue } from "./values.js";
import {
  custom,
  float,
  interval,
  intervalEmpty,
  isCustomValue,
  isFloatValue,
  isIntervalValue,
  isTopValue,
  isValSet,
  top,
  valSet,
} from "./values.js";

const INT32_MIN = -2_147_483_648;
const INT32_MAX = 2_147_483_647;
const INT64_MIN = -(1n << 63n);
const INT64_MAX = (1n << 63n) - 1n;

const MAX_SHRED_DEPTH = 64;
const MAX_SHRED_RULES = 4096;
const MAX_SHRED_EXPR_NODES = 4096;
const MAX_SHRED_EXPRS = 65_536;
const MAX_SET_DEPTH = 64;

const DECIMAL_INT_RE = /^-?(?:0|[1-9][0-9]*)$/;
const HEX_PAYLOAD_RE = /^[0-9a-fA-F]*$/;

interface ShredBudget {
  rulesLeft: number;
  exprsLeft: number;
}

function isOwnEnumerable(obj: Record<string, unknown>, key: string): boolean {
  return Object.prototype.propertyIsEnumerable.call(obj, key);
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return false;
  }
  const proto = Object.getPrototypeOf(value);
  return (
    proto === null ||
    proto === Object.prototype ||
    (typeof proto === "object" && Object.getPrototypeOf(proto) === null)
  );
}

function assertStrictKeys(
  obj: Record<string, unknown>,
  allowed: ReadonlySet<string>,
  subject: string,
): void {
  const keys = Object.keys(obj);
  for (let i = 0; i < keys.length; i += 1) {
    const k = keys[i];
    if (!allowed.has(k)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        `Unknown ${subject} field \`${k}\``,
      );
    }
  }
}

function getOwnField(
  obj: Record<string, unknown>,
  key: string,
): unknown {
  return isOwnEnumerable(obj, key) ? obj[key] : undefined;
}

function assertStringField(value: unknown, subject: string): string {
  if (typeof value !== "string") {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `${subject} must be a string`,
    );
  }
  return value;
}

function assertBoundedInt32(
  value: unknown,
  subject: string,
  min: number,
): number {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `${subject} must be an integer >= ${min}`,
    );
  }
  const canon = Object.is(value, -0) ? 0 : value;
  if (!Number.isInteger(canon) || canon < min) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `${subject} must be an integer >= ${min}`,
    );
  }
  if (canon > INT32_MAX) {
    throw makeBridgeValidationError(
      "E014",
      "JsonPrecisionError",
      `${subject} exceeds Int32 range (${INT32_MAX})`,
    );
  }
  return canon;
}

function checkInt64BigInt(v: bigint, subject: string): bigint {
  if (v < INT64_MIN || v > INT64_MAX) {
    throw makeBridgeValidationError(
      "E014",
      "JsonPrecisionError",
      `${subject} ${v.toString(10)} out of signed 64-bit integer range`,
    );
  }
  return v;
}

function validateRawIntervalBound(
  raw: unknown,
  label: string,
): number | bigint | string | null {
  if (raw === null) return null;
  if (typeof raw === "bigint") {
    return checkInt64BigInt(raw, label);
  }
  if (typeof raw === "number") {
    if (!Number.isFinite(raw)) {
      throw makeBridgeValidationError(
        "E012",
        "FloatNonFinite",
        `${label} must be finite`,
      );
    }
    const canon = Object.is(raw, -0) ? 0 : raw;
    if (!Number.isInteger(canon)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        `${label} must be an exact integer`,
      );
    }
    if (!Number.isSafeInteger(canon)) {
      throw makeBridgeValidationError(
        "E014",
        "JsonPrecisionError",
        `${label} exceeds safe integer range; pass a bigint or decimal string`,
      );
    }
    return canon;
  }
  if (typeof raw === "string") {
    if (!DECIMAL_INT_RE.test(raw)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        `${label} decimal string is not a valid Int64`,
      );
    }
    checkInt64BigInt(BigInt(raw), label);
    return raw;
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    `${label} must be an Int64 integer, decimal string, or null`,
  );
}

function validateRawCustomTag(raw: unknown): number | string {
  if (typeof raw === "number") {
    if (!Number.isFinite(raw)) {
      throw makeBridgeValidationError(
        "E012",
        "FloatNonFinite",
        "ShredExpr(const) `$custom` tag must be finite",
      );
    }
    const canon = Object.is(raw, -0) ? 0 : raw;
    if (!Number.isInteger(canon)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr(const) `$custom` tag must be an Int32 integer",
      );
    }
    if (canon < INT32_MIN || canon > INT32_MAX) {
      throw makeBridgeValidationError(
        "E014",
        "JsonPrecisionError",
        "ShredExpr(const) `$custom` tag out of Int32 range",
      );
    }
    return canon;
  }
  if (typeof raw === "bigint") {
    if (raw < BigInt(INT32_MIN) || raw > BigInt(INT32_MAX)) {
      throw makeBridgeValidationError(
        "E014",
        "JsonPrecisionError",
        "ShredExpr(const) `$custom` tag out of Int32 range",
      );
    }
    return Number(raw);
  }
  if (typeof raw === "string") {
    if (!DECIMAL_INT_RE.test(raw)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr(const) `$custom` tag string is not a valid Int32",
      );
    }
    const bi = BigInt(raw);
    if (bi < BigInt(INT32_MIN) || bi > BigInt(INT32_MAX)) {
      throw makeBridgeValidationError(
        "E014",
        "JsonPrecisionError",
        "ShredExpr(const) `$custom` tag out of Int32 range",
      );
    }
    return raw;
  }
  throw makeBridgeValidationError(
    "E013",
    "InvalidJson",
    "ShredExpr(const) `$custom` tag must be an Int32 integer or decimal string",
  );
}

interface ConstSetFrame {
  readonly items: ReadonlyArray<unknown>;
  idx: number;
  readonly out: unknown[];
  readonly wrapAsValSet: boolean;
}

/**
 * Iteratively validates and defensively clones a `ShredExpr(const)` constant value,
 * matching `decode_strict_any_scalar` in `shred_codec.mbt` (rejecting `undefined`,
 * `null`, non-finite floats, out-of-range ints, arbitrary plain objects, and Set depth > 64).
 */
function cloneConstValue(root: unknown): unknown {
  const cloneLeaf = (
    v: unknown,
  ): { done: true; val: unknown } | { done: false; items: ReadonlyArray<unknown>; wrapAsValSet: boolean } => {
    if (v === undefined || v === null) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr(const) `value` cannot be null or undefined",
      );
    }
    const t = typeof v;
    if (t === "string" || t === "boolean") {
      return { done: true, val: v };
    }
    if (t === "bigint") {
      return { done: true, val: checkInt64BigInt(v as bigint, "ShredExpr(const) bigint") };
    }
    if (t === "number") {
      const n = v as number;
      if (!Number.isFinite(n)) {
        throw makeBridgeValidationError(
          "E012",
          "FloatNonFinite",
          `ShredExpr(const) non-finite number ${String(n)} rejected`,
        );
      }
      return { done: true, val: Object.is(n, -0) ? 0 : n };
    }
    if (isFloatValue(v)) {
      return { done: true, val: float(v.value) };
    }
    if (isTopValue(v)) {
      return { done: true, val: top() };
    }
    if (isIntervalValue(v)) {
      return { done: true, val: v.empty ? intervalEmpty() : interval(v.lo, v.hi) };
    }
    if (isCustomValue(v)) {
      return { done: true, val: custom(v.tag, v.payload) };
    }
    if (isValSet(v)) {
      if (!Array.isArray(v.elements)) {
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredExpr(const) ValSet `elements` must be an array",
        );
      }
      return { done: false, items: v.elements, wrapAsValSet: true };
    }
    if (Array.isArray(v)) {
      return { done: false, items: v, wrapAsValSet: false };
    }
    if (isPlainRecord(v)) {
      const keys = Object.keys(v);
      if (keys.length === 1 && keys[0] === "$top") {
        if (v.$top === true) {
          return { done: true, val: { $top: true } };
        }
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredExpr(const) `$top` sentinel must have value `true`",
        );
      }
      if (keys.length === 1 && keys[0] === "$interval") {
        const iv = v.$interval;
        if (iv === "empty") {
          return { done: true, val: { $interval: "empty" } };
        }
        if (isPlainRecord(iv)) {
          const ivKeys = Object.keys(iv);
          if (ivKeys.length === 2 && isOwnEnumerable(iv, "lo") && isOwnEnumerable(iv, "hi")) {
            const lo = validateRawIntervalBound(iv.lo, "ShredExpr(const) `$interval.lo`");
            const hi = validateRawIntervalBound(iv.hi, "ShredExpr(const) `$interval.hi`");
            return { done: true, val: { $interval: { lo, hi } } };
          }
        }
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredExpr(const) `$interval` must be \"empty\" or { lo, hi }",
        );
      }
      if (
        keys.length === 2 &&
        isOwnEnumerable(v, "$custom") &&
        isOwnEnumerable(v, "payload")
      ) {
        const tag = validateRawCustomTag(v.$custom);
        const payload = v.payload;
        if (
          typeof payload !== "string" ||
          payload.length % 2 !== 0 ||
          !HEX_PAYLOAD_RE.test(payload)
        ) {
          throw makeBridgeValidationError(
            "E013",
            "InvalidJson",
            "ShredExpr(const) `$custom.payload` must be an even-length hex string",
          );
        }
        return { done: true, val: { $custom: tag, payload } };
      }
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr(const) plain object must be a valid `$top`, `$interval`, or `$custom` sentinel",
      );
    }
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      `ShredExpr(const) unsupported value type "${t}"`,
    );
  };

  const first = cloneLeaf(root);
  if (first.done) return first.val;

  const stack: ConstSetFrame[] = [
    {
      items: first.items,
      idx: 0,
      out: [],
      wrapAsValSet: first.wrapAsValSet,
    },
  ];
  while (stack.length > 0) {
    const frame = stack[stack.length - 1];
    if (frame.idx < frame.items.length) {
      const elem = frame.items[frame.idx];
      frame.idx += 1;
      const res = cloneLeaf(elem);
      if (res.done) {
        frame.out.push(res.val);
      } else {
        if (stack.length >= MAX_SET_DEPTH) {
          throw makeBridgeValidationError(
            "E017",
            "ResourceLimitExceeded",
            `ShredExpr(const) nested Set depth exceeds limit (${MAX_SET_DEPTH})`,
          );
        }
        stack.push({
          items: res.items,
          idx: 0,
          out: [],
          wrapAsValSet: res.wrapAsValSet,
        });
      }
    } else {
      const finished = stack.pop()!;
      const built: unknown = finished.wrapAsValSet
        ? valSet(finished.out as ReadonlyArray<DatalogValue>)
        : finished.out;
      if (stack.length === 0) {
        return built;
      }
      stack[stack.length - 1].out.push(built);
    }
  }
  return [];
}

const STEP_FIELD_KEYS = new Set(["op", "name"]);
const STEP_INDEX_KEYS = new Set(["op", "index"]);
const STEP_EACH_ELEM_KEYS = new Set(["op"]);
const STEP_BIND_KEYS = new Set(["op", "bind"]);

function cloneShredStep(raw: unknown): ShredStep {
  if (!isPlainRecord(raw)) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "ShredStep must be a plain object",
    );
  }
  const op = getOwnField(raw, "op");
  if (typeof op !== "string") {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "ShredStep requires own string `op` field",
    );
  }
  switch (op) {
    case "field": {
      assertStrictKeys(raw, STEP_FIELD_KEYS, "ShredStep(field)");
      const name = assertStringField(getOwnField(raw, "name"), "ShredStep(field).name");
      return { op: "field", name };
    }
    case "index": {
      assertStrictKeys(raw, STEP_INDEX_KEYS, "ShredStep(index)");
      const index = assertBoundedInt32(getOwnField(raw, "index"), "ShredStep(index).index", 0);
      return { op: "index", index };
    }
    case "eachElem": {
      assertStrictKeys(raw, STEP_EACH_ELEM_KEYS, "ShredStep(eachElem)");
      return { op: "eachElem" };
    }
    case "eachElemIndexed": {
      assertStrictKeys(raw, STEP_BIND_KEYS, "ShredStep(eachElemIndexed)");
      const bind = assertStringField(getOwnField(raw, "bind"), "ShredStep(eachElemIndexed).bind");
      return { op: "eachElemIndexed", bind };
    }
    case "eachEntry": {
      assertStrictKeys(raw, STEP_BIND_KEYS, "ShredStep(eachEntry)");
      const bind = assertStringField(getOwnField(raw, "bind"), "ShredStep(eachEntry).bind");
      return { op: "eachEntry", bind };
    }
    default:
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        `Unknown ShredStep op \`${op}\``,
      );
  }
}

const EXPR_SELF_KEYS = new Set(["op"]);
const EXPR_NAME_KEYS = new Set(["op", "name"]);
const EXPR_PATH_KEYS = new Set(["op", "segments"]);
const EXPR_CONST_KEYS = new Set(["op", "value"]);
const EXPR_COALESCE_KEYS = new Set(["op", "exprs"]);

interface CoalesceCloneFrame {
  readonly items: ReadonlyArray<unknown>;
  idx: number;
  readonly out: ShredExpr[];
}

function cloneShredExprIter(root: unknown, budget: ShredBudget): ShredExpr {
  let exprNodes = 0;

  const parseNode = (
    raw: unknown,
  ): { done: true; expr: ShredExpr } | { done: false; items: ReadonlyArray<unknown> } => {
    if (exprNodes >= MAX_SHRED_EXPR_NODES) {
      throw makeBridgeValidationError(
        "E017",
        "ResourceLimitExceeded",
        `ShredExpr node count exceeds limit (${MAX_SHRED_EXPR_NODES})`,
      );
    }
    if (budget.exprsLeft <= 0) {
      throw makeBridgeValidationError(
        "E017",
        "ResourceLimitExceeded",
        `ShredSpec expression node count exceeds limit (${MAX_SHRED_EXPRS})`,
      );
    }
    exprNodes += 1;
    budget.exprsLeft -= 1;

    if (!isPlainRecord(raw)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr must be a plain object",
      );
    }
    const op = getOwnField(raw, "op");
    if (typeof op !== "string") {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr requires own string `op` field",
      );
    }
    switch (op) {
      case "self":
        assertStrictKeys(raw, EXPR_SELF_KEYS, "ShredExpr(self)");
        return { done: true, expr: { op: "self" } };
      case "field": {
        assertStrictKeys(raw, EXPR_NAME_KEYS, "ShredExpr(field)");
        const name = assertStringField(getOwnField(raw, "name"), "ShredExpr(field).name");
        return { done: true, expr: { op: "field", name } };
      }
      case "path": {
        assertStrictKeys(raw, EXPR_PATH_KEYS, "ShredExpr(path)");
        const segs = getOwnField(raw, "segments");
        if (!Array.isArray(segs)) {
          throw makeBridgeValidationError(
            "E013",
            "InvalidJson",
            "ShredExpr(path).segments must be an array of strings",
          );
        }
        const copy: string[] = [];
        for (let i = 0; i < segs.length; i += 1) {
          copy.push(assertStringField(segs[i], "ShredExpr(path).segments[]"));
        }
        return { done: true, expr: { op: "path", segments: copy } };
      }
      case "ctx": {
        assertStrictKeys(raw, EXPR_NAME_KEYS, "ShredExpr(ctx)");
        const name = assertStringField(getOwnField(raw, "name"), "ShredExpr(ctx).name");
        return { done: true, expr: { op: "ctx", name } };
      }
      case "const": {
        assertStrictKeys(raw, EXPR_CONST_KEYS, "ShredExpr(const)");
        if (!isOwnEnumerable(raw, "value")) {
          throw makeBridgeValidationError(
            "E013",
            "InvalidJson",
            "ShredExpr(const) requires own `value` field",
          );
        }
        return { done: true, expr: { op: "const", value: cloneConstValue(raw.value) } };
      }
      case "coalesce": {
        assertStrictKeys(raw, EXPR_COALESCE_KEYS, "ShredExpr(coalesce)");
        const items = getOwnField(raw, "exprs");
        if (!Array.isArray(items)) {
          throw makeBridgeValidationError(
            "E013",
            "InvalidJson",
            "ShredExpr(coalesce).exprs must be an array of ShredExpr",
          );
        }
        if (items.length === 0) {
          throw makeBridgeValidationError(
            "E015",
            "DecodeError",
            "ShredExpr(coalesce).exprs must contain at least one candidate expression",
          );
        }
        return { done: false, items };
      }
      default:
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          `Unknown ShredExpr op \`${op}\``,
        );
    }
  };

  const first = parseNode(root);
  if (first.done) return first.expr;

  const stack: CoalesceCloneFrame[] = [{ items: first.items, idx: 0, out: [] }];
  while (stack.length > 0) {
    const frame = stack[stack.length - 1];
    if (frame.idx < frame.items.length) {
      const item = frame.items[frame.idx];
      frame.idx += 1;
      const res = parseNode(item);
      if (res.done) {
        frame.out.push(res.expr);
      } else {
        if (stack.length >= MAX_SHRED_DEPTH) {
          throw makeBridgeValidationError(
            "E017",
            "ResourceLimitExceeded",
            `ShredExpr coalesce nesting exceeds depth limit (${MAX_SHRED_DEPTH})`,
          );
        }
        stack.push({ items: res.items, idx: 0, out: [] });
      }
    } else {
      const finished = stack.pop()!;
      const expr: ShredExpr = { op: "coalesce", exprs: finished.out };
      if (stack.length === 0) {
        return expr;
      }
      stack[stack.length - 1].out.push(expr);
    }
  }
  return { op: "self" };
}

const SHRED_RULE_KEYS = new Set([
  "path",
  "rel",
  "cols",
  "bind",
  "children",
  "optional",
]);

interface MutableShredRule {
  path?: ReadonlyArray<ShredStep>;
  rel?: string;
  cols?: ReadonlyArray<ShredExpr>;
  bind?: ReadonlyArray<readonly [string, ShredExpr]>;
  children?: ReadonlyArray<ShredRule>;
  optional?: boolean;
}

interface RuleCloneFrame {
  readonly out: MutableShredRule;
  readonly rawChildren: ReadonlyArray<unknown>;
  childIdx: number;
  readonly children: ShredRule[];
  readonly hasChildrenField: boolean;
}

function parseRuleHeader(raw: unknown, budget: ShredBudget): RuleCloneFrame {
  if (budget.rulesLeft <= 0) {
    throw makeBridgeValidationError(
      "E017",
      "ResourceLimitExceeded",
      `ShredSpec rule count exceeds limit (${MAX_SHRED_RULES})`,
    );
  }
  budget.rulesLeft -= 1;

  if (!isPlainRecord(raw)) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "ShredRule must be a plain object",
    );
  }
  assertStrictKeys(raw, SHRED_RULE_KEYS, "ShredRule");

  const out: MutableShredRule = {};

  if (isOwnEnumerable(raw, "path")) {
    const rawPath = raw.path;
    if (rawPath !== undefined) {
      if (!Array.isArray(rawPath)) {
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredRule `path` must be an array of ShredStep",
        );
      }
      const steps: ShredStep[] = [];
      for (let i = 0; i < rawPath.length; i += 1) {
        steps.push(cloneShredStep(rawPath[i]));
      }
      out.path = steps;
    }
  }

  if (isOwnEnumerable(raw, "rel")) {
    const rawRel = raw.rel;
    if (rawRel !== undefined) {
      out.rel = assertStringField(rawRel, "ShredRule `rel`");
    }
  }

  if (isOwnEnumerable(raw, "cols")) {
    const rawCols = raw.cols;
    if (rawCols !== undefined) {
      if (!Array.isArray(rawCols)) {
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredRule `cols` must be an array of ShredExpr",
        );
      }
      const exprs: ShredExpr[] = [];
      for (let i = 0; i < rawCols.length; i += 1) {
        exprs.push(cloneShredExprIter(rawCols[i], budget));
      }
      out.cols = exprs;
    }
  }

  if (isOwnEnumerable(raw, "bind")) {
    const rawBind = raw.bind;
    if (rawBind !== undefined) {
      if (!Array.isArray(rawBind)) {
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredRule `bind` must be an ordered array of [name, expr] pairs",
        );
      }
      const pairs: Array<readonly [string, ShredExpr]> = [];
      for (let i = 0; i < rawBind.length; i += 1) {
        const pair = rawBind[i];
        if (!Array.isArray(pair) || pair.length !== 2 || typeof pair[0] !== "string") {
          throw makeBridgeValidationError(
            "E013",
            "InvalidJson",
            "ShredRule `bind` entries must be [string, ShredExpr] pairs",
          );
        }
        pairs.push([pair[0], cloneShredExprIter(pair[1], budget)]);
      }
      out.bind = pairs;
    }
  }

  let rawChildren: ReadonlyArray<unknown> = [];
  let hasChildrenField = false;
  if (isOwnEnumerable(raw, "children")) {
    const rc = raw.children;
    if (rc !== undefined) {
      if (!Array.isArray(rc)) {
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredRule `children` must be an array of ShredRule",
        );
      }
      rawChildren = rc;
      hasChildrenField = true;
    }
  }

  if (isOwnEnumerable(raw, "optional")) {
    const rawOpt = raw.optional;
    if (rawOpt !== undefined) {
      if (typeof rawOpt !== "boolean") {
        throw makeBridgeValidationError(
          "E013",
          "InvalidJson",
          "ShredRule `optional` must be a boolean",
        );
      }
      out.optional = rawOpt;
    }
  }

  return {
    out,
    rawChildren,
    childIdx: 0,
    children: [],
    hasChildrenField,
  };
}

function cloneShredRuleIter(root: unknown, budget: ShredBudget): ShredRule {
  const stack: RuleCloneFrame[] = [parseRuleHeader(root, budget)];
  while (stack.length > 0) {
    const frame = stack[stack.length - 1];
    if (frame.childIdx < frame.rawChildren.length) {
      const childRaw = frame.rawChildren[frame.childIdx];
      frame.childIdx += 1;
      // Match `shred_codec.mbt` and `datalog/json_shred.mbt`: root is depth 0 (`stack.length === 1`);
      // depth 64 has `stack.length === 65`; reject pushing depth 65.
      if (stack.length > MAX_SHRED_DEPTH) {
        throw makeBridgeValidationError(
          "E017",
          "ResourceLimitExceeded",
          `ShredRule nesting exceeds depth limit (${MAX_SHRED_DEPTH})`,
        );
      }
      stack.push(parseRuleHeader(childRaw, budget));
    } else {
      const finished = stack.pop()!;
      if (finished.hasChildrenField) {
        finished.out.children = finished.children;
      }
      if (stack.length === 0) {
        return finished.out;
      }
      stack[stack.length - 1].children.push(finished.out);
    }
  }
  return {};
}

/** Fluent constructors for canonical `ShredSpec` v1 `ShredStep` path navigation steps. */
export const shredStep = {
  field(name: string): ShredStep {
    return { op: "field", name: assertStringField(name, "ShredStep(field).name") };
  },
  index(index: number): ShredStep {
    return {
      op: "index",
      index: assertBoundedInt32(index, "ShredStep(index).index", 0),
    };
  },
  eachElem(): ShredStep {
    return { op: "eachElem" };
  },
  eachElemIndexed(bind: string): ShredStep {
    return {
      op: "eachElemIndexed",
      bind: assertStringField(bind, "ShredStep(eachElemIndexed).bind"),
    };
  },
  eachEntry(bind: string): ShredStep {
    return {
      op: "eachEntry",
      bind: assertStringField(bind, "ShredStep(eachEntry).bind"),
    };
  },
} as const;

/** Fluent constructors for canonical `ShredSpec` v1 `ShredExpr` column and context expressions. */
export const shredExpr = {
  self(): ShredExpr {
    return { op: "self" };
  },
  field(name: string): ShredExpr {
    return { op: "field", name: assertStringField(name, "ShredExpr(field).name") };
  },
  path(segments: ReadonlyArray<string>): ShredExpr {
    if (!Array.isArray(segments)) {
      throw makeBridgeValidationError(
        "E013",
        "InvalidJson",
        "ShredExpr(path).segments must be an array of strings",
      );
    }
    const copy: string[] = [];
    for (let i = 0; i < segments.length; i += 1) {
      copy.push(assertStringField(segments[i], "ShredExpr(path).segments[]"));
    }
    return { op: "path", segments: copy };
  },
  ctx(name: string): ShredExpr {
    return { op: "ctx", name: assertStringField(name, "ShredExpr(ctx).name") };
  },
  constVal(value: unknown): ShredExpr {
    return { op: "const", value: cloneConstValue(value) };
  },
  coalesce(exprs: ReadonlyArray<ShredExpr>): ShredExpr {
    return cloneShredExprIter(
      { op: "coalesce", exprs },
      { rulesLeft: MAX_SHRED_RULES, exprsLeft: MAX_SHRED_EXPRS },
    );
  },
} as const;

/**
 * Deeply validates (iteratively) and defensively clones a canonical `ShredSpec` v1 `ShredRule`
 * with ordered `[name, expr]` bindings. Rejects unknown keys, explicit `null` values,
 * prototype-inherited properties, and trees exceeding canonical depth/node caps.
 */
export function shredRule(rule: ShredRule): ShredRule {
  return cloneShredRuleIter(rule, {
    rulesLeft: MAX_SHRED_RULES,
    exprsLeft: MAX_SHRED_EXPRS,
  });
}

/**
 * Deeply validates (iteratively) and defensively clones a canonical `ShredSpec` v1 object
 * with an optional positive `Int32` `maxDepth` cap (default `256`).
 */
export function shredSpec(
  rules: ReadonlyArray<ShredRule>,
  maxDepth?: number,
): ShredSpec {
  if (!Array.isArray(rules)) {
    throw makeBridgeValidationError(
      "E013",
      "InvalidJson",
      "ShredSpec `rules` must be an array of ShredRule",
    );
  }
  const budget: ShredBudget = {
    rulesLeft: MAX_SHRED_RULES,
    exprsLeft: MAX_SHRED_EXPRS,
  };
  const cloned: ShredRule[] = [];
  for (let i = 0; i < rules.length; i += 1) {
    cloned.push(cloneShredRuleIter(rules[i], budget));
  }
  if (maxDepth === undefined) {
    return { rules: cloned };
  }
  return {
    rules: cloned,
    maxDepth: assertBoundedInt32(maxDepth, "ShredSpec `maxDepth`", 1),
  };
}
