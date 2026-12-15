///|
/// Schema metadata for a declared relation or lattice relation.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) struct RelSchema {
  /// Relation name.
  name : String
  /// Internal numeric identifier assigned in declaration order.
  id : Int32
  /// Key column specifications (all columns for `rel`, key columns before `;` for `lat`).
  key_cols : Array[(String, ColType)]
  /// Optional `(val_col_name, lattice_kind)` present iff this is a `lat` relation.
  lattice : (String, LatticeKind)?
}

///|
priv enum DepEdgeKind {
  Monotone
  Strict(String)
}

///|
/// Summary of a single topological stratum for `Engine::explain_plan()`.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) struct StratumPlan {
  /// Stratum index in evaluation order (`0, 1, ...`).
  stratum : Int32
  /// Relations/lattices evaluated in this stratum.
  relations : Array[String]
  /// Whether this stratum has intra-stratum recursive rules.
  is_recursive : Bool
  /// Number of rules belonging to this stratum.
  rule_count : Int32
}

///|
/// Static compilation & stratification plan returned by `validate` / `explain_plan`.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) struct PlanSummary {
  /// Declared relations and lattices in order.
  relations : Array[RelSchema]
  /// Topological strata in evaluation order.
  strata : Array[StratumPlan]
  /// Total number of validated rules.
  rule_count : Int32
  /// Total number of ground facts in the program.
  fact_count : Int32
  /// Planned deduplicated index signatures (`"RelName[col0, col1]"`).
  indexes : Array[String]
}

///|
/// Internal static expression type distinguishing `Flat(T)` and `Custom(name)`
/// without expanding the public `ColType` surface.
#derive(Eq, @debug.Debug)
priv enum ExprType {
  Scalar(ColType)
  Flat(ColType)
  TopLit
  Custom(String)
}

///|
/// Domain-indexed monotonicity tone of an expression wrt active same-SCC lattice vars.
#derive(Eq, @debug.Debug)
priv enum ValTone {
  /// Independent of active same-SCC lattice variables.
  Discrete
  /// Monotone into target lattice domain `L`.
  Mono(LatticeKind)
  /// Non-monotone (must cross a strict stratum boundary — E006).
  NonMono
}

///|
fn lattice_expr_type(lat : LatticeKind) -> ExprType {
  match lat {
    MinInt | MaxInt => Scalar(Int)
    MinFloat | MaxFloat => Scalar(Float)
    BoolOr | BoolAnd => Scalar(Bool)
    SetUnion => Scalar(Set)
    Flat(inner) => Flat(inner)
    Interval => Scalar(Interval)
    Custom(name) => Custom(name)
  }
}

///|
fn expr_type_name(t : ExprType) -> String {
  match t {
    Scalar(c) => col_type_name(c)
    Flat(c) => "Flat<\{col_type_name(c)}>"
    TopLit => "Top"
    Custom(n) => "Custom<\{n}>"
  }
}

///|
fn col_type_name(t : ColType) -> String {
  match t {
    Int => "Int"
    Float => "Float"
    Bool => "Bool"
    Str => "Str"
    Set => "Set"
    Interval => "Interval"
    Any => "Any"
  }
}

///|
fn unify_col_type(a : ColType, b : ColType) -> ColType? {
  if a == Any {
    Some(b)
  } else if b == Any || a == b {
    Some(a)
  } else {
    None
  }
}

///|
fn unify_expr_type(a : ExprType, b : ExprType) -> ExprType? {
  match (a, b) {
    (TopLit, TopLit) => Some(TopLit)
    (TopLit, Flat(c)) | (Flat(c), TopLit) => Some(Flat(c))
    (TopLit, Scalar(Any)) | (Scalar(Any), TopLit) => Some(Flat(Any))
    (TopLit, _) | (_, TopLit) => None
    (Scalar(Any), x) | (x, Scalar(Any)) => Some(x)
    (Scalar(c1), Scalar(c2)) =>
      match unify_col_type(c1, c2) {
        Some(c) => Some(Scalar(c))
        None => None
      }
    (Flat(c1), Flat(c2)) =>
      match unify_col_type(c1, c2) {
        Some(c) => Some(Flat(c))
        None => None
      }
    (Custom(n1), Custom(n2)) => if n1 == n2 { Some(Custom(n1)) } else { None }
    _ => None
  }
}

///|
fn unify_expr_type_or_err(
  expected : ExprType,
  actual : ExprType,
  sp : Span,
  src : String,
  desc : String,
) -> ExprType raise DatalogError {
  match unify_expr_type(expected, actual) {
    Some(u) => u
    None =>
      raise DatalogError::make(
        TypeMismatch,
        "type mismatch in \{desc}: expected `\{expr_type_name(expected)}`, got `\{expr_type_name(actual)}`",
        span=sp,
        source=src,
      )
  }
}

///|
/// Returns the fixed arity of a built-in function, or `None` if not a built-in.
fn lookup_builtin_arity(name : String) -> Int32? {
  match name {
    // Interval constructors & predicates
    "iv" => Some(2)
    "iv_point" => Some(1)
    "iv_empty" => Some(0)
    "iv_top" => Some(0)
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
    "size" => Some(1)
    // Flat constant-propagation ops
    "is_top" => Some(1)
    "flat" => Some(1)
    "flat_unwrap" => Some(1)
    "flat_add" => Some(2)
    "flat_sub" => Some(2)
    "flat_mul" => Some(2)
    // Numeric & scalar helpers
    "to_float" => Some(1)
    "to_int" => Some(1)
    "abs" => Some(1)
    "min_val" => Some(2)
    "max_val" => Some(2)
    "str_len" => Some(1)
    "str_concat" => Some(2)
    "str_contains" => Some(2)
    "str_starts_with" => Some(2)
    _ => None
  }
}

///|
fn all_builtin_fn_names() -> Array[String] {
  [
    "iv", "iv_point", "iv_empty", "iv_top", "iv_lo_le", "iv_hi_ge", "iv_contains",
    "iv_not_empty", "iv_is_empty", "iv_is_bounded", "iv_lo", "iv_hi", "iv_add", "iv_sub",
    "iv_mul", "union", "intersect", "diff", "size", "is_top", "flat", "flat_unwrap",
    "flat_add", "flat_sub", "flat_mul", "to_float", "to_int", "abs", "min_val", "max_val",
    "str_len", "str_concat", "str_contains", "str_starts_with",
  ]
}

///|
/// External registry snapshot passed into static validation.
priv struct CheckEnv {
  custom_lattices : Map[String, Bool]
  custom_fns : Map[String, (Int32, Bool)] // name -> (arity, is_monotone)
}

///|
fn empty_check_env() -> CheckEnv {
  { custom_lattices: Map([]), custom_fns: Map([]), }
}

///|
priv struct DepEdge {
  from_rel : Int32
  to_rel : Int32
  kind : DepEdgeKind
  span : Span
  source : String
  is_e006 : Bool
  is_new : Bool
}

///|
/// Validated & stratified program IR ready for Stage 4 execution planning.
priv struct CheckedProgram {
  schemas : Array[RelSchema]
  name_to_id : Map[String, Int32]
  facts : Array[FactStmt]
  rules : Array[RuleStmt]
  /// Source text owning each rule in `rules` (for multi-round diagnostics).
  rule_sources : Array[String]
  /// Unified topological order over `LetBind ∪ AggBind` body indices per rule.
  rule_bind_orders : Array[Array[Int32]]
  /// Typed empty-group result type per `(rule_idx, body_idx)` AggBind.
  agg_col_types : Map[(Int32, Int32), ColType]
  /// Explicit group-by variable names per `(rule_idx, body_idx)` AggBind.
  agg_group_by : Map[(Int32, Int32), Array[String]]
  /// Stratum index for each relation ID.
  rel_stratum : Array[Int32]
  /// Ordered list of relation IDs in each stratum.
  strata_rels : Array[Array[Int32]]
  /// Rule indices assigned to each stratum (by head relation's stratum).
  strata_rules : Array[Array[Int32]]
  /// Whether each stratum is recursive.
  strata_recursive : Array[Bool]
  /// Inter-stratum edges: `stratum_edges[from_stratum]` -> `(to_stratum, is_strict)`.
  stratum_edges : Array[Array[(Int32, Bool)]]
  /// Source text of the most recently checked program unit.
  source : String
}

///|
fn find_rel_schema(
  schemas : Array[RelSchema],
  name_to_id : Map[String, Int32],
  name : String,
  sp : Span,
  src : String,
  env : CheckEnv,
  in_neg : Bool,
) -> RelSchema raise DatalogError {
  match name_to_id.get(name) {
    Some(id) => schemas[id]
    None => {
      if in_neg &&
        (lookup_builtin_arity(name) is Some(_) || env.custom_fns.contains(name)) {
        raise DatalogError::make(
          UnknownRelation,
          "`\{name}` is a function, not a relation; `not` is reserved for relation negation",
          span=sp,
          source=src,
          hint="use `!\{name}(...)` for boolean negation",
        )
      }
      let names : Array[String] = Array(capacity=schemas.length())
      for s in schemas {
        names.push(s.name)
      }
      let hint = match suggest_closest(name, names) {
        Some(sug) => Some("did you mean `\{sug}`?")
        None =>
          Some(
            "declare it with `rel \{name}(...).` or `lat \{name}(...; ...).`",
          )
      }
      raise DatalogError::make(
        UnknownRelation,
        "undeclared relation `\{name}`",
        span=sp,
        source=src,
        hint?,
      )
    }
  }
}

