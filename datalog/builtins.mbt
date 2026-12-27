///|
/// Closed compile-time enum of all 51 built-in functions.
///
/// Resolved once from AST `String` names via `lookup_builtin_op` so type-checking,
/// E006 monotonicity analysis, planning, and runtime evaluation all dispatch via
/// compact integer `br_table`s without duplicated string-match tables.
#derive(Eq)
priv enum BuiltinOp {
  // Interval constructors, ops & predicates (21)
  Iv
  IvPoint
  IvEmpty
  IvTop
  IvLe
  IvGe
  IvLt
  IvGt
  IvMeet
  IvJoin
  IvLoLe
  IvHiGe
  IvContains
  IvNotEmpty
  IvIsEmpty
  IvIsBounded
  IvLo
  IvHi
  IvAdd
  IvSub
  IvMul
  // Set ops (5)
  Union
  Intersect
  Diff
  IsSubset
  Size
  // Flat constant-propagation ops (6)
  IsTop
  Flat
  FlatUnwrap
  FlatAdd
  FlatSub
  FlatMul
  // Numeric helpers (5)
  ToFloat
  ToInt
  Abs
  MinVal
  MaxVal
  // String & conversion helpers (14)
  StrLen
  StrConcat
  StrContains
  StrStartsWith
  StrEndsWith
  StrLower
  StrUpper
  StrTrim
  StrIndexOf
  StrLastIndexOf
  StrSlice
  StrSplitSet
  ToStr
  ParseInt
}

///|
/// Compact static signature descriptor for a built-in function, driving arity
/// checks, monomorphic type checking (`check_types.mbt`), and return-type
/// inference (`plan.mbt`) from one table without heap `FixedArray` overhead.
priv enum BuiltinSig {
  Mono0(ColType)
  Mono1(ColType, ColType)
  Mono2(ColType, ColType, ColType)
  Mono3(ColType, ColType, ColType, ColType)
  Any1(ColType)
  Special(Int32, ColType?)
}

///|
fn all_builtin_fn_names() -> Array[String] {
  [
    "iv", "iv_point", "iv_empty", "iv_top", "iv_le", "iv_ge", "iv_lt", "iv_gt",
    "iv_meet", "iv_join", "iv_lo_le", "iv_hi_ge", "iv_contains", "iv_not_empty",
    "iv_is_empty", "iv_is_bounded", "iv_lo", "iv_hi", "iv_add", "iv_sub",
    "iv_mul", "union", "intersect", "diff", "is_subset", "size", "is_top",
    "flat", "flat_unwrap", "flat_add", "flat_sub", "flat_mul", "to_float",
    "to_int", "abs", "min_val", "max_val", "str_len", "str_concat",
    "str_contains", "str_starts_with", "str_ends_with", "str_lower",
    "str_upper", "str_trim", "str_index_of", "str_last_index_of", "str_slice",
    "str_split_set", "to_str", "parse_int",
  ]
}

///|
let all_builtin_names : Array[String] = all_builtin_fn_names()

///|
let all_builtin_ops : FixedArray[BuiltinOp] = [
  Iv, IvPoint, IvEmpty, IvTop, IvLe, IvGe, IvLt, IvGt, IvMeet, IvJoin, IvLoLe,
  IvHiGe, IvContains, IvNotEmpty, IvIsEmpty, IvIsBounded, IvLo, IvHi, IvAdd,
  IvSub, IvMul, Union, Intersect, Diff, IsSubset, Size, IsTop, Flat, FlatUnwrap,
  FlatAdd, FlatSub, FlatMul, ToFloat, ToInt, Abs, MinVal, MaxVal, StrLen,
  StrConcat, StrContains, StrStartsWith, StrEndsWith, StrLower, StrUpper,
  StrTrim, StrIndexOf, StrLastIndexOf, StrSlice, StrSplitSet, ToStr, ParseInt,
]

