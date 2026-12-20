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
fn lookup_builtin_sig(name : String) -> BuiltinSig? {
  match name {
    // Interval constructors & predicates
    "iv" => Some(Mono2(Int, Int, Interval))
    "iv_point" | "iv_le" | "iv_ge" | "iv_lt" | "iv_gt" =>
      Some(Mono1(Int, Interval))
    "iv_empty" | "iv_top" => Some(Mono0(Interval))
    "iv_meet" | "iv_join" | "iv_add" | "iv_sub" | "iv_mul" =>
      Some(Mono2(Interval, Interval, Interval))
    "iv_lo_le" | "iv_hi_ge" | "iv_contains" => Some(Mono2(Interval, Int, Bool))
    "iv_not_empty" | "iv_is_empty" | "iv_is_bounded" =>
      Some(Mono1(Interval, Bool))
    "iv_lo" | "iv_hi" => Some(Mono1(Interval, Int))
    // Set ops
    "union" | "intersect" | "diff" => Some(Mono2(Set, Set, Set))
    "is_subset" => Some(Mono2(Set, Set, Bool))
    "size" => Some(Mono1(Set, Int))
    // Flat constant-propagation ops
    "is_top" => Some(Special(1, Some(Bool)))
    "flat" | "flat_unwrap" => Some(Special(1, None))
    "flat_add" | "flat_sub" | "flat_mul" => Some(Special(2, None))
    // Numeric, string & conversion helpers
    "to_float" => Some(Mono1(Int, Float))
    "to_int" => Some(Mono1(Float, Int))
    "abs" => Some(Special(1, None))
    "min_val" | "max_val" => Some(Special(2, None))
    "str_len" | "parse_int" => Some(Mono1(Str, Int))
    "str_concat" => Some(Mono2(Str, Str, Str))
    "str_contains" | "str_starts_with" | "str_ends_with" =>
      Some(Mono2(Str, Str, Bool))
    "str_lower" | "str_upper" | "str_trim" => Some(Mono1(Str, Str))
    "str_index_of" | "str_last_index_of" => Some(Mono2(Str, Str, Int))
    "str_slice" => Some(Mono3(Str, Int, Int, Str))
    "str_split_set" => Some(Mono2(Str, Str, Set))
    "to_str" => Some(Any1(Str))
    _ => None
  }
}

///|
/// Returns the fixed arity of a built-in function, or `None` if not a built-in.
fn lookup_builtin_arity(name : String) -> Int32? {
  match lookup_builtin_sig(name) {
    Some(Mono0(_)) => Some(0)
    Some(Mono1(_, _) | Any1(_)) => Some(1)
    Some(Mono2(_, _, _)) => Some(2)
    Some(Mono3(_, _, _, _)) => Some(3)
    Some(Special(ar, _)) => Some(ar)
    None => None
  }
}

///|
/// Returns the fixed scalar return `ColType` of a built-in function, if static.
fn lookup_builtin_fixed_ret(name : String) -> ColType? {
  match lookup_builtin_sig(name) {
    Some(Mono0(r))
    | Some(Mono1(_, r))
    | Some(Mono2(_, _, r))
    | Some(Mono3(_, _, _, r))
    | Some(Any1(r))
    | Some(Special(_, Some(r))) => Some(r)
    _ => None
  }
}

///|
fn all_builtin_fn_names() -> Array[String] {
  [
    "iv", "iv_point", "iv_empty", "iv_top", "iv_le", "iv_ge", "iv_lt", "iv_gt",
    "iv_meet", "iv_join", "iv_lo_le", "iv_hi_ge", "iv_contains",
    "iv_not_empty", "iv_is_empty", "iv_is_bounded", "iv_lo", "iv_hi", "iv_add", "iv_sub",
    "iv_mul", "union", "intersect", "diff", "is_subset", "size", "is_top", "flat",
    "flat_unwrap", "flat_add", "flat_sub", "flat_mul", "to_float", "to_int", "abs",
    "min_val", "max_val", "str_len", "str_concat", "str_contains", "str_starts_with",
    "str_ends_with", "str_lower", "str_upper", "str_trim", "str_index_of",
    "str_last_index_of", "str_slice", "str_split_set", "to_str", "parse_int",
  ]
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