///|
fn check_atom_arity(
  schema : RelSchema,
  key_len : Int32,
  has_lat : Bool,
  sp : Span,
  src : String,
) -> Unit raise DatalogError {
  match schema.lattice {
    None => {
      if has_lat {
        raise DatalogError::make(
          TypeMismatch,
          "relation `\{schema.name}` is a `rel`, not a `lat`; unexpected `;`",
          span=sp,
          source=src,
          hint="remove `;` or declare `lat \{schema.name}(...; ...).`",
        )
      }
      if key_len != schema.key_cols.length() {
        raise DatalogError::make(
          TypeMismatch,
          "relation `\{schema.name}` expects \{schema.key_cols.length()} column(s), got \{key_len}",
          span=sp,
          source=src,
        )
      }
    }
    Some(_) => {
      if !has_lat {
        raise DatalogError::make(
          TypeMismatch,
          "lattice relation `\{schema.name}` requires `;` separating key columns from the lattice value column",
          span=sp,
          source=src,
          hint="write `\{schema.name}(...; val)` or `\{schema.name}(...; _)`",
        )
      }
      if key_len != schema.key_cols.length() {
        raise DatalogError::make(
          TypeMismatch,
          "lattice `\{schema.name}` expects \{schema.key_cols.length()} key column(s) before `;`, got \{key_len}",
          span=sp,
          source=src,
        )
      }
    }
  }
}

///|
fn collect_expr_vars(expr : Expr, out : Array[(String, Span)]) -> Unit {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => ()
    Var(name, sp) => out.push((name, sp))
    Unary(_, inner, _) => collect_expr_vars(inner, out)
    Binary(_, l, r, _) => {
      collect_expr_vars(l, out)
      collect_expr_vars(r, out)
    }
    LitSet(elems, _) =>
      for e in elems {
        collect_expr_vars(e, out)
      }
    Call(_, args, _) =>
      for a in args {
        collect_expr_vars(a, out)
      }
  }
}

///|
fn check_pattern_literal_type(
  pat : Pattern,
  expected : ExprType,
  src : String,
  desc : String,
) -> Unit raise DatalogError {
  match pat {
    Wildcard(_) | Var(_, _) => ()
    LitInt(_, sp) =>
      match expected {
        Flat(Int | Any) => ()
        _ =>
          ignore(unify_expr_type_or_err(expected, Scalar(Int), sp, src, desc))
      }
    LitFloat(_, sp) =>
      match expected {
        Flat(Float | Any) => ()
        _ =>
          ignore(unify_expr_type_or_err(expected, Scalar(Float), sp, src, desc))
      }
    LitBool(_, sp) =>
      match expected {
        Flat(Bool | Any) => ()
        _ =>
          ignore(unify_expr_type_or_err(expected, Scalar(Bool), sp, src, desc))
      }
    LitStr(_, sp) =>
      match expected {
        Flat(Str | Any) => ()
        _ =>
          ignore(unify_expr_type_or_err(expected, Scalar(Str), sp, src, desc))
      }
    LitTop(sp) =>
      if !(expected is Flat(_)) && expected != Scalar(Any) {
        raise DatalogError::make(
          TypeMismatch,
          "`Top` pattern is only valid for `Flat<T>` columns in \{desc}",
          span=sp,
          source=src,
        )
      }
    LitIntervalEmpty(sp) =>
      ignore(unify_expr_type_or_err(expected, Scalar(Interval), sp, src, desc))
  }
}

///|
fn expr_to_pattern(
  e : Expr,
  rel_name : String,
  src : String,
) -> Pattern raise DatalogError {
  match e {
    Var(name, sp) => Var(name, sp)
    LitInt(v, sp) => LitInt(v, sp)
    LitFloat(d, sp) => LitFloat(d, sp)
    LitBool(b, sp) => LitBool(b, sp)
    LitStr(s, sp) => LitStr(s, sp)
    LitTop(sp) => LitTop(sp)
    LitIntervalEmpty(sp) => LitIntervalEmpty(sp)
    _ =>
      raise DatalogError::make(
        Syntax,
        "complex expression is not allowed inside body atom `\{rel_name}(...)`",
        span=e.span(),
        source=src,
        hint="bind the computed value with `let v = ...` or write a filter expression",
      )
  }
}

///|
/// Purely disambiguates `Ident(args...)` body items against declared relations
/// vs built-in/custom functions, returning a new resolved body array without
/// mutating the parsed AST.
fn resolve_rule_body_calls(
  body : Array[BodyItem],
  schemas : Array[RelSchema],
  name_to_id : Map[String, Int32],
  env : CheckEnv,
  src : String,
) -> Array[BodyItem] raise DatalogError {
  let out : Array[BodyItem] = Array(capacity=body.length())
  for item in body {
    match item {
      Filter(Call(name, args, sp)) =>
        if name_to_id.contains(name) {
          let pats : Array[Pattern] = Array(capacity=args.length())
          for a in args {
            pats.push(expr_to_pattern(a, name, src))
          }
          out.push(PosAtom({ rel: name, keys: pats, lat_val: None, span: sp, }))
        } else if lookup_builtin_arity(name) is None &&
          !env.custom_fns.contains(name) {
          let candidates : Array[String] = []
          for s in schemas {
            candidates.push(s.name)
          }
          for bn in all_builtin_fn_names() {
            candidates.push(bn)
          }
          env.custom_fns.each(fn(k, _) { candidates.push(k) })
          let hint = match suggest_closest(name, candidates) {
            Some(sug) => Some("did you mean `\{sug}`?")
            None =>
              Some(
                "declare relation `\{name}` or register function `\{name}` via `engine.register_fn(...)`",
              )
          }
          raise DatalogError::make(
            UnknownRelation,
            "undeclared relation or unknown function `\{name}`",
            span=sp,
            source=src,
            hint?,
          )
        } else {
          out.push(item)
        }
      _ => out.push(item)
    }
  }
  out
}

///|
/// Checks that `t` is a numeric scalar (`Int` or `Float`, or `Any`), returning
/// its unified numeric `ColType`.
fn check_numeric_scalar(
  t : ExprType,
  sp : Span,
  src : String,
  desc : String,
) -> ColType raise DatalogError {
  match t {
    Scalar(Int) => Int
    Scalar(Float) => Float
    Scalar(Any) => Any
    _ =>
      raise DatalogError::make(
        TypeMismatch,
        "expected numeric (`Int` or `Float`) in \{desc}, got `\{expr_type_name(t)}`",
        span=sp,
        source=src,
      )
  }
}

///|
/// Checks an argument to `flat_add`/`flat_sub`/`flat_mul`, allowing implicit
/// lifting from `Scalar(Int|Float)` to `Flat(Int|Float)`.
fn check_flat_numeric_arg(
  t : ExprType,
  sp : Span,
  src : String,
  fn_name : String,
) -> ColType raise DatalogError {
  match t {
    Flat(Int) | Scalar(Int) => Int
    Flat(Float) | Scalar(Float) => Float
    Flat(Any) | Scalar(Any) | TopLit => Any
    _ =>
      raise DatalogError::make(
        TypeMismatch,
        "`\{fn_name}` expects numeric `Flat<Int|Float>` or scalar `Int|Float`, got `\{expr_type_name(t)}`",
        span=sp,
        source=src,
      )
  }
}

