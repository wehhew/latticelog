/**
 * Complete static catalog of all 51 LatticeLog built-in functions (1:1 parity
 * with `datalog/builtins.mbt` `all_builtin_fn_names()`), column types, built-in
 * lattice kinds, aggregation operators, and DSL keywords for LSP Hover & Completion.
 */

export interface BuiltinDoc {
  readonly name: string;
  readonly signature: string;
  readonly category: "interval" | "set" | "flat" | "numeric" | "string";
  readonly monotone: string;
  readonly detail: string;
}

export const BUILTIN_DOCS: ReadonlyArray<BuiltinDoc> = [
  // Interval constructors, ops & predicates (21)
  {
    name: "iv",
    signature: "iv(lo: Int, hi: Int) -> Interval",
    category: "interval",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Constructs the closed integer interval `[lo, hi]` (or `IntervalEmpty` when `lo > hi`).",
  },
  {
    name: "iv_point",
    signature: "iv_point(x: Int) -> Interval",
    category: "interval",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Constructs the singleton interval `[x, x]`.",
  },
  {
    name: "iv_empty",
    signature: "iv_empty() -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Returns the bottom (empty) interval `IntervalEmpty`.",
  },
  {
    name: "iv_top",
    signature: "iv_top() -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Returns the top (unbounded) interval `[-inf, +inf]`.",
  },
  {
    name: "iv_le",
    signature: "iv_le(x: Int) -> Interval",
    category: "interval",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Constructs the half-bounded interval `[-inf, x]`.",
  },
  {
    name: "iv_ge",
    signature: "iv_ge(x: Int) -> Interval",
    category: "interval",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Constructs the half-bounded interval `[x, +inf]`.",
  },
  {
    name: "iv_lt",
    signature: "iv_lt(x: Int) -> Interval",
    category: "interval",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Constructs the strict upper-bounded interval `[-inf, x - 1]`.",
  },
  {
    name: "iv_gt",
    signature: "iv_gt(x: Int) -> Interval",
    category: "interval",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Constructs the strict lower-bounded interval `[x + 1, +inf]`.",
  },
  {
    name: "iv_meet",
    signature: "iv_meet(a: Interval, b: Interval) -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Returns the lattice meet (intersection) of two intervals.",
  },
  {
    name: "iv_join",
    signature: "iv_join(a: Interval, b: Interval) -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Returns the lattice join (convex hull) of two intervals.",
  },
  {
    name: "iv_lo_le",
    signature: "iv_lo_le(iv: Interval, bound: Int) -> Bool",
    category: "interval",
    monotone: "monotone in arg 0",
    detail: "True iff `iv` is non-empty and its lower bound is `<= bound`.",
  },
  {
    name: "iv_hi_ge",
    signature: "iv_hi_ge(iv: Interval, bound: Int) -> Bool",
    category: "interval",
    monotone: "monotone in arg 0",
    detail: "True iff `iv` is non-empty and its upper bound is `>= bound`.",
  },
  {
    name: "iv_contains",
    signature: "iv_contains(iv: Interval, x: Int) -> Bool",
    category: "interval",
    monotone: "monotone in arg 0",
    detail: "True iff integer `x` lies within interval `iv`.",
  },
  {
    name: "iv_not_empty",
    signature: "iv_not_empty(iv: Interval) -> Bool",
    category: "interval",
    monotone: "monotone",
    detail: "True iff interval `iv` is non-empty.",
  },
  {
    name: "iv_is_empty",
    signature: "iv_is_empty(iv: Interval) -> Bool",
    category: "interval",
    monotone: "antitone (non-monotone under E006)",
    detail: "True iff interval `iv` is `IntervalEmpty`.",
  },
  {
    name: "iv_is_bounded",
    signature: "iv_is_bounded(iv: Interval) -> Bool",
    category: "interval",
    monotone: "non-monotone under E006",
    detail: "True iff `iv` is non-empty and both bounds are finite.",
  },
  {
    name: "iv_lo",
    signature: "iv_lo(iv: Interval) -> Int",
    category: "interval",
    monotone: "fallible (skips on empty/unbounded; non-monotone under E006)",
    detail: "Extracts the finite lower bound of `iv` (skips row if empty or `-inf`).",
  },
  {
    name: "iv_hi",
    signature: "iv_hi(iv: Interval) -> Int",
    category: "interval",
    monotone: "fallible (skips on empty/unbounded; non-monotone under E006)",
    detail: "Extracts the finite upper bound of `iv` (skips row if empty or `+inf`).",
  },
  {
    name: "iv_add",
    signature: "iv_add(a: Interval, b: Interval) -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Sound 64-bit saturating interval addition.",
  },
  {
    name: "iv_sub",
    signature: "iv_sub(a: Interval, b: Interval) -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Sound 64-bit saturating interval subtraction.",
  },
  {
    name: "iv_mul",
    signature: "iv_mul(a: Interval, b: Interval) -> Interval",
    category: "interval",
    monotone: "monotone",
    detail: "Sound 64-bit saturating interval multiplication (with `0 * ±inf = 0`).",
  },
  // Set ops (5)
  {
    name: "union",
    signature: "union(a: Set, b: Set) -> Set",
    category: "set",
    monotone: "monotone",
    detail: "Returns the set union of `a` and `b`.",
  },
  {
    name: "intersect",
    signature: "intersect(a: Set, b: Set) -> Set",
    category: "set",
    monotone: "monotone",
    detail: "Returns the set intersection of `a` and `b`.",
  },
  {
    name: "diff",
    signature: "diff(a: Set, b: Set) -> Set",
    category: "set",
    monotone: "monotone in arg 0, antitone in arg 1",
    detail: "Returns elements in `a` not in `b` (`a \\ b`).",
  },
  {
    name: "is_subset",
    signature: "is_subset(a: Set, b: Set) -> Bool",
    category: "set",
    monotone: "antitone in arg 0, monotone in arg 1",
    detail: "True iff every element of `a` is contained in `b` (`a ⊆ b`).",
  },
  {
    name: "size",
    signature: "size(s: Set) -> Int",
    category: "set",
    monotone: "monotone",
    detail: "Returns the cardinality of set `s`.",
  },
  // Flat constant-propagation ops (6)
  {
    name: "is_top",
    signature: "is_top(v: Any) -> Bool",
    category: "flat",
    monotone: "monotone",
    detail: "True iff `v` is the lattice `Top` (over-defined / conflict) sentinel.",
  },
  {
    name: "flat",
    signature: "flat(v: T) -> Flat<T>",
    category: "flat",
    monotone: "discrete constructor (non-monotone on active lattice args under E006)",
    detail: "Lifts a scalar value into a `Flat<T>` constant-propagation element.",
  },
  {
    name: "flat_unwrap",
    signature: "flat_unwrap(v: Flat<T>) -> T",
    category: "flat",
    monotone: "fallible (skips on Top; non-monotone under E006)",
    detail: "Unwraps a concrete `Flat<T>` value (skips row if `Top`).",
  },
  {
    name: "flat_add",
    signature: "flat_add(a: Flat<Int | Float>, b: Flat<Int | Float>) -> Flat<Int | Float>",
    category: "flat",
    monotone: "monotone",
    detail: "Constant-propagation addition (`Top` absorbs; checked 64-bit Int or finite Float arithmetic).",
  },
  {
    name: "flat_sub",
    signature: "flat_sub(a: Flat<Int | Float>, b: Flat<Int | Float>) -> Flat<Int | Float>",
    category: "flat",
    monotone: "monotone",
    detail: "Constant-propagation subtraction (`Top` absorbs; checked 64-bit Int or finite Float arithmetic).",
  },
  {
    name: "flat_mul",
    signature: "flat_mul(a: Flat<Int | Float>, b: Flat<Int | Float>) -> Flat<Int | Float>",
    category: "flat",
    monotone: "monotone",
    detail: "Constant-propagation multiplication (`Top` absorbs; checked 64-bit Int or finite Float arithmetic).",
  },
  // Numeric helpers (5)
  {
    name: "to_float",
    signature: "to_float(x: Int) -> Float",
    category: "numeric",
    monotone: "monotone",
    detail: "Converts an `Int` (`Int64`) to an IEEE-754 `Float`.",
  },
  {
    name: "to_int",
    signature: "to_int(x: Float) -> Int",
    category: "numeric",
    monotone: "monotone",
    detail: "Truncates a finite `Float` toward zero into an `Int`.",
  },
  {
    name: "abs",
    signature: "abs(x: Int | Float) -> Int | Float",
    category: "numeric",
    monotone: "scalar",
    detail: "Returns the absolute value of an `Int` or `Float`.",
  },
  {
    name: "min_val",
    signature: "min_val(a: T, b: T) -> T",
    category: "numeric",
    monotone: "monotone",
    detail: "Returns the smaller of two comparable `Int` or `Float` values.",
  },
  {
    name: "max_val",
    signature: "max_val(a: T, b: T) -> T",
    category: "numeric",
    monotone: "monotone",
    detail: "Returns the larger of two comparable `Int` or `Float` values.",
  },
  // String & conversion helpers (14)
  {
    name: "str_len",
    signature: "str_len(s: Str) -> Int",
    category: "string",
    monotone: "scalar",
    detail: "Returns the UTF-16 code unit length of string `s`.",
  },
  {
    name: "str_concat",
    signature: "str_concat(a: Str, b: Str) -> Str",
    category: "string",
    monotone: "scalar",
    detail: "Concatenates two strings `a` and `b`.",
  },
  {
    name: "str_contains",
    signature: "str_contains(haystack: Str, needle: Str) -> Bool",
    category: "string",
    monotone: "scalar",
    detail: "True iff `haystack` contains substring `needle`.",
  },
  {
    name: "str_starts_with",
    signature: "str_starts_with(s: Str, prefix: Str) -> Bool",
    category: "string",
    monotone: "scalar",
    detail: "True iff `s` begins with `prefix`.",
  },
  {
    name: "str_ends_with",
    signature: "str_ends_with(s: Str, suffix: Str) -> Bool",
    category: "string",
    monotone: "scalar",
    detail: "True iff `s` ends with `suffix`.",
  },
  {
    name: "str_lower",
    signature: "str_lower(s: Str) -> Str",
    category: "string",
    monotone: "scalar",
    detail: "Returns ASCII-lowercased copy of `s`.",
  },
  {
    name: "str_upper",
    signature: "str_upper(s: Str) -> Str",
    category: "string",
    monotone: "scalar",
    detail: "Returns ASCII-uppercased copy of `s`.",
  },
  {
    name: "str_trim",
    signature: "str_trim(s: Str) -> Str",
    category: "string",
    monotone: "scalar",
    detail: "Trims leading and trailing whitespace from `s`.",
  },
  {
    name: "str_index_of",
    signature: "str_index_of(s: Str, needle: Str) -> Int",
    category: "string",
    monotone: "scalar",
    detail: "Returns the first index of `needle` in `s`, or `-1` if absent.",
  },
  {
    name: "str_last_index_of",
    signature: "str_last_index_of(s: Str, needle: Str) -> Int",
    category: "string",
    monotone: "scalar",
    detail: "Returns the last index of `needle` in `s`, or `-1` if absent.",
  },
  {
    name: "str_slice",
    signature: "str_slice(s: Str, start: Int, end: Int) -> Str",
    category: "string",
    monotone: "scalar",
    detail: "Returns substring `s[start..end]` clamped safely to string bounds.",
  },
  {
    name: "str_split_set",
    signature: "str_split_set(s: Str, sep: Str) -> Set",
    category: "string",
    monotone: "scalar",
    detail: "Splits string `s` on separator `sep` and returns the resulting `Set` of strings.",
  },
  {
    name: "to_str",
    signature: "to_str(v: Any) -> Str",
    category: "string",
    monotone: "scalar",
    detail: "Formats any LatticeLog value as a deterministic string.",
  },
  {
    name: "parse_int",
    signature: "parse_int(s: Str) -> Int",
    category: "string",
    monotone: "fallible (skips on non-integer string; non-monotone under E006)",
    detail: "Parses a base-10 signed 64-bit integer from `s` (skips row if invalid).",
  },
];