///|
/// Single canonical `String -> BuiltinOp` resolver across the entire engine (compile-time only).
fn lookup_builtin_op(name : String) -> BuiltinOp? {
  for i = 0; i < all_builtin_names.length(); i = i + 1 {
    if all_builtin_names.unsafe_get(i) == name {
      return Some(all_builtin_ops.unsafe_get(i))
    }
  }
  None
}

///|
fn builtin_op_name(op : BuiltinOp) -> String {
  for i = 0; i < all_builtin_ops.length(); i = i + 1 {
    if all_builtin_ops.unsafe_get(i) == op {
      return all_builtin_names.unsafe_get(i)
    }
  }
  ""
}

///|
fn builtin_op_sig(op : BuiltinOp) -> BuiltinSig {
  match op {
    // Interval constructors & predicates
    Iv => Mono2(Int, Int, Interval)
    IvPoint | IvLe | IvGe | IvLt | IvGt => Mono1(Int, Interval)
    IvEmpty | IvTop => Mono0(Interval)
    IvMeet | IvJoin | IvAdd | IvSub | IvMul =>
      Mono2(Interval, Interval, Interval)
    IvLoLe | IvHiGe | IvContains => Mono2(Interval, Int, Bool)
    IvNotEmpty | IvIsEmpty | IvIsBounded => Mono1(Interval, Bool)
    IvLo | IvHi => Mono1(Interval, Int)
    // Set ops
    Union | Intersect | Diff => Mono2(Set, Set, Set)
    IsSubset => Mono2(Set, Set, Bool)
    Size => Mono1(Set, Int)
    // Flat constant-propagation ops
    IsTop => Special(1, Some(Bool))
    Flat | FlatUnwrap => Special(1, None)
    FlatAdd | FlatSub | FlatMul => Special(2, None)
    // Numeric, string & conversion helpers
    ToFloat => Mono1(Int, Float)
    ToInt => Mono1(Float, Int)
    Abs => Special(1, None)
    MinVal | MaxVal => Special(2, None)
    StrLen | ParseInt => Mono1(Str, Int)
    StrConcat => Mono2(Str, Str, Str)
    StrContains | StrStartsWith | StrEndsWith => Mono2(Str, Str, Bool)
    StrLower | StrUpper | StrTrim => Mono1(Str, Str)
    StrIndexOf | StrLastIndexOf => Mono2(Str, Str, Int)
    StrSlice => Mono3(Str, Int, Int, Str)
    StrSplitSet => Mono2(Str, Str, Set)
    ToStr => Any1(Str)
  }
}

///|
fn builtin_op_arity(op : BuiltinOp) -> Int32 {
  match builtin_op_sig(op) {
    Mono0(_) => 0
    Mono1(_, _) | Any1(_) => 1
    Mono2(_, _, _) => 2
    Mono3(_, _, _, _) => 3
    Special(ar, _) => ar
  }
}

///|
fn builtin_op_fixed_ret(op : BuiltinOp) -> ColType? {
  match builtin_op_sig(op) {
    Mono0(r)
    | Mono1(_, r)
    | Mono2(_, _, r)
    | Mono3(_, _, _, r)
    | Any1(r)
    | Special(_, Some(r)) => Some(r)
    _ => None
  }
}

///|
/// Returns the fixed arity of a built-in function, or `None` if not a built-in.
fn lookup_builtin_arity(name : String) -> Int32? {
  match lookup_builtin_op(name) {
    Some(op) => Some(builtin_op_arity(op))
    None => None
  }
}

///|
fn expr_can_skip(expr : Expr) -> Bool {
  match expr {
    Call("flat_unwrap" | "iv_lo" | "iv_hi" | "parse_int", _, _) => true
    Call(_, args, _) => {
      for a in args {
        if expr_can_skip(a) {
          return true
        }
      }
      false
    }
    Unary(_, inner, _) => expr_can_skip(inner)
    Binary(_, l, r, _) => expr_can_skip(l) || expr_can_skip(r)
    LitSet(elems, _) => {
      for e in elems {
        if expr_can_skip(e) {
          return true
        }
      }
      false
    }
    _ => false
  }
}