///|
/// Full Pass-2 expression type checker (also checks variable binding & function arity).
fn check_expr_type(
  expr : Expr,
  var_types : Map[String, ExprType],
  env : CheckEnv,
  src : String,
  context_desc : String,
) -> ExprType raise DatalogError {
  match expr {
    LitInt(_) => Scalar(Int)
    LitFloat(_) => Scalar(Float)
    LitBool(_) => Scalar(Bool)
    LitStr(_) => Scalar(Str)
    LitTop(_) => TopLit
    LitIntervalEmpty(_) => Scalar(Interval)
    LitSet(elems, _) => {
      for e in elems {
        ignore(check_expr_type(e, var_types, env, src, "set literal"))
      }
      Scalar(Set)
    }
    Var(name, sp) =>
      match var_types.get(name) {
        Some(t) => t
        None => {
          let candidates : Array[String] = []
          var_types.each(fn(k, _) { candidates.push(k) })
          let hint = match suggest_closest(name, candidates) {
            Some(sug) =>
              Some(
                "did you mean `\{sug}`? Variables must be bound in a positive body atom.",
              )
            None =>
              Some(
                "bind `\{name}` in a positive body atom (Range Restriction).",
              )
          }
          raise DatalogError::make(
            UnboundVariable,
            "unbound variable `\{name}` in \{context_desc}",
            span=sp,
            source=src,
            hint?,
          )
        }
      }
    Unary(Neg, inner, sp) => {
      let it = check_expr_type(inner, var_types, env, src, context_desc)
      Scalar(check_numeric_scalar(it, sp, src, "unary `-`"))
    }
    Unary(Not, inner, sp) => {
      let it = check_expr_type(inner, var_types, env, src, context_desc)
      ignore(unify_expr_type_or_err(Scalar(Bool), it, sp, src, "unary `!`"))
      Scalar(Bool)
    }
    Binary(op, l, r, sp) => {
      let lt = check_expr_type(l, var_types, env, src, context_desc)
      let rt = check_expr_type(r, var_types, env, src, context_desc)
      match op {
        Or | And => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Bool),
              lt,
              l.span(),
              src,
              "boolean op",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Bool),
              rt,
              r.span(),
              src,
              "boolean op",
            ),
          )
          Scalar(Bool)
        }
        Add | Sub | Mul | Div => {
          let lc = check_numeric_scalar(lt, l.span(), src, "arithmetic")
          let rc = check_numeric_scalar(rt, r.span(), src, "arithmetic")
          match unify_col_type(lc, rc) {
            Some(c) => Scalar(c)
            None =>
              raise DatalogError::make(
                TypeMismatch,
                "cannot mix `\{col_type_name(lc)}` and `\{col_type_name(rc)}` in arithmetic",
                span=sp,
                source=src,
                hint="convert explicitly with `to_float(...)` or `to_int(...)`",
              )
          }
        }
        Mod => {
          ignore(
            unify_expr_type_or_err(Scalar(Int), lt, l.span(), src, "modulo `%`"),
          )
          ignore(
            unify_expr_type_or_err(Scalar(Int), rt, r.span(), src, "modulo `%`"),
          )
          Scalar(Int)
        }
        Lt | Le | Gt | Ge => {
          let check_ord = fn(
            t : ExprType,
            s : Span,
          ) -> ColType raise DatalogError {
            match t {
              Scalar(Int) => Int
              Scalar(Float) => Float
              Scalar(Str) => Str
              Scalar(Any) => Any
              _ =>
                raise DatalogError::make(
                  TypeMismatch,
                  "ordered comparison expects `Int`, `Float`, or `Str`, got `\{expr_type_name(t)}`",
                  span=s,
                  source=src,
                )
            }
          }
          let lc = check_ord(lt, l.span())
          let rc = check_ord(rt, r.span())
          if unify_col_type(lc, rc) is None {
            raise DatalogError::make(
              TypeMismatch,
              "cannot compare `\{col_type_name(lc)}` with `\{col_type_name(rc)}`",
              span=sp,
              source=src,
            )
          }
          Scalar(Bool)
        }
        Eq | Ne => {
          let ok = match (lt, rt) {
            (TopLit, Flat(_) | TopLit | Scalar(Any))
            | (Flat(_) | Scalar(Any), TopLit) => true
            (TopLit, _) | (_, TopLit) => false
            (Flat(c1), Scalar(c2)) | (Scalar(c2), Flat(c1)) =>
              unify_col_type(c1, c2) is Some(_)
            _ => unify_expr_type(lt, rt) is Some(_)
          }
          if !ok {
            raise DatalogError::make(
              TypeMismatch,
              "cannot compare `\{expr_type_name(lt)}` with `\{expr_type_name(rt)}`",
              span=sp,
              source=src,
            )
          }
          Scalar(Bool)
        }
        In | NotIn => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Set),
              rt,
              r.span(),
              src,
              "right operand of `in`",
            ),
          )
          Scalar(Bool)
        }
      }
    }
    Call(name, args, sp) => {
      let expected_arity : Int32? = match lookup_builtin_arity(name) {
        Some(ar) => Some(ar)
        None =>
          match env.custom_fns.get(name) {
            Some((ar, _)) => Some(ar)
            None => None
          }
      }
      match expected_arity {
        None => {
          let known = all_builtin_fn_names()
          env.custom_fns.each(fn(k, _) { known.push(k) })
          let hint = match suggest_closest(name, known) {
            Some(sug) => Some("did you mean `\{sug}`?")
            None =>
              Some("register custom functions via `engine.register_fn(...)`")
          }
          raise DatalogError::make(
            UnknownFunction,
            "unknown function `\{name}`",
            span=sp,
            source=src,
            hint?,
          )
        }
        Some(ar) =>
          if ar >= 0 && args.length() != ar {
            raise DatalogError::make(
              TypeMismatch,
              "function `\{name}` expects \{ar} argument(s), got \{args.length()}",
              span=sp,
              source=src,
            )
          }
      }
      let arg_types : Array[ExprType] = Array(capacity=args.length())
      for a in args {
        arg_types.push(
          check_expr_type(a, var_types, env, src, "argument to `\{name}`"),
        )
      }
      match name {
        "iv" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[0],
              args[0].span(),
              src,
              "`iv`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[1],
              args[1].span(),
              src,
              "`iv`",
            ),
          )
          Scalar(Interval)
        }
        "iv_point" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[0],
              args[0].span(),
              src,
              "`iv_point`",
            ),
          )
          Scalar(Interval)
        }
        "iv_empty" | "iv_top" => Scalar(Interval)
        "iv_lo" | "iv_hi" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Interval),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Int)
        }
        "iv_lo_le" | "iv_hi_ge" | "iv_contains" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Interval),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[1],
              args[1].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Bool)
        }
        "iv_not_empty" | "iv_is_empty" | "iv_is_bounded" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Interval),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Bool)
        }
        "iv_add" | "iv_sub" | "iv_mul" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Interval),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Interval),
              arg_types[1],
              args[1].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Interval)
        }
        "union" | "intersect" | "diff" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Set),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Set),
              arg_types[1],
              args[1].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Set)
        }
        "size" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Set),
              arg_types[0],
              args[0].span(),
              src,
              "`size`",
            ),
          )
          Scalar(Int)
        }
        "is_top" => {
          if !(arg_types[0] is (Flat(_) | TopLit | Scalar(Any))) {
            raise DatalogError::make(
              TypeMismatch,
              "`is_top` expects `Flat<T>`, got `\{expr_type_name(arg_types[0])}`",
              span=args[0].span(),
              source=src,
            )
          }
          Scalar(Bool)
        }
        "flat" =>
          match arg_types[0] {
            Scalar(c) | Flat(c) => Flat(c)
            TopLit => Flat(Any)
            Custom(_) =>
              raise DatalogError::make(
                TypeMismatch,
                "`flat` expects a scalar value, got `\{expr_type_name(arg_types[0])}`",
                span=args[0].span(),
                source=src,
              )
          }
        "flat_unwrap" =>
          match arg_types[0] {
            Flat(c) => Scalar(c)
            TopLit | Scalar(Any) => Scalar(Any)
            _ =>
              raise DatalogError::make(
                TypeMismatch,
                "`flat_unwrap` expects `Flat<T>`, got `\{expr_type_name(arg_types[0])}`",
                span=args[0].span(),
                source=src,
              )
          }
        "flat_add" | "flat_sub" | "flat_mul" => {
          let c0 = check_flat_numeric_arg(
            arg_types[0],
            args[0].span(),
            src,
            name,
          )
          let c1 = check_flat_numeric_arg(
            arg_types[1],
            args[1].span(),
            src,
            name,
          )
          match unify_col_type(c0, c1) {
            Some(c) => Flat(c)
            None =>
              raise DatalogError::make(
                TypeMismatch,
                "`\{name}` cannot mix `\{col_type_name(c0)}` and `\{col_type_name(c1)}`",
                span=sp,
                source=src,
              )
          }
        }
        "to_float" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[0],
              args[0].span(),
              src,
              "`to_float`",
            ),
          )
          Scalar(Float)
        }
        "to_int" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Float),
              arg_types[0],
              args[0].span(),
              src,
              "`to_int`",
            ),
          )
          Scalar(Int)
        }
        "abs" =>
          Scalar(
            check_numeric_scalar(arg_types[0], args[0].span(), src, "`abs`"),
          )
        "min_val" | "max_val" => {
          let c0 = check_numeric_scalar(
            arg_types[0],
            args[0].span(),
            src,
            "`\{name}`",
          )
          let c1 = check_numeric_scalar(
            arg_types[1],
            args[1].span(),
            src,
            "`\{name}`",
          )
          match unify_col_type(c0, c1) {
            Some(c) => Scalar(c)
            None =>
              raise DatalogError::make(
                TypeMismatch,
                "`\{name}` cannot mix `\{col_type_name(c0)}` and `\{col_type_name(c1)}`",
                span=sp,
                source=src,
              )
          }
        }
        "str_len" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`str_len`",
            ),
          )
          Scalar(Int)
        }
        "str_concat" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`str_concat`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[1],
              args[1].span(),
              src,
              "`str_concat`",
            ),
          )
          Scalar(Str)
        }
        "str_contains" | "str_starts_with" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[1],
              args[1].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Bool)
        }
        _ => Scalar(Any) // custom registered fn
      }
    }
  }
}