export const BUILTIN_BY_NAME: ReadonlyMap<string, BuiltinDoc> = new Map(
  BUILTIN_DOCS.map((b) => [b.name, b]),
);

export interface LatticeKindDoc {
  readonly name: string;
  readonly insertText: string;
  readonly detail: string;
}

export const LATTICE_KIND_DOCS: ReadonlyArray<LatticeKindDoc> = [
  { name: "Min<Int>", insertText: "Min<Int>", detail: "Minimum-integer lattice (lower is stronger)." },
  { name: "Max<Int>", insertText: "Max<Int>", detail: "Maximum-integer lattice (higher is stronger)." },
  { name: "Min<Float>", insertText: "Min<Float>", detail: "Minimum-float lattice (finite IEEE-754)." },
  { name: "Max<Float>", insertText: "Max<Float>", detail: "Maximum-float lattice (finite IEEE-754)." },
  { name: "BoolOr", insertText: "BoolOr", detail: "Boolean disjunction lattice (`false <= true`)." },
  { name: "BoolAnd", insertText: "BoolAnd", detail: "Boolean conjunction lattice (`true <= false`)." },
  { name: "SetUnion", insertText: "SetUnion", detail: "Powerset union lattice (`a ∪ b`)." },
  { name: "Interval", insertText: "Interval", detail: "Integer interval lattice with threshold widening & narrowing." },
  { name: "Flat<Int>", insertText: "Flat<Int>", detail: "Flat constant-propagation lattice over `Int` (`Bottom < c < Top`)." },
  { name: "Flat<Str>", insertText: "Flat<Str>", detail: "Flat constant-propagation lattice over `Str` (`Bottom < c < Top`)." },
  { name: "Flat<Bool>", insertText: "Flat<Bool>", detail: "Flat constant-propagation lattice over `Bool` (`Bottom < c < Top`)." },
  { name: "Flat<Float>", insertText: "Flat<Float>", detail: "Flat constant-propagation lattice over `Float` (`Bottom < c < Top`)." },
];

