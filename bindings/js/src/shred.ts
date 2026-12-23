/** One navigation step in a `ShredRule` path over nested JSON documents. */
export type ShredStep =
  | { readonly op: 'field'; readonly name: string }
  | { readonly op: 'index'; readonly index: number }
  | { readonly op: 'eachElem' }
  | { readonly op: 'eachElemIndexed'; readonly bind: string }
  | { readonly op: 'eachEntry'; readonly bind: string };

/** Constant value accepted by `ShredExpr` `{ op: 'const', value }`. */
export type ShredConstValue =
  | string
  | number
  | boolean
  | ReadonlyArray<ShredConstValue>
  | { readonly $int: number | string }
  | { readonly $float: number }
  | { readonly $set: ReadonlyArray<ShredConstValue> }
  | {
      readonly $interval:
        | 'empty'
        | {
            readonly lo: number | string | null;
            readonly hi: number | string | null;
          };
    }
  | { readonly $top: true }
  | { readonly $custom: number; readonly payload: string };

/** Projection or lexical context binding expression evaluated at the current JSON node. */
export type ShredExpr =
  | { readonly op: 'self' }
  | { readonly op: 'field'; readonly name: string }
  | { readonly op: 'path'; readonly fields: ReadonlyArray<string> }
  | { readonly op: 'ctx'; readonly name: string }
  | { readonly op: 'const'; readonly value: ShredConstValue }
  | { readonly op: 'coalesce'; readonly exprs: ReadonlyArray<ShredExpr> };

/** Selective JSON shredding rule projecting matched JSON nodes into a Datalog relation. */
export interface ShredRule {
  readonly path?: ReadonlyArray<ShredStep>;
  readonly rel?: string;
  readonly cols?: ReadonlyArray<ShredExpr>;
  readonly bind?:
    | ReadonlyArray<readonly [string, ShredExpr]>
    | Readonly<Record<string, ShredExpr>>;
  readonly children?: ReadonlyArray<ShredRule>;
  readonly optional?: boolean;
}

/** Top-level selective JSON shredding specification passed to `engine.loadJsonShred()`. */
export interface ShredSpec {
  readonly rules: ReadonlyArray<ShredRule>;
  readonly maxDepth?: number;
}

/** Navigation step constructors matching all 5 `ShredStep` variants. */
export const step = {
  /** Descend into an object field by exact key (safe for keys with `.`, `/`, `@`, `:`). */
  field(name: string): ShredStep {
    return { op: 'field', name };
  },
  /** Descend into a JSON array element at non-negative 0-based `index`. */
  index(index: number): ShredStep {
    return { op: 'index', index };
  },
  /** Fan out over every element of a JSON array. */
  eachElem(): ShredStep {
    return { op: 'eachElem' };
  },
  /** Fan out over every element of a JSON array while binding its 0-based `Int64` index. */
  eachElemIndexed(bind: string): ShredStep {
    return { op: 'eachElemIndexed', bind };
  },
  /** Fan out over every `(key, val)` entry of a JSON object while binding `key` (`Str`). */
  eachEntry(bind: string): ShredStep {
    return { op: 'eachEntry', bind };
  },
} as const;

function normalizeIntBound(v: number | bigint | string | null): number | string | null {
  if (v === null) return null;
  if (typeof v === 'bigint') return v.toString();
  return v;
}