///|
/// Checks a ground-fact or rule-head lattice value expression against `lat`,
/// permitting implicit lifting from `Scalar(T)` into `Flat(T)` and restricting
/// `Top` (`TopLit`) strictly to `Flat(_)`.
fn check_lattice_val_expr_type(
  lat : LatticeKind,
  expr : Expr,
  var_types : Map[String, ExprType],
  env : CheckEnv,
  src : String,
  desc : String,
) -> Unit raise DatalogError {
  let actual = check_expr_type(expr, var_types, env, src, desc)
  let expected = lattice_expr_type(lat)
  match (expected, actual) {
    (Flat(ec), Scalar(ac)) =>
      if unify_col_type(ec, ac) is None {
        raise DatalogError::make(
          TypeMismatch,
          "type mismatch in \{desc}: expected `\{expr_type_name(expected)}` (or liftable `\{col_type_name(ec)}`), got `\{col_type_name(ac)}`",
          span=expr.span(),
          source=src,
        )
      }
    _ =>
      ignore(unify_expr_type_or_err(expected, actual, expr.span(), src, desc))
  }
}

///|
fn is_nonneg_numeric_literal(e : Expr) -> Bool {
  match e {
    LitInt(v, _) => v >= 0L
    LitFloat(d, _) => d >= 0.0
    _ => false
  }
}

///|
fn is_non_discrete(active_tone : Map[String, ValTone], vname : String) -> Bool {
  match active_tone.get(vname) {
    Some(Discrete) | None => false
    Some(_) => true
  }
}

///|
fn lattice_kinds_compatible(a : LatticeKind, b : LatticeKind) -> Bool {
  match (a, b) {
    (Flat(c1), Flat(c2)) => unify_col_type(c1, c2) is Some(_)
    _ => a == b
  }
}

///|
fn combine_same_mono(a : ValTone, b : ValTone) -> ValTone {
  match (a, b) {
    (Discrete, x) | (x, Discrete) => x
    (Mono(Flat(c1)), Mono(Flat(c2))) =>
      match unify_col_type(c1, c2) {
        Some(u) => Mono(Flat(u))
        None => NonMono
      }
    (Mono(l1), Mono(l2)) => if l1 == l2 { Mono(l1) } else { NonMono }
    _ => NonMono
  }
}

///|
fn is_ordered_num_lattice(l : LatticeKind) -> Bool {
  match l {
    MinInt | MaxInt | MinFloat | MaxFloat => true
    _ => false
  }
}

///|
fn expr_can_skip(expr : Expr) -> Bool {
  match expr {
    Call("flat_unwrap" | "iv_lo" | "iv_hi", _, _) => true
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

///|
/// Computes domain-indexed `ValTone` for `expr` wrt `active_tone`.
fn eval_expr_tone(
  expr : Expr,
  active_tone : Map[String, ValTone],
  env : CheckEnv,
) -> ValTone {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => Discrete
    Var(name, _) =>
      match active_tone.get(name) {
        Some(t) => t
        None => Discrete
      }
    Unary(Neg, inner, _) =>
      if eval_expr_tone(inner, active_tone, env) == Discrete {
        Discrete
      } else {
        NonMono
      }
    Unary(Not, inner, _) =>
      match eval_expr_tone(inner, active_tone, env) {
        Discrete => Discrete
        Mono(BoolAnd) => Mono(BoolOr)
        _ => NonMono
      }
    Binary(op, l, r, _) => {
      let tl = eval_expr_tone(l, active_tone, env)
      let tr = eval_expr_tone(r, active_tone, env)
      match op {
        Or | And => {
          let base = match (tl, tr) {
            (Discrete, Discrete) => Discrete
            (Discrete, Mono(BoolOr | BoolAnd)) => tr
            (Mono(BoolOr | BoolAnd), Discrete) => tl
            (Mono(BoolOr), Mono(BoolOr)) => Mono(BoolOr)
            (Mono(BoolAnd), Mono(BoolAnd)) => Mono(BoolAnd)
            _ => NonMono
          }
          // Kleene 3VL: `Skip && false = false > Bottom = Skip && true` is anti-monotone on lifted `BoolOr`;
          // dually `Skip || true = true > Bottom = Skip || false` is anti-monotone on lifted `BoolAnd`.
          let skip_hazard = match (op, base) {
            (And, Mono(BoolOr)) | (Or, Mono(BoolAnd)) =>
              expr_can_skip(l) || expr_can_skip(r)
            _ => false
          }
          if skip_hazard {
            NonMono
          } else {
            base
          }
        }
        Add =>
          match combine_same_mono(tl, tr) {
            Discrete => Discrete
            Mono(lat) if is_ordered_num_lattice(lat) => Mono(lat)
            _ => NonMono
          }
        Sub =>
          if tr != Discrete {
            NonMono
          } else {
            match tl {
              Discrete => Discrete
              Mono(lat) if is_ordered_num_lattice(lat) => Mono(lat)
              _ => NonMono
            }
          }
        Mul =>
          if tl == Discrete && tr == Discrete {
            Discrete
          } else if tl == Discrete && is_nonneg_numeric_literal(l) {
            match tr {
              Mono(lat) if is_ordered_num_lattice(lat) => Mono(lat)
              _ => NonMono
            }
          } else if tr == Discrete && is_nonneg_numeric_literal(r) {
            match tl {
              Mono(lat) if is_ordered_num_lattice(lat) => Mono(lat)
              _ => NonMono
            }
          } else {
            NonMono
          }
        Div | Mod =>
          if tl == Discrete && tr == Discrete {
            Discrete
          } else {
            NonMono
          }
        Lt | Le =>
          match (tl, tr) {
            (Discrete, Discrete) => Discrete
            (Mono(MinInt | MinFloat), Discrete) => Mono(BoolOr)
            (Discrete, Mono(MaxInt | MaxFloat)) => Mono(BoolOr)
            _ => NonMono
          }
        Gt | Ge =>
          match (tl, tr) {
            (Discrete, Discrete) => Discrete
            (Mono(MaxInt | MaxFloat), Discrete) => Mono(BoolOr)
            (Discrete, Mono(MinInt | MinFloat)) => Mono(BoolOr)
            _ => NonMono
          }
        Eq =>
          if tl == Discrete && tr == Discrete {
            Discrete
          } else {
            match (l, r) {
              (LitBool(true, _), _) if tr == Mono(BoolOr) => Mono(BoolOr)
              (_, LitBool(true, _)) if tl == Mono(BoolOr) => Mono(BoolOr)
              (LitBool(false, _), _) if tr == Mono(BoolAnd) => Mono(BoolOr)
              (_, LitBool(false, _)) if tl == Mono(BoolAnd) => Mono(BoolOr)
              (LitTop(_), _) if tr is Mono(Flat(_)) => Mono(BoolOr)
              (_, LitTop(_)) if tl is Mono(Flat(_)) => Mono(BoolOr)
              _ => NonMono
            }
          }
        Ne => if tl == Discrete && tr == Discrete { Discrete } else { NonMono }
        In =>
          if tl != Discrete {
            NonMono
          } else {
            match tr {
              Discrete => Discrete
              Mono(SetUnion) => Mono(BoolOr)
              _ => NonMono
            }
          }
        NotIn =>
          if tl == Discrete && tr == Discrete {
            Discrete
          } else {
            NonMono
          }
      }
    }
    LitSet(elems, _) => {
      for e in elems {
        if eval_expr_tone(e, active_tone, env) != Discrete {
          return NonMono
        }
      }
      Discrete
    }
    Call(name, args, _) => {
      let tones : Array[ValTone] = Array(capacity=args.length())
      let mut all_disc = true
      for a in args {
        let t = eval_expr_tone(a, active_tone, env)
        if t != Discrete {
          all_disc = false
        }
        tones.push(t)
      }
      if all_disc {
        return Discrete
      }
      match name {
        // Only legal same-SCC interval predicates
        "iv_lo_le" | "iv_hi_ge" | "iv_contains" =>
          if tones[0] == Mono(Interval) && tones[1] == Discrete {
            Mono(BoolOr)
          } else {
            NonMono
          }
        "iv_not_empty" =>
          if tones[0] == Mono(Interval) {
            Mono(BoolOr)
          } else {
            NonMono
          }
        // Monotone interval arithmetic
        "iv_add" | "iv_sub" | "iv_mul" =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(Interval) => Mono(Interval)
            _ => NonMono
          }
        // Discrete-only interval / flat / scalar functions
        "iv"
        | "iv_point"
        | "iv_lo"
        | "iv_hi"
        | "iv_is_empty"
        | "iv_is_bounded"
        | "flat"
        | "flat_unwrap"
        | "abs"
        | "str_len"
        | "str_concat"
        | "str_contains"
        | "str_starts_with" => NonMono
        // Set ops
        "union" | "intersect" =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(SetUnion) => Mono(SetUnion)
            _ => NonMono
          }
        "diff" =>
          if tones[1] == Discrete && tones[0] == Mono(SetUnion) {
            Mono(SetUnion)
          } else {
            NonMono
          }
        "size" =>
          if tones[0] == Mono(SetUnion) {
            Mono(MaxInt)
          } else {
            NonMono
          }
        // Flat ops
        "is_top" =>
          if tones[0] is Mono(Flat(_)) {
            Mono(BoolOr)
          } else {
            NonMono
          }
        "flat_add" | "flat_sub" | "flat_mul" =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(Flat(c)) => Mono(Flat(c))
            _ => NonMono
          }
        // Numeric monotone ops & conversions
        "min_val" | "max_val" =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(lat) if is_ordered_num_lattice(lat) => Mono(lat)
            _ => NonMono
          }
        "to_float" =>
          match tones[0] {
            Mono(MinInt) => Mono(MinFloat)
            Mono(MaxInt) => Mono(MaxFloat)
            _ => NonMono
          }
        "to_int" =>
          match tones[0] {
            Mono(MinFloat) => Mono(MinInt)
            Mono(MaxFloat) => Mono(MaxInt)
            _ => NonMono
          }
        _ =>
          match env.custom_fns.get(name) {
            Some((_, true)) => {
              let mut acc = Discrete
              for t in tones {
                acc = combine_same_mono(acc, t)
              }
              acc
            }
            _ => NonMono
          }
      }
    }
  }
}

