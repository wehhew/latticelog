///|
/// Returns the fixed arity of a built-in function, or `None` if not a built-in.
fn lookup_builtin_arity(name : String) -> Int32? {
  match name {
    // Interval constructors & predicates
    "iv" => Some(2)
    "iv_point" => Some(1)
    "iv_empty" => Some(0)
    "iv_top" => Some(0)
    "iv_le" => Some(1)
    "iv_ge" => Some(1)
    "iv_lt" => Some(1)
    "iv_gt" => Some(1)
    "iv_meet" => Some(2)
    "iv_join" => Some(2)
    "iv_lo_le" => Some(2)
    "iv_hi_ge" => Some(2)
    "iv_contains" => Some(2)
    "iv_not_empty" => Some(1)
    "iv_is_empty" => Some(1)
    "iv_is_bounded" => Some(1)
    "iv_lo" => Some(1)
    "iv_hi" => Some(1)
    "iv_add" => Some(2)
    "iv_sub" => Some(2)
    "iv_mul" => Some(2)
    // Set ops
    "union" => Some(2)
    "intersect" => Some(2)
    "diff" => Some(2)
    "is_subset" => Some(2)
    "size" => Some(1)
    // Flat constant-propagation ops
    "is_top" => Some(1)
    "flat" => Some(1)
    "flat_unwrap" => Some(1)
    "flat_add" => Some(2)
    "flat_sub" => Some(2)
    "flat_mul" => Some(2)
    // Numeric, string & conversion helpers
    "to_float" => Some(1)
    "to_int" => Some(1)
    "abs" => Some(1)
    "min_val" => Some(2)
    "max_val" => Some(2)
    "str_len" => Some(1)
    "str_concat" => Some(2)
    "str_contains" => Some(2)
    "str_starts_with" => Some(2)
    "str_ends_with" => Some(2)
    "str_lower" => Some(1)
    "str_upper" => Some(1)
    "str_trim" => Some(1)
    "str_index_of" => Some(2)
    "str_last_index_of" => Some(2)
    "str_slice" => Some(3)
    "str_split_set" => Some(2)
    "to_str" => Some(1)
    "parse_int" => Some(1)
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
