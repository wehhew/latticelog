import type { ShredExpr, ShredRule, ShredSpec, ShredStep } from "./types.js";

/** Fluent constructors for `ShredStep` path navigation steps. */
export const shredStep = {
  field(name: string): ShredStep {
    return { op: "field", name };
  },
  index(index: number): ShredStep {
    return { op: "index", index };
  },
  eachElem(): ShredStep {
    return { op: "eachElem" };
  },
  eachElemIndexed(bind: string): ShredStep {
    return { op: "eachElemIndexed", bind };
  },
  eachEntry(bind: string): ShredStep {
    return { op: "eachEntry", bind };
  },
} as const;

/** Fluent constructors for `ShredExpr` column and context binding expressions. */
export const shredExpr = {
  self(): ShredExpr {
    return { op: "self" };
  },
  field(name: string): ShredExpr {
    return { op: "field", name };
  },
  path(segments: ReadonlyArray<string>): ShredExpr {
    return { op: "path", segments: [...segments] };
  },
  ctx(name: string): ShredExpr {
    return { op: "ctx", name };
  },
  constVal(value: unknown): ShredExpr {
    return { op: "const", value };
  },
  coalesce(exprs: ReadonlyArray<ShredExpr>): ShredExpr {
    return { op: "coalesce", exprs: [...exprs] };
  },
} as const;

/** Constructs an immutable `ShredRule` with ordered `[name, expr]` bindings. */
export function shredRule(rule: ShredRule): ShredRule {
  return rule;
}

/** Constructs an immutable `ShredSpec` with an optional `maxDepth` cap. */
export function shredSpec(
  rules: ReadonlyArray<ShredRule>,
  maxDepth?: number,
): ShredSpec {
  return maxDepth === undefined ? { rules } : { rules, maxDepth };
}