///|
/// Checks whether a rule is monotone wrt `active_atom_indices` using `ValTone`.
fn check_rule_monotonicity(
  rule : RuleStmt,
  head_schema : RelSchema,
  body_schemas : Array[RelSchema?],
  let_order : Array[Int32],
  active_atom_indices : Map[Int32, Bool],
  env : CheckEnv,
) -> (String, Span)? {
  let active_tone : Map[String, ValTone] = Map([])
  let active_lat_owner : Map[String, Int32] = Map([])

  // 0. Bind active lattice variables and reject constant patterns / duplicate active joins
  for idx = 0; idx < rule.body.length(); idx = idx + 1 {
    if !active_atom_indices.contains(idx) {
      continue
    }
    match rule.body[idx] {
      PosAtom(atom) =>
        match body_schemas[idx] {
          Some(sch) =>
            match (sch.lattice, atom.lat_val) {
              (Some((_, lat_kind)), Some(pat)) =>
                match pat {
                  Wildcard(_) => ()
                  Var(vname, vsp) =>
                    if active_lat_owner.contains(vname) {
                      return Some(
                        (
                          "E006: lattice variable `\{vname}` joined across multiple body atoms in the same stratum",
                          vsp,
                        ),
                      )
                    } else {
                      active_lat_owner[vname] = idx
                      active_tone[vname] = Mono(lat_kind)
                    }
                  _ =>
                    return Some(
                      (
                        "E006: constant equality pattern in lattice column of `\{atom.rel}` is non-monotone",
                        pat.span(),
                      ),
                    )
                }
              _ => ()
            }
          None => ()
        }
      _ => ()
    }
  }

  // Pass A: compute tone for all `let` bindings in unified topological DAG order
  for b_idx in let_order {
    match rule.body[b_idx] {
      LetBind(target~, expr~, ..) => {
        if active_lat_owner.contains(target) {
          return Some(
            (
              "E006: `let \{target}` unified with active same-stratum lattice variable",
              expr.span(),
            ),
          )
        }
        let tone = eval_expr_tone(expr, active_tone, env)
        if tone == NonMono {
          return Some(
            (
              "E006: non-monotone `let \{target}` expression on same-stratum lattice variable",
              expr.span(),
            ),
          )
        }
        active_tone[target] = tone
      }
      _ => ()
    }
  }

  // Pass B: verify no non-discrete variable escapes into key columns, cross-atom
  // lattice joins (including `let`-aliased vars on `atom.lat_val`), `not`, or `agg`.
  for idx = 0; idx < rule.body.length(); idx = idx + 1 {
    match rule.body[idx] {
      PosAtom(atom) => {
        for kp in atom.keys {
          if kp is Var(vname, vsp) && is_non_discrete(active_tone, vname) {
            return Some(
              (
                "E006: lattice variable `\{vname}` escapes into key column of `\{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) &&
          active_lat_owner.get(vname) != Some(idx) {
          return Some(
            (
              "E006: non-discrete variable `\{vname}` matched in lattice column of `\{atom.rel}`",
              vsp,
            ),
          )
        }
      }
      NegAtom(atom, _) => {
        for kp in atom.keys {
          if kp is Var(vname, vsp) && is_non_discrete(active_tone, vname) {
            return Some(
              (
                "E006: lattice variable `\{vname}` used inside negated atom `not \{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) {
          return Some(
            (
              "E006: lattice variable `\{vname}` used inside negated atom `not \{atom.rel}`",
              vsp,
            ),
          )
        }
      }
      AggBind(atom~, ..) => {
        for kp in atom.keys {
          if kp is Var(vname, vsp) && is_non_discrete(active_tone, vname) {
            return Some(
              (
                "E006: lattice variable `\{vname}` used as group-by key in `agg over \{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) {
          return Some(
            (
              "E006: lattice variable `\{vname}` used inside `agg over \{atom.rel}`",
              vsp,
            ),
          )
        }
      }
      LetBind(_) | Filter(_) => ()
    }
  }

  // Pass C: Filter must have tone `Discrete` or `Mono(BoolOr)` (rejects bare `BoolAnd`, etc.)
  for item in rule.body {
    if item is Filter(e) {
      let t = eval_expr_tone(e, active_tone, env)
      if t != Discrete && t != Mono(BoolOr) {
        return Some(
          (
            "E006: non-monotone or anti-monotone filter on lattice variable in the same stratum",
            e.span(),
          ),
        )
      }
    }
  }

  // Pass D: Head keys must be `Discrete`; Head lattice value must be `Discrete` or `Mono(head_lat)`
  for ke in rule.head.keys {
    if eval_expr_tone(ke, active_tone, env) != Discrete {
      return Some(
        (
          "E006: lattice variable escapes into key column of head `\{rule.head.rel}`",
          ke.span(),
        ),
      )
    }
  }
  match (head_schema.lattice, rule.head.lat_val) {
    (Some((_, head_lat)), Some(ve)) => {
      let t = eval_expr_tone(ve, active_tone, env)
      let ok = match t {
        Discrete => true
        Mono(src_lat) => lattice_kinds_compatible(src_lat, head_lat)
        NonMono => false
      }
      if !ok {
        return Some(
          (
            "E006: head value expression of `\{rule.head.rel}` is non-monotone or antitone wrt target lattice",
            ve.span(),
          ),
        )
      }
    }
    _ => ()
  }
  None
}

///|
/// Topologically orders `LetBind ∪ AggBind` body items as a single acyclic DAG.
///
/// Rejects duplicate `let` targets, `agg` shadowing any `PosAtom`/`let`/`agg`
/// target, and any cycle across `let` and `agg` bindings. A `LetBind` targeting
/// an already `PosAtom`-bound variable (`CheckLetEq`) does not own downstream
/// dependency edges, preventing false cycles on post-agg `CheckLetEq`.
fn topo_sort_binds(
  rule : RuleStmt,
  pos_vars : Map[String, Bool],
  src : String,
) -> Array[Int32] raise DatalogError {
  let bind_indices : Array[Int32] = []
  let let_targets : Map[String, Bool] = Map([])
  let agg_targets : Map[String, Bool] = Map([])
  let dep_owner : Map[String, Int32] = Map([])
  for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
    match rule.body[b_idx] {
      LetBind(target~, target_span~, ..) => {
        if let_targets.contains(target) {
          raise DatalogError::make(
            UnboundVariable,
            "duplicate `let \{target}` binding in rule for `\{rule.head.rel}`",
            span=target_span,
            source=src,
            hint="use distinct names for multiple `let` bindings",
          )
        }
        if agg_targets.contains(target) {
          raise DatalogError::make(
            UnboundVariable,
            "`let \{target}` conflicts with aggregation binding `\{target}`",
            span=target_span,
            source=src,
            hint="choose a fresh variable name",
          )
        }
        let_targets[target] = true
        let node = bind_indices.length()
        bind_indices.push(b_idx)
        if !pos_vars.contains(target) {
          dep_owner[target] = node
        }
      }
      AggBind(target~, target_span~, ..) => {
        if pos_vars.contains(target) ||
          let_targets.contains(target) ||
          agg_targets.contains(target) {
          raise DatalogError::make(
            UnboundVariable,
            "`let \{target} = agg ...` shadows an already-bound variable",
            span=target_span,
            source=src,
            hint="choose a fresh variable name for the aggregation result",
          )
        }
        agg_targets[target] = true
        let node = bind_indices.length()
        bind_indices.push(b_idx)
        dep_owner[target] = node
      }
      _ => ()
    }
  }
  let m = bind_indices.length()
  if m == 0 {
    return []
  }
  let state = Array::make(m, 0) // 0=unvisited, 1=visiting, 2=done
  let order : Array[Int32] = Array(capacity=m)

  fn visit(u : Int32) -> Unit raise DatalogError {
    state[u] = 1
    let b_idx = bind_indices[u]
    match rule.body[b_idx] {
      LetBind(target~, expr~, ..) => {
        let deps : Array[(String, Span)] = []
        collect_expr_vars(expr, deps)
        for pair in deps {
          let (vname, vsp) = pair
          if vname == target && !pos_vars.contains(target) {
            raise DatalogError::make(
              UnboundVariable,
              "cyclic `let` dependency: `\{target}` references itself",
              span=vsp,
              source=src,
            )
          }
          match dep_owner.get(vname) {
            Some(dep_u) =>
              if state[dep_u] == 1 {
                raise DatalogError::make(
                  UnboundVariable,
                  "cyclic dependency involving `\{vname}`",
                  span=vsp,
                  source=src,
                  hint="break the cycle between `let` and `agg` bindings",
                )
              } else if state[dep_u] == 0 {
                visit(dep_u)
              }
            None => ()
          }
        }
      }
      AggBind(target~, atom~, ..) => {
        let check_pat = fn(p : Pattern) -> Unit raise DatalogError {
          if p is Var(vname, vsp) && vname != target {
            match dep_owner.get(vname) {
              Some(dep_u) =>
                if state[dep_u] == 1 {
                  raise DatalogError::make(
                    UnboundVariable,
                    "cyclic dependency between `agg` and `let` involving `\{vname}`",
                    span=vsp,
                    source=src,
                    hint="break the cycle between `agg` group-by variables and `let` bindings",
                  )
                } else if state[dep_u] == 0 {
                  visit(dep_u)
                }
              None => ()
            }
          }
        }
        for kp in atom.keys {
          check_pat(kp)
        }
        if atom.lat_val is Some(vp) {
          check_pat(vp)
        }
      }
      _ => ()
    }
    state[u] = 2
    order.push(b_idx)
  }

  for u = 0; u < m; u = u + 1 {
    if state[u] == 0 {
      visit(u)
    }
  }
  order
}

///|
/// Tarjan SCC in reverse topological order (leaf dependencies first).
fn tarjan_scc(n : Int32, adj : Array[Array[Int32]]) -> Array[Array[Int32]] {
  let index = Array::make(n, -1)
  let lowlink = Array::make(n, 0)
  let on_stack = Array::make(n, false)
  let stack : Array[Int32] = []
  let sccs : Array[Array[Int32]] = []
  let mut next_idx = 0

  fn strongconnect(v : Int32) -> Unit {
    index[v] = next_idx
    lowlink[v] = next_idx
    next_idx += 1
    stack.push(v)
    on_stack[v] = true
    for w in adj[v] {
      if index[w] == -1 {
        strongconnect(w)
        if lowlink[w] < lowlink[v] {
          lowlink[v] = lowlink[w]
        }
      } else if on_stack[w] {
        if index[w] < lowlink[v] {
          lowlink[v] = index[w]
        }
      }
    }
    if lowlink[v] == index[v] {
      let comp : Array[Int32] = []
      while true {
        let w = stack.pop().unwrap()
        on_stack[w] = false
        comp.push(w)
        if w == v {
          break
        }
      }
      comp.sort()
      sccs.push(comp)
    }
  }

  for v = 0; v < n; v = v + 1 {
    if index[v] == -1 {
      strongconnect(v)
    }
  }
  sccs
}

///|
fn check_unique_col_names(
  rel_name : String,
  cols : Array[ColSpec],
  extra_val : String?,
  sp : Span,
  src : String,
) -> Unit raise DatalogError {
  let seen : Map[String, Bool] = Map([])
  for c in cols {
    if seen.contains(c.name) {
      raise DatalogError::make(
        DuplicateDeclaration,
        "duplicate column name `\{c.name}` in declaration of `\{rel_name}`",
        span=sp,
        source=src,
      )
    }
    seen[c.name] = true
  }
  match extra_val {
    Some(vn) =>
      if seen.contains(vn) {
        raise DatalogError::make(
          DuplicateDeclaration,
          "lattice column name `\{vn}` duplicates a key column name in `\{rel_name}`",
          span=sp,
          source=src,
        )
      }
    None => ()
  }
}

///|
/// Validates, order-independently type-checks, polarity-checks (two-pass E006),
/// and stratifies a parsed `ProgramAst` together with any previously committed
/// schemas and already-resolved rules (`existing_rules`).
fn check_program(
  ast : ProgramAst,
  base_schemas : Array[RelSchema],
  existing_rules : Array[(RuleStmt, String)],
  env : CheckEnv,
) -> CheckedProgram raise DatalogError {
  let schemas : Array[RelSchema] = []
  let name_to_id : Map[String, Int32] = Map([])
  for s in base_schemas {
    let id = schemas.length()
    schemas.push({ name: s.name, id, key_cols: s.key_cols, lattice: s.lattice, })
    name_to_id[s.name] = id
  }

  let facts : Array[FactStmt] = []
  let rules : Array[RuleStmt] = Array(capacity=existing_rules.length())
  let rule_sources : Array[String] = Array(capacity=existing_rules.length())
  let existing_rule_count = existing_rules.length()
  for pair in existing_rules {
    rules.push(pair.0)
    rule_sources.push(pair.1)
  }

  // Step 1: Collect & validate declarations (forbid built-in/custom fn & duplicate col names)
  for stmt in ast.stmts {
    match stmt {
      Rel(d) => {
        if lookup_builtin_arity(d.name) is Some(_) ||
          env.custom_fns.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "relation name `\{d.name}` conflicts with registered function `\{d.name}`",
            span=d.span,
            source=ast.source,
            hint="choose a relation name that does not shadow a built-in or custom function",
          )
        }
        if name_to_id.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate relation declaration `\{d.name}`",
            span=d.span,
            source=ast.source,
          )
        }
        check_unique_col_names(d.name, d.cols, None, d.span, ast.source)
        let cols : Array[(String, ColType)] = Array(capacity=d.cols.length())
        for c in d.cols {
          cols.push((c.name, c.ty))
        }
        let id = schemas.length()
        schemas.push({ name: d.name, id, key_cols: cols, lattice: None, })
        name_to_id[d.name] = id
      }
      Lat(d) => {
        if lookup_builtin_arity(d.name) is Some(_) ||
          env.custom_fns.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "lattice name `\{d.name}` conflicts with registered function `\{d.name}`",
            span=d.span,
            source=ast.source,
            hint="choose a lattice name that does not shadow a built-in or custom function",
          )
        }
        if name_to_id.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate lattice declaration `\{d.name}`",
            span=d.span,
            source=ast.source,
          )
        }
        check_unique_col_names(
          d.name,
          d.key_cols,
          Some(d.val_name),
          d.span,
          ast.source,
        )
        if d.lattice is Custom(lname) && !env.custom_lattices.contains(lname) {
          let known : Array[String] = [
            "Min<Int>", "Max<Int>", "Min<Float>", "Max<Float>", "BoolOr", "BoolAnd",
            "SetUnion", "Flat<Int>", "Interval",
          ]
          env.custom_lattices.each(fn(k, _) { known.push(k) })
          let hint = match suggest_closest(lname, known) {
            Some(sug) =>
              Some(
                "did you mean `\{sug}`? Or register it via `engine.register_lattice(...)` before loading the program.",
              )
            None =>
              Some(
                "register custom lattice `\{lname}` via `engine.register_lattice(...)` before loading the program.",
              )
          }
          raise DatalogError::make(
            UnknownLattice,
            "unknown lattice `\{lname}` in declaration of `\{d.name}`",
            span=d.span,
            source=ast.source,
            hint?,
          )
        }
        let cols : Array[(String, ColType)] = Array(
          capacity=d.key_cols.length(),
        )
        for c in d.key_cols {
          cols.push((c.name, c.ty))
        }
        let id = schemas.length()
        schemas.push({
          name: d.name,
          id,
          key_cols: cols,
          lattice: Some((d.val_name, d.lattice)),
        })
        name_to_id[d.name] = id
      }
      Fact(f) => facts.push(f)
      Rule(r) => {
        rules.push(r)
        rule_sources.push(ast.source)
      }
    }
  }

  // Step 2: Validate ground facts (arity, groundness, static column types)
  let empty_types : Map[String, ExprType] = Map([])
  for f in facts {
    let sch = find_rel_schema(
      schemas,
      name_to_id,
      f.rel,
      f.span,
      ast.source,
      env,
      false,
    )
    check_atom_arity(
      sch,
      f.keys.length(),
      f.lat_val is Some(_),
      f.span,
      ast.source,
    )
    for ci = 0; ci < f.keys.length(); ci = ci + 1 {
      let ke = f.keys[ci]
      let actual = check_expr_type(
        ke,
        empty_types,
        env,
        ast.source,
        "ground fact `\{f.rel}`",
      )
      ignore(
        unify_expr_type_or_err(
          Scalar(sch.key_cols[ci].1),
          actual,
          ke.span(),
          ast.source,
          "ground fact `\{f.rel}` column `\{sch.key_cols[ci].0}`",
        ),
      )
    }
    match (sch.lattice, f.lat_val) {
      (Some((vname, lat_kind)), Some(ve)) =>
        check_lattice_val_expr_type(
          lat_kind,
          ve,
          empty_types,
          env,
          ast.source,
          "ground fact `\{f.rel}` lattice column `\{vname}`",
        )
      _ => ()
    }
  }

  // Step 3: Validate all rules (order-independent unification + unified Let/Agg DAG + Pass 1 edges)
  let dep_edges : Array[DepEdge] = []
  let rule_body_schemas : Array[Array[RelSchema?]] = []
  let rule_bind_orders : Array[Array[Int32]] = []
  let agg_col_types : Map[(Int32, Int32), ColType] = Map([])
  let agg_group_by : Map[(Int32, Int32), Array[String]] = Map([])

  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let is_new_rule = r_idx >= existing_rule_count
    let r_src = rule_sources[r_idx]
    let rule = if is_new_rule {
      let raw = rules[r_idx]
      let resolved_body = resolve_rule_body_calls(
        raw.body,
        schemas,
        name_to_id,
        env,
        r_src,
      )
      let resolved : RuleStmt = {
        head: raw.head,
        body: resolved_body,
        span: raw.span,
      }
      rules[r_idx] = resolved
      resolved
    } else {
      rules[r_idx]
    }
    let head_sch = find_rel_schema(
      schemas,
      name_to_id,
      rule.head.rel,
      rule.head.span,
      r_src,
      env,
      false,
    )
    check_atom_arity(
      head_sch,
      rule.head.keys.length(),
      rule.head.lat_val is Some(_),
      rule.head.span,
      r_src,
    )

    let var_types : Map[String, ExprType] = Map([])
    let pos_vars : Map[String, Bool] = Map([])
    let b_schemas : Array[RelSchema?] = Array::make(rule.body.length(), None)

    // Pass 1a: PosAtom bindings, literal pattern type checks, & cross-atom join type unification
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      if rule.body[b_idx] is PosAtom(atom) {
        let sch = find_rel_schema(
          schemas,
          name_to_id,
          atom.rel,
          atom.span,
          r_src,
          env,
          false,
        )
        check_atom_arity(
          sch,
          atom.keys.length(),
          atom.lat_val is Some(_),
          atom.span,
          r_src,
        )
        b_schemas[b_idx] = Some(sch)
        for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
          let col_ty = Scalar(sch.key_cols[ci].1)
          let desc = "atom `\{atom.rel}` column `\{sch.key_cols[ci].0}`"
          match atom.keys[ci] {
            Var(vname, vsp) => {
              pos_vars[vname] = true
              match var_types.get(vname) {
                Some(prev) =>
                  var_types[vname] = unify_expr_type_or_err(
                    prev,
                    col_ty,
                    vsp,
                    r_src,
                    "join variable `\{vname}` in \{desc}",
                  )
                None => var_types[vname] = col_ty
              }
            }
            pat => check_pattern_literal_type(pat, col_ty, r_src, desc)
          }
        }
        match (sch.lattice, atom.lat_val) {
          (Some((vcol, lat_kind)), Some(pat)) => {
            let l_ty = lattice_expr_type(lat_kind)
            let desc = "lattice atom `\{atom.rel}` column `\{vcol}`"
            match pat {
              Var(vname, vsp) => {
                pos_vars[vname] = true
                match var_types.get(vname) {
                  Some(prev) =>
                    var_types[vname] = unify_expr_type_or_err(
                      prev,
                      l_ty,
                      vsp,
                      r_src,
                      "variable `\{vname}` in \{desc}",
                    )
                  None => var_types[vname] = l_ty
                }
              }
              _ => check_pattern_literal_type(pat, l_ty, r_src, desc)
            }
          }
          _ => ()
        }
      }
    }

    // Pass 1b: Unified topological DAG over `LetBind ∪ AggBind`
    let bind_order = topo_sort_binds(rule, pos_vars, r_src)
    rule_bind_orders.push(bind_order)

    let outer_groupable : Map[String, Bool] = Map([])
    pos_vars.each(fn(k, _) { outer_groupable[k] = true })

    for b_idx in bind_order {
      match rule.body[b_idx] {
        LetBind(target~, target_span~, expr~, ..) => {
          let rhs_ty = check_expr_type(
            expr,
            var_types,
            env,
            r_src,
            "`let \{target}` expression",
          )
          match var_types.get(target) {
            Some(prev) =>
              var_types[target] = unify_expr_type_or_err(
                prev,
                rhs_ty,
                target_span,
                r_src,
                "unified `let \{target}` binding",
              )
            None => var_types[target] = rhs_ty
          }
          outer_groupable[target] = true
        }
        AggBind(target~, op~, col~, col_span~, atom~, span~, ..) => {
          let agg_sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            r_src,
            env,
            false,
          )
          check_atom_arity(
            agg_sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            r_src,
          )
          b_schemas[b_idx] = Some(agg_sch)

          let group_by : Array[String] = []
          let group_seen : Map[String, Bool] = Map([])
          let inner_types : Map[String, ExprType] = Map([])

          let check_agg_var = fn(
            vname : String,
            vsp : Span,
            col_et : ExprType,
            desc : String,
          ) -> Unit raise DatalogError {
            let mut merged = match inner_types.get(vname) {
              Some(prev) =>
                unify_expr_type_or_err(
                  prev,
                  col_et,
                  vsp,
                  r_src,
                  "repeated variable `\{vname}` in \{desc}",
                )
              None => col_et
            }
            if outer_groupable.contains(vname) {
              merged = unify_expr_type_or_err(
                var_types[vname],
                merged,
                vsp,
                r_src,
                "group-by variable `\{vname}` in \{desc}",
              )
              var_types[vname] = merged
              if !group_seen.contains(vname) {
                group_seen[vname] = true
                group_by.push(vname)
              }
            }
            inner_types[vname] = merged
          }

          for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
            let col_et = Scalar(agg_sch.key_cols[ci].1)
            let desc = "`agg over \{atom.rel}` column `\{agg_sch.key_cols[ci].0}`"
            match atom.keys[ci] {
              Var(vname, vsp) => check_agg_var(vname, vsp, col_et, desc)
              pat => check_pattern_literal_type(pat, col_et, r_src, desc)
            }
          }

          match (agg_sch.lattice, atom.lat_val) {
            (Some((vcol, lat_kind)), Some(pat)) => {
              let l_et = lattice_expr_type(lat_kind)
              let desc = "`agg over \{atom.rel}` lattice column `\{vcol}`"
              match pat {
                Var(vname, vsp) => check_agg_var(vname, vsp, l_et, desc)
                _ => check_pattern_literal_type(pat, l_et, r_src, desc)
              }
            }
            _ => ()
          }

          let res_ty : ColType = match op {
            Count => Int
            Sum | Min | Max => {
              let col_name = col.unwrap()
              let csp = col_span.unwrap()
              match inner_types.get(col_name) {
                None =>
                  raise DatalogError::make(
                    UnboundVariable,
                    "aggregation column `\{col_name}` does not appear in `over \{atom.rel}(...)`",
                    span=csp,
                    source=r_src,
                    hint="bind `\{col_name}` inside `over \{atom.rel}(...)`",
                  )
                Some(Scalar(Int)) => Int
                Some(Scalar(Float)) => Float
                Some(Scalar(Any)) => Any
                Some(other) =>
                  raise DatalogError::make(
                    TypeMismatch,
                    "cannot apply numeric aggregation to non-numeric column `\{col_name}` of type `\{expr_type_name(other)}`",
                    span=csp,
                    source=r_src,
                    hint="`sum`/`min`/`max` only support `Int`, `Float`, `Min<T>`, or `Max<T>` columns",
                  )
              }
            }
          }
          agg_col_types[(r_idx, b_idx)] = res_ty
          agg_group_by[(r_idx, b_idx)] = group_by
          var_types[target] = Scalar(res_ty)
          outer_groupable[target] = true

          dep_edges.push({
            from_rel: agg_sch.id,
            to_rel: head_sch.id,
            kind: Strict("aggregation over `\{agg_sch.name}`"),
            span,
            source: r_src,
            is_e006: false,
            is_new: is_new_rule,
          })
        }
        _ => ()
      }
    }

    // Pass 2: Check NegAtoms, Filters (must be Bool!), and Head column types
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        NegAtom(atom, nsp) => {
          let neg_sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            r_src,
            env,
            true,
          )
          check_atom_arity(
            neg_sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            r_src,
          )
          b_schemas[b_idx] = Some(neg_sch)
          for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
            let col_et = Scalar(neg_sch.key_cols[ci].1)
            let desc = "negated atom `not \{atom.rel}` column `\{neg_sch.key_cols[ci].0}`"
            match atom.keys[ci] {
              Var(vname, vsp) =>
                match var_types.get(vname) {
                  Some(vt) =>
                    ignore(unify_expr_type_or_err(col_et, vt, vsp, r_src, desc))
                  None =>
                    raise DatalogError::make(
                      UnboundVariable,
                      "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                      span=vsp,
                      source=r_src,
                      hint="bind `\{vname}` in a positive body atom or use `_`",
                    )
                }
              pat => check_pattern_literal_type(pat, col_et, r_src, desc)
            }
          }
          match (neg_sch.lattice, atom.lat_val) {
            (Some((vcol, lat_kind)), Some(pat)) => {
              let l_et = lattice_expr_type(lat_kind)
              let desc = "negated atom `not \{atom.rel}` column `\{vcol}`"
              match pat {
                Var(vname, vsp) =>
                  match var_types.get(vname) {
                    Some(vt) =>
                      ignore(unify_expr_type_or_err(l_et, vt, vsp, r_src, desc))
                    None =>
                      raise DatalogError::make(
                        UnboundVariable,
                        "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                        span=vsp,
                        source=r_src,
                        hint="use `_` to test key absence (`not \{atom.rel}(...; _)`) or bind `\{vname}` positively",
                      )
                  }
                _ => check_pattern_literal_type(pat, l_et, r_src, desc)
              }
            }
            _ => ()
          }
          dep_edges.push({
            from_rel: neg_sch.id,
            to_rel: head_sch.id,
            kind: Strict("negation `not \{neg_sch.name}`"),
            span: nsp,
            source: r_src,
            is_e006: false,
            is_new: is_new_rule,
          })
        }
        Filter(e) => {
          let ft = check_expr_type(e, var_types, env, r_src, "rule filter")
          ignore(
            unify_expr_type_or_err(
              Scalar(Bool),
              ft,
              e.span(),
              r_src,
              "rule filter",
            ),
          )
        }
        _ => ()
      }
    }

    // Head key columns & lattice value column type checks
    for ci = 0; ci < rule.head.keys.length(); ci = ci + 1 {
      let ke = rule.head.keys[ci]
      let actual = check_expr_type(
        ke,
        var_types,
        env,
        r_src,
        "head `\{rule.head.rel}`",
      )
      ignore(
        unify_expr_type_or_err(
          Scalar(head_sch.key_cols[ci].1),
          actual,
          ke.span(),
          r_src,
          "head `\{rule.head.rel}` column `\{head_sch.key_cols[ci].0}`",
        ),
      )
    }
    match (head_sch.lattice, rule.head.lat_val) {
      (Some((vname, lat_kind)), Some(ve)) =>
        check_lattice_val_expr_type(
          lat_kind,
          ve,
          var_types,
          env,
          r_src,
          "head `\{rule.head.rel}` lattice column `\{vname}`",
        )
      _ => ()
    }

    // Pass 1 E006 edge labeling per positive body atom
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      if rule.body[b_idx] is PosAtom(atom) {
        let b_sch = b_schemas[b_idx].unwrap()
        match b_sch.lattice {
          None =>
            dep_edges.push({
              from_rel: b_sch.id,
              to_rel: head_sch.id,
              kind: Monotone,
              span: atom.span,
              source: r_src,
              is_e006: false,
              is_new: is_new_rule,
            })
          Some(_) => {
            let single : Map[Int32, Bool] = Map([])
            single[b_idx] = true
            match
              check_rule_monotonicity(
                rule, head_sch, b_schemas, bind_order, single, env,
              ) {
              None =>
                dep_edges.push({
                  from_rel: b_sch.id,
                  to_rel: head_sch.id,
                  kind: Monotone,
                  span: atom.span,
                  source: r_src,
                  is_e006: false,
                  is_new: is_new_rule,
                })
              Some((reason, err_sp)) =>
                dep_edges.push({
                  from_rel: b_sch.id,
                  to_rel: head_sch.id,
                  kind: Strict(reason),
                  span: err_sp,
                  source: r_src,
                  is_e006: true,
                  is_new: is_new_rule,
                })
            }
          }
        }
      }
    }

    rule_body_schemas.push(b_schemas)
  }

  // Step 4: Tarjan SCC stratification
  let n_rels = schemas.length()
  let adj : Array[Array[Int32]] = Array::makei(n_rels, fn(_) { [] })
  for e in dep_edges {
    adj[e.to_rel].push(e.from_rel)
  }
  let sccs = tarjan_scc(n_rels, adj)
  let rel_stratum = Array::make(n_rels, 0)
  for s_idx = 0; s_idx < sccs.length(); s_idx = s_idx + 1 {
    for rid in sccs[s_idx] {
      rel_stratum[rid] = s_idx
    }
  }

  let check_strict_edge = fn(e : DepEdge) -> Unit raise DatalogError {
    if rel_stratum[e.from_rel] == rel_stratum[e.to_rel] {
      if e.kind is Strict(reason) {
        let from_name = schemas[e.from_rel].name
        let to_name = schemas[e.to_rel].name
        if e.is_e006 {
          raise DatalogError::make(
            NonMonotoneLatticeRead,
            "\{reason} (cycle between `\{from_name}` and `\{to_name}`)",
            span=e.span,
            source=e.source,
            hint="move the non-monotone read of `\{from_name}` into a separate relation in a strictly higher stratum",
          )
        } else {
          raise DatalogError::make(
            StratificationCycle,
            "unstratifiable cycle through \{reason}: `\{from_name}` -> `\{to_name}` -> `\{from_name}`",
            span=e.span,
            source=e.source,
            hint="break the cycle so negation or aggregation only reads relations from strictly lower strata",
          )
        }
      }
    }
  }
  // Prefer blaming newly-added edges when a multi-round load closes an illegal cycle
  for e in dep_edges {
    if e.is_new {
      check_strict_edge(e)
    }
  }
  for e in dep_edges {
    if !e.is_new {
      check_strict_edge(e)
    }
  }

  // Step 5: Pass 2 — Joint intra-SCC ValTone check
  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let rule = rules[r_idx]
    let head_id = name_to_id[rule.head.rel]
    let head_sch = schemas[head_id]
    let h_stratum = rel_stratum[head_id]
    let b_schemas = rule_body_schemas[r_idx]
    let active_in_scc : Map[Int32, Bool] = Map([])
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      if rule.body[b_idx] is PosAtom(_) {
        let b_sch = b_schemas[b_idx].unwrap()
        if b_sch.lattice is Some(_) && rel_stratum[b_sch.id] == h_stratum {
          active_in_scc[b_idx] = true
        }
      }
    }
    if active_in_scc.length() > 0 {
      match
        check_rule_monotonicity(
          rule,
          head_sch,
          b_schemas,
          rule_bind_orders[r_idx],
          active_in_scc,
          env,
        ) {
        Some((reason, err_sp)) =>
          raise DatalogError::make(
            NonMonotoneLatticeRead,
            reason,
            span=err_sp,
            source=rule_sources[r_idx],
            hint="separate conflicting lattice reads across strata or avoid non-monotone operations inside recursive cycles",
          )
        None => ()
      }
    }
  }

  // Step 6: Group rules by stratum & build inter-stratum DAG
  let n_strata = sccs.length()
  let strata_rules : Array[Array[Int32]] = Array::makei(n_strata, fn(_) { [] })
  let strata_recursive = Array::make(n_strata, false)
  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let head_id = name_to_id[rules[r_idx].head.rel]
    let s = rel_stratum[head_id]
    strata_rules[s].push(r_idx)
    let b_schemas = rule_body_schemas[r_idx]
    for b_idx = 0; b_idx < rules[r_idx].body.length(); b_idx = b_idx + 1 {
      if rules[r_idx].body[b_idx] is PosAtom(_) {
        let b_id = b_schemas[b_idx].unwrap().id
        if rel_stratum[b_id] == s {
          strata_recursive[s] = true
        }
      }
    }
  }

  let edge_map : Map[(Int32, Int32), Bool] = Map([])
  for e in dep_edges {
    let fs = rel_stratum[e.from_rel]
    let ts = rel_stratum[e.to_rel]
    if fs != ts {
      let is_strict = e.kind is Strict(_)
      match edge_map.get((fs, ts)) {
        Some(prev) => edge_map[(fs, ts)] = prev || is_strict
        None => edge_map[(fs, ts)] = is_strict
      }
    }
  }
  let stratum_edges : Array[Array[(Int32, Bool)]] = Array::makei(n_strata, fn(
    _,
  ) {
    []
  })
  edge_map.each(fn(k, is_strict) { stratum_edges[k.0].push((k.1, is_strict)) })
  for s = 0; s < n_strata; s = s + 1 {
    stratum_edges[s].sort_by(fn(a, b) { a.0.compare(b.0) })
  }

  {
    schemas,
    name_to_id,
    facts,
    rules,
    rule_sources,
    rule_bind_orders,
    agg_col_types,
    agg_group_by,
    rel_stratum,
    strata_rels: sccs,
    strata_rules,
    strata_recursive,
    stratum_edges,
    source: ast.source,
  }
}

///|
/// Builds a human- and JSON-inspectable `PlanSummary` from a `CheckedProgram`.
fn build_plan_summary(
  checked : CheckedProgram,
  indexes : Array[String],
) -> PlanSummary {
  let strata : Array[StratumPlan] = Array(capacity=checked.strata_rels.length())
  for s = 0; s < checked.strata_rels.length(); s = s + 1 {
    let rel_names : Array[String] = Array(
      capacity=checked.strata_rels[s].length(),
    )
    for rid in checked.strata_rels[s] {
      rel_names.push(checked.schemas[rid].name)
    }
    strata.push({
      stratum: s,
      relations: rel_names,
      is_recursive: checked.strata_recursive[s],
      rule_count: checked.strata_rules[s].length(),
    })
  }
  {
    relations: checked.schemas,
    strata,
    rule_count: checked.rules.length(),
    fact_count: checked.facts.length(),
    indexes,
  }
}