/** Expression constructors matching all 6 `ShredExpr` variants (including `Coalesce`). */
export const expr = {
  /** The current JSON node itself. */
  self(): ShredExpr {
    return { op: 'self' };
  },
  /** Immediate field of the current JSON object. */
  field(name: string): ShredExpr {
    return { op: 'field', name };
  },
  /** Nested object-only field chain from the current JSON object. */
  path(...fields: ReadonlyArray<string>): ShredExpr {
    return { op: 'path', fields };
  },
  /** Lexically inherited context binding (`bind`, `eachElemIndexed`, or `eachEntry`). */
  ctx(name: string): ShredExpr {
    return { op: 'ctx', name };
  },
  /** Constant value (primitive, array/set, or canonical sentinel). */
  const(value: ShredConstValue): ShredExpr {
    return { op: 'const', value };
  },
  /** Lossless 64-bit signed integer constant (`number`, `bigint`, or exact decimal string). */
  constInt(value: number | bigint | string): ShredExpr {
    return {
      op: 'const',
      value: { $int: typeof value === 'bigint' ? value.toString() : value },
    };
  },
  /** Explicit finite floating-point constant (never conflated with `Int`). */
  constFloat(value: number): ShredExpr {
    return { op: 'const', value: { $float: value } };
  },
  /** Constant `Set` value. */
  constSet(items: ReadonlyArray<ShredConstValue>): ShredExpr {
    return { op: 'const', value: { $set: items } };
  },
  /** Constant closed/half-open `Interval` value (`null` denotes `±∞`). */
  constInterval(
    lo: number | bigint | string | null,
    hi: number | bigint | string | null,
  ): ShredExpr {
    return {
      op: 'const',
      value: {
        $interval: {
          lo: normalizeIntBound(lo),
          hi: normalizeIntBound(hi),
        },
      },
    };
  },
  /** Constant empty `Interval` (`∅`). */
  constEmptyInterval(): ShredExpr {
    return { op: 'const', value: { $interval: 'empty' } };
  },
  /** Constant `Top` sentinel. */
  constTop(): ShredExpr {
    return { op: 'const', value: { $top: true } };
  },
  /** Constant `Custom` value with `Int32` tag and lowercase hex payload. */
  constCustom(tag: number, hexPayload: string): ShredExpr {
    return { op: 'const', value: { $custom: tag, payload: hexPayload } };
  },
  /** Evaluates candidate expressions left-to-right and returns the first present non-null value. */
  coalesce(...exprs: ReadonlyArray<ShredExpr>): ShredExpr {
    return { op: 'coalesce', exprs };
  },
} as const;

/** Fluent builder for constructing an immutable `ShredRule`. */
export class ShredRuleBuilder {
  private readonly _path: ShredStep[] = [];
  private _rel?: string;
  private readonly _cols: ShredExpr[] = [];
  private readonly _bind: Array<readonly [string, ShredExpr]> = [];
  private readonly _children: ShredRule[] = [];
  private _optional = false;

  path(...steps: ReadonlyArray<ShredStep>): this {
    this._path.push(...steps);
    return this;
  }

  rel(name: string): this {
    this._rel = name;
    return this;
  }

  cols(...exprs: ReadonlyArray<ShredExpr>): this {
    this._cols.push(...exprs);
    return this;
  }

  bind(name: string, value: ShredExpr): this {
    this._bind.push([name, value]);
    return this;
  }

  child(childRule: ShredRule | ShredRuleBuilder): this {
    this._children.push(
      childRule instanceof ShredRuleBuilder ? childRule.build() : childRule,
    );
    return this;
  }

  optional(flag = true): this {
    this._optional = flag;
    return this;
  }

  build(): ShredRule {
    return {
      ...(this._path.length > 0 ? { path: [...this._path] } : {}),
      ...(this._rel !== undefined ? { rel: this._rel } : {}),
      ...(this._cols.length > 0 ? { cols: [...this._cols] } : {}),
      ...(this._bind.length > 0 ? { bind: [...this._bind] } : {}),
      ...(this._children.length > 0 ? { children: [...this._children] } : {}),
      ...(this._optional ? { optional: true } : {}),
    };
  }
}

/** Creates an immutable `ShredRule` directly from an object literal. */
export function rule(spec: ShredRule): ShredRule {
  return spec;
}

/** Starts a fluent `ShredRuleBuilder`. */
export function shredRule(): ShredRuleBuilder {
  return new ShredRuleBuilder();
}

/** Constructs an immutable `ShredSpec` from rules or `ShredRuleBuilder` instances. */
export function shredSpec(
  rules: ReadonlyArray<ShredRule | ShredRuleBuilder>,
  maxDepth?: number,
): ShredSpec {
  const built = rules.map((r) => (r instanceof ShredRuleBuilder ? r.build() : r));
  return maxDepth === undefined ? { rules: built } : { rules: built, maxDepth };
}