export const COL_TYPES: ReadonlyArray<string> = [
  "Int",
  "Float",
  "Bool",
  "Str",
  "Set",
  "Interval",
  "Any",
];

export const AGG_OPS: ReadonlyArray<{ readonly name: string; readonly detail: string }> = [
  { name: "count", detail: "Counts matching tuples in the stratified body." },
  { name: "count_distinct", detail: "Counts distinct values of an expression over the stratified body." },
  { name: "sum", detail: "Sums `Int` or `Float` expressions over the stratified body." },
  { name: "min", detail: "Minimum value over the stratified body." },
  { name: "max", detail: "Maximum value over the stratified body." },
  { name: "collect_set", detail: "Collects all matched values into a `Set`." },
];

export const DSL_KEYWORDS: ReadonlyArray<{ readonly name: string; readonly detail: string }> = [
  { name: "rel", detail: "Declare a standard Datalog relation: `rel Name(col: Type, ...).`" },
  { name: "lat", detail: "Declare a lattice relation: `lat Name(key: Type; val: Lattice).`" },
  { name: "not", detail: "Stratified negation (`not Rel(...)`)." },
  { name: "let", detail: "Local expression or stratified aggregation binding (`let x = ...`)." },
  { name: "agg", detail: "Stratified aggregation expression (`agg count() over ...`)." },
  { name: "over", detail: "Introduces the body of a stratified aggregation." },
  { name: "in", detail: "Set membership predicate (`x in s`)." },
  { name: "set", detail: "Set literal constructor (`set[a, b]`)." },
  { name: "true", detail: "Boolean literal `true`." },
  { name: "false", detail: "Boolean literal `false`." },
  { name: "Top", detail: "Lattice top (`Top`) sentinel literal." },
  { name: "IntervalEmpty", detail: "Empty interval bottom literal." },
  { name: "@rule", detail: 'Rule provenance name annotation: `@rule("rule_id") Head(...) :- ...`' },
];
