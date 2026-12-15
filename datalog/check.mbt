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
/// Monotonicity polarity of an expression with respect to active lattice vars.
#derive(Eq, @debug.Debug)
priv enum Polarity {
  /// Independent of active lattice variables.
  Const
  /// Covariant with domain order (increases as active lattice vars rise).
  Cov
  /// Contravariant with domain order (decreases as active lattice vars rise).
  Contra
  /// Non-monotone (must be stratified across SCC boundary — E006).
  NonMono
}

///|
fn pol_combine(a : Polarity, b : Polarity) -> Polarity {
  match (a, b) {
    (Const, x) | (x, Const) => x
    (Cov, Cov) => Cov
    (Contra, Contra) => Contra
    _ => NonMono
  }
}

///|
fn pol_neg(p : Polarity) -> Polarity {
  match p {
    Const => Const
    Cov => Contra
    Contra => Cov
    NonMono => NonMono
  }
}

///|
fn lattice_source_polarity(lat : LatticeKind) -> Polarity {
  match lat {
    MinInt | MinFloat | BoolAnd => Contra
    MaxInt | MaxFloat | BoolOr | SetUnion | Flat(_) | Interval | Custom(_) =>
      Cov
  }
}

///|
fn lattice_accepts_head_polarity(lat : LatticeKind, p : Polarity) -> Bool {
  match (lat, p) {
    (_, Const) => true
    (MinInt | MinFloat | BoolAnd, Contra) => true
    (MaxInt | MaxFloat | BoolOr | SetUnion | Flat(_) | Interval | Custom(_), Cov
    ) => true
    _ => false
  }
}

///|
/// Domain kind carried alongside polarity so cross-domain mixing (e.g. `Min<Int>` + `Bool`)
/// and exact `agg sum` empty-group typing are checked statically.
#derive(Eq, @debug.Debug)
priv enum VarOrigin {
  KeyCol(ColType)
  LatCol(LatticeKind, Int32) // (lattice kind, owning body atom index)
  LocalLet(ColType, Polarity, LatticeKind?)
  AggResult(ColType)
}

///|
fn lattice_value_col_type(lat : LatticeKind) -> ColType {
  match lat {
    MinInt | MaxInt => Int
    MinFloat | MaxFloat => Float
    BoolOr | BoolAnd => Bool
    SetUnion => Set
    Flat(inner) => inner
    Interval => Interval
    Custom(_) => Any
  }
}

///|
fn lattice_is_numeric_aggregatable(lat : LatticeKind) -> ColType? {
  match lat {
    MinInt | MaxInt => Some(Int)
    MinFloat | MaxFloat => Some(Float)
    _ => None
  }
}

///|
/// Built-in function registry metadata used during static validation & E006 checks.
priv struct FnMeta {
  arity : Int32 // -1 for variadic
  ret_type : ColType
}

///|
fn lookup_builtin_fn(name : String) -> FnMeta? {
  match name {
    // Interval abstract ops (monotone wrt interval inclusion)
    "iv" => Some({ arity: 2, ret_type: Interval, })
    "iv_point" => Some({ arity: 1, ret_type: Interval, })
    "iv_empty" => Some({ arity: 0, ret_type: Interval, })
    "iv_top" => Some({ arity: 0, ret_type: Interval, })
    "iv_lo" => Some({ arity: 1, ret_type: Int, })
    "iv_hi" => Some({ arity: 1, ret_type: Int, })
    "iv_add" => Some({ arity: 2, ret_type: Interval, })
    "iv_sub" => Some({ arity: 2, ret_type: Interval, })
    "iv_mul" => Some({ arity: 2, ret_type: Interval, })
    "iv_contains" => Some({ arity: 2, ret_type: Bool, })
    // Set ops
    "union" => Some({ arity: 2, ret_type: Set, })
    "intersect" => Some({ arity: 2, ret_type: Set, })
    "diff" => Some({ arity: 2, ret_type: Set, })
    "size" => Some({ arity: 1, ret_type: Int, })
    // Flat constant-propagation ops
    "is_top" => Some({ arity: 1, ret_type: Bool, })
    "flat_add" => Some({ arity: 2, ret_type: Any, })
    "flat_sub" => Some({ arity: 2, ret_type: Any, })
    "flat_mul" => Some({ arity: 2, ret_type: Any, })
    // Conversions & scalar helpers
    "to_float" => Some({ arity: 1, ret_type: Float, })
    "to_int" => Some({ arity: 1, ret_type: Int, })
    "abs" => Some({ arity: 1, ret_type: Int, })
    "min_val" => Some({ arity: 2, ret_type: Int, })
    "max_val" => Some({ arity: 2, ret_type: Int, })
    "str_len" => Some({ arity: 1, ret_type: Int, })
    "str_concat" => Some({ arity: 2, ret_type: Str, })
    "str_contains" => Some({ arity: 2, ret_type: Bool, })
    "str_starts_with" => Some({ arity: 2, ret_type: Bool, })
    _ => None
  }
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
/// Dependency edge recorded during Pass 1 stratification.
priv struct DepEdge {
  from_rel : Int32 // body relation
  to_rel : Int32 // head relation
  kind : DepEdgeKind
  span : Span
  is_e006 : Bool
}

///|
/// Validated & stratified program IR ready for Stage 4 execution planning.
priv struct CheckedProgram {
  schemas : Array[RelSchema]
  name_to_id : Map[String, Int32]
  facts : Array[FactStmt]
  rules : Array[RuleStmt]
  /// Typed empty-group result type per `(rule_idx, body_idx)` AggBind.
  agg_col_types : Map[(Int32, Int32), ColType]
  /// Stratum index for each relation ID.
  rel_stratum : Array[Int32]
  /// Ordered list of relation IDs in each stratum.
  strata_rels : Array[Array[Int32]]
  /// Rule indices assigned to each stratum (by head relation's stratum).
  strata_rules : Array[Array[Int32]]
  /// Whether each stratum is recursive (has a rule whose body references a rel in the same stratum).
  strata_recursive : Array[Bool]
  /// Inter-stratum edges: `dep_edges[from_stratum]` -> `(to_stratum, is_strict)`.
  stratum_edges : Array[Array[(Int32, Bool)]]
  /// Source text for diagnostics.
  source : String
}

///|
fn find_rel_schema(
  schemas : Array[RelSchema],
  name_to_id : Map[String, Int32],
  name : String,
  sp : Span,
  src : String,
) -> RelSchema raise DatalogError {
  match name_to_id.get(name) {
    Some(id) => schemas[id]
    None => {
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
fn check_expr_fns_and_vars(
  expr : Expr,
  bound : Map[String, VarOrigin],
  env : CheckEnv,
  src : String,
  context_desc : String,
) -> Unit raise DatalogError {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => ()
    Var(name, sp) =>
      if !bound.contains(name) {
        let candidates : Array[String] = []
        bound.each(fn(k, _) { candidates.push(k) })
        let hint = match suggest_closest(name, candidates) {
          Some(sug) =>
            Some(
              "did you mean `\{sug}`? Variables must be bound in a positive body atom.",
            )
          None =>
            Some("bind `\{name}` in a positive body atom (Range Restriction).")
        }
        raise DatalogError::make(
          UnboundVariable,
          "unbound variable `\{name}` in \{context_desc}",
          span=sp,
          source=src,
          hint?,
        )
      }
    Unary(_, inner, _) =>
      check_expr_fns_and_vars(inner, bound, env, src, context_desc)
    Binary(_, l, r, _) => {
      check_expr_fns_and_vars(l, bound, env, src, context_desc)
      check_expr_fns_and_vars(r, bound, env, src, context_desc)
    }
    LitSet(elems, _) =>
      for e in elems {
        check_expr_fns_and_vars(e, bound, env, src, context_desc)
      }
    Call(name, args, sp) => {
      let expected_arity : Int32? = match lookup_builtin_fn(name) {
        Some(m) => Some(m.arity)
        None =>
          match env.custom_fns.get(name) {
            Some((ar, _)) => Some(ar)
            None => None
          }
      }
      match expected_arity {
        None => {
          let known : Array[String] = [
            "iv", "iv_point", "iv_empty", "iv_top", "iv_lo", "iv_hi", "iv_add", "iv_sub",
            "iv_mul", "iv_contains", "union", "intersect", "diff", "size", "is_top",
            "flat_add", "flat_sub", "flat_mul", "to_float", "to_int", "abs", "min_val",
            "max_val", "str_len", "str_concat", "str_contains", "str_starts_with",
          ]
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
      for a in args {
        check_expr_fns_and_vars(a, bound, env, src, context_desc)
      }
    }
  }
}

///|
fn infer_expr_type(
  expr : Expr,
  bound : Map[String, VarOrigin],
  env : CheckEnv,
) -> ColType {
  match expr {
    LitInt(_) => Int
    LitFloat(_) => Float
    LitBool(_) => Bool
    LitStr(_) => Str
    LitTop(_) => Any
    LitIntervalEmpty(_) => Interval
    LitSet(_) => Set
    Var(name, _) =>
      match bound.get(name) {
        Some(KeyCol(t)) => t
        Some(LatCol(lat, _)) => lattice_value_col_type(lat)
        Some(LocalLet(t, _, _)) => t
        Some(AggResult(t)) => t
        None => Any
      }
    Unary(Not, _, _) => Bool
    Unary(Neg, inner, _) => infer_expr_type(inner, bound, env)
    Binary(op, l, r, _) =>
      match op {
        Or | And | Eq | Ne | Lt | Le | Gt | Ge | In | NotIn => Bool
        Add | Sub | Mul | Div | Mod => {
          let lt = infer_expr_type(l, bound, env)
          if lt == Any {
            infer_expr_type(r, bound, env)
          } else {
            lt
          }
        }
      }
    Call(name, _, _) =>
      match lookup_builtin_fn(name) {
        Some(m) => m.ret_type
        None => Any
      }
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
fn is_zero_numeric_literal(e : Expr) -> Bool {
  match e {
    LitInt(v, _) => v == 0L
    LitFloat(d, _) => d == 0.0
    _ => false
  }
}

///|
fn expr_lattice_kind(
  expr : Expr,
  active_var_pol : Map[String, (Polarity, LatticeKind?)],
) -> LatticeKind? {
  match expr {
    Var(name, _) =>
      match active_var_pol.get(name) {
        Some((_, lat)) => lat
        None => None
      }
    _ => None
  }
}

///|
fn is_active_nonconst(
  active_var_pol : Map[String, (Polarity, LatticeKind?)],
  vname : String,
) -> Bool {
  match active_var_pol.get(vname) {
    Some((p, _)) => p != Const
    None => false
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
fn check_col_type(
  expected : ColType,
  actual : ColType,
  sp : Span,
  src : String,
  desc : String,
) -> Unit raise DatalogError {
  if expected == Any || actual == Any || expected == actual {
    return
  }
  raise DatalogError::make(
    TypeMismatch,
    "type mismatch in \{desc}: expected `\{col_type_name(expected)}`, got `\{col_type_name(actual)}`",
    span=sp,
    source=src,
  )
}

///|
fn check_lattice_val_type(
  lat : LatticeKind,
  expr : Expr,
  bound : Map[String, VarOrigin],
  env : CheckEnv,
  src : String,
  desc : String,
) -> Unit raise DatalogError {
  match expr {
    LitTop(sp) =>
      if !(lat is Flat(_)) {
        raise DatalogError::make(
          TypeMismatch,
          "`Top` literal is only valid for `Flat<T>` lattice columns in \{desc}",
          span=sp,
          source=src,
        )
      }
    _ => {
      let expected = lattice_value_col_type(lat)
      let actual = infer_expr_type(expr, bound, env)
      check_col_type(expected, actual, expr.span(), src, desc)
    }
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
/// Disambiguates `Ident(args...)` body items against declared relations vs
/// built-in/custom functions without hardcoded predicate lists.
fn resolve_rule_body_calls(
  body : Array[BodyItem],
  schemas : Array[RelSchema],
  name_to_id : Map[String, Int32],
  env : CheckEnv,
  src : String,
) -> Unit raise DatalogError {
  for i = 0; i < body.length(); i = i + 1 {
    match body[i] {
      Filter(Call(name, args, sp)) =>
        if name_to_id.contains(name) {
          let pats : Array[Pattern] = Array(capacity=args.length())
          for a in args {
            pats.push(expr_to_pattern(a, name, src))
          }
          body[i] = PosAtom({ rel: name, keys: pats, lat_val: None, span: sp, })
        } else if lookup_builtin_fn(name) is None &&
          !env.custom_fns.contains(name) {
          let candidates : Array[String] = []
          for s in schemas {
            candidates.push(s.name)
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
        }
      _ => ()
    }
  }
}

///|
/// Computes expression polarity wrt the currently active lattice variables.
///
/// Enforces Round 2 Decision 4 & SOTA Fix 3 strictly:
/// - Unary `-`, right-hand `c - v`, `/`, `%`, non-literal `*`, `==`, `!=`,
///   and unverified custom functions on active lattice vars yield `NonMono`.
fn eval_expr_polarity(
  expr : Expr,
  active_var_pol : Map[String, (Polarity, LatticeKind?)],
  env : CheckEnv,
) -> Polarity {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => Const
    Var(name, _) =>
      match active_var_pol.get(name) {
        Some((p, _)) => p
        None => Const
      }
    Unary(Neg, inner, _) => {
      let p = eval_expr_polarity(inner, active_var_pol, env)
      // Round 2 Decision 4: unary `-` on any active lattice variable is Strict!
      if p == Const {
        Const
      } else {
        NonMono
      }
    }
    Unary(Not, inner, _) => {
      let p = eval_expr_polarity(inner, active_var_pol, env)
      pol_neg(p)
    }
    Binary(op, l, r, _) => {
      let pl = eval_expr_polarity(l, active_var_pol, env)
      let pr = eval_expr_polarity(r, active_var_pol, env)
      match op {
        Or | And => pol_combine(pl, pr)
        Add => pol_combine(pl, pr)
        Sub =>
          // Round 2 Decision 4: `c - v` (active lattice var on RHS) is Strict!
          if pr != Const {
            NonMono
          } else {
            pl
          }
        Mul =>
          if pl == Const && pr == Const {
            Const
          } else if pl == Const && is_zero_numeric_literal(l) {
            Const
          } else if pr == Const && is_zero_numeric_literal(r) {
            Const
          } else if pl == Const && is_nonneg_numeric_literal(l) {
            pr
          } else if pr == Const && is_nonneg_numeric_literal(r) {
            pl
          } else {
            // Multiplying by runtime variable or negative literal can flip monotonicity!
            NonMono
          }
        Div | Mod =>
          // Round 2 Decision 4: `/` and `%` on active lattice vars are always Strict!
          if pl == Const && pr == Const {
            Const
          } else {
            NonMono
          }
        Lt | Le =>
          // SOTA Fix 3: lattice vars on both sides -> Strict; single-side respects direction
          if pl != Const && pr != Const {
            NonMono
          } else {
            pol_combine(pol_neg(pl), pr)
          }
        Gt | Ge =>
          if pl != Const && pr != Const {
            NonMono
          } else {
            pol_combine(pl, pol_neg(pr))
          }
        Eq =>
          if pl == Const && pr == Const {
            Const
          } else {
            // Top-element equality is monotone ONLY for the matching lattice kind:
            // `b == true` on BoolOr, `b == false` on BoolAnd, `f == Top` on Flat(_).
            match (l, r) {
              (LitBool(true, _), rhs) if expr_lattice_kind(rhs, active_var_pol) ==
                Some(BoolOr) => Cov
              (lhs, LitBool(true, _)) if expr_lattice_kind(lhs, active_var_pol) ==
                Some(BoolOr) => Cov
              (LitBool(false, _), rhs) if expr_lattice_kind(rhs, active_var_pol) ==
                Some(BoolAnd) => Cov
              (lhs, LitBool(false, _)) if expr_lattice_kind(lhs, active_var_pol) ==
                Some(BoolAnd) => Cov
              (LitTop(_), rhs) if expr_lattice_kind(rhs, active_var_pol)
                is Some(Flat(_)) => Cov
              (lhs, LitTop(_)) if expr_lattice_kind(lhs, active_var_pol)
                is Some(Flat(_)) => Cov
              _ => NonMono
            }
          }
        Ne => if pl == Const && pr == Const { Const } else { NonMono }
        In =>
          // `x in s` is monotone in `s` iff `x` is Const
          if pl != Const {
            NonMono
          } else {
            pr
          }
        NotIn => if pl != Const { NonMono } else { pol_neg(pr) }
      }
    }
    LitSet(elems, _) => {
      // Putting an active lattice var inside `set[...]` is a discrete key escape -> NonMono
      for e in elems {
        if eval_expr_polarity(e, active_var_pol, env) != Const {
          return NonMono
        }
      }
      Const
    }
    Call(name, args, _) => {
      let arg_pols : Array[Polarity] = Array(capacity=args.length())
      let mut all_const = true
      for a in args {
        let p = eval_expr_polarity(a, active_var_pol, env)
        if p != Const {
          all_const = false
        }
        arg_pols.push(p)
      }
      if all_const {
        return Const
      }
      match name {
        "iv_lo" => pol_neg(arg_pols[0]) // smaller lo = higher interval => Contra numeric
        "iv_hi" => arg_pols[0] // larger hi = higher interval => Cov numeric
        "iv_contains" =>
          if arg_pols[1] != Const {
            NonMono
          } else {
            arg_pols[0]
          }
        "iv_add" | "iv_sub" | "iv_mul" | "union" | "intersect" =>
          pol_combine(arg_pols[0], arg_pols[1])
        "diff" => pol_combine(arg_pols[0], pol_neg(arg_pols[1]))
        "size" | "is_top" | "to_float" | "to_int" => arg_pols[0]
        "flat_add" | "flat_sub" | "flat_mul" | "min_val" | "max_val" =>
          pol_combine(arg_pols[0], arg_pols[1])
        _ =>
          match env.custom_fns.get(name) {
            Some((_, true)) => {
              let mut acc = Const
              for p in arg_pols {
                acc = pol_combine(acc, p)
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
/// Checks whether a rule is monotone wrt a given subset of active positive body atom indices.
/// Returns `None` if monotone, or `Some((reason, span))` describing the E006 violation.
fn check_rule_monotonicity(
  rule : RuleStmt,
  head_schema : RelSchema,
  body_schemas : Array[RelSchema?],
  active_atom_indices : Map[Int32, Bool],
  env : CheckEnv,
) -> (String, Span)? {
  // 1. Collect active lattice variables and detect structural E006 violations:
  //    - constant pattern in an active lattice value column (`Dist(x, y; 5)`)
  //    - active lattice var appearing in ANY key column (body key escape)
  //    - active lattice var shared across two body atoms (`A(x; d), B(y; d)`)
  let active_var_pol : Map[String, (Polarity, LatticeKind?)] = Map([])
  let active_lat_owner : Map[String, Int32] = Map([])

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
                  Wildcard(_) => () // `Lat(k; _)` means `v != Bottom`, monotone!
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
                      active_var_pol[vname] = (
                        lattice_source_polarity(lat_kind),
                        Some(lat_kind),
                      )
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

  // Pass A: compute polarity for all `let` bindings first so order of `let`
  // vs `not` / `PosAtom` / `AggBind` cannot bypass E006 checks.
  for item in rule.body {
    match item {
      LetBind(target~, expr~, ..) => {
        let p = eval_expr_polarity(expr, active_var_pol, env)
        active_var_pol[target] = (p, expr_lattice_kind(expr, active_var_pol))
      }
      _ => ()
    }
  }

  // Pass B: verify no active lattice variable (direct or via `let`) escapes
  // into key columns, cross-atom lattice joins, `not`, or `agg` atoms.
  for idx = 0; idx < rule.body.length(); idx = idx + 1 {
    match rule.body[idx] {
      PosAtom(atom) => {
        for kp in atom.keys {
          if kp is Var(vname, vsp) && is_active_nonconst(active_var_pol, vname) {
            return Some(
              (
                "E006: lattice variable `\{vname}` escapes into key column of `\{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) {
          match active_lat_owner.get(vname) {
            Some(owner_idx) if owner_idx != idx =>
              return Some(
                (
                  "E006: lattice variable `\{vname}` joined across body atoms in the same stratum",
                  vsp,
                ),
              )
            _ => ()
          }
        }
      }
      NegAtom(atom, _) => {
        for kp in atom.keys {
          if kp is Var(vname, vsp) && is_active_nonconst(active_var_pol, vname) {
            return Some(
              (
                "E006: lattice variable `\{vname}` used inside negated atom `not \{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_active_nonconst(active_var_pol, vname) {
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
          if kp is Var(vname, vsp) && is_active_nonconst(active_var_pol, vname) {
            return Some(
              (
                "E006: lattice variable `\{vname}` used as group-by key in `agg over \{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_active_nonconst(active_var_pol, vname) {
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

  // 2. Check all Filter expressions: must have polarity Const or Cov (+)
  for item in rule.body {
    match item {
      Filter(e) => {
        let p = eval_expr_polarity(e, active_var_pol, env)
        if p != Const && p != Cov {
          return Some(
            (
              "E006: non-monotone or anti-monotone filter on lattice variable in the same stratum",
              e.span(),
            ),
          )
        }
      }
      _ => ()
    }
  }

  // 3. Check Head key columns: MUST have polarity Const (no lattice var escape to keys!)
  for ke in rule.head.keys {
    let p = eval_expr_polarity(ke, active_var_pol, env)
    if p != Const {
      return Some(
        (
          "E006: lattice variable escapes into key column of head `\{rule.head.rel}`",
          ke.span(),
        ),
      )
    }
  }

  // 4. Check Head lattice value expression (if head is a `lat`)
  match (head_schema.lattice, rule.head.lat_val) {
    (Some((_, head_lat)), Some(ve)) => {
      let p = eval_expr_polarity(ve, active_var_pol, env)
      if !lattice_accepts_head_polarity(head_lat, p) {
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
/// Runs Tarjan's SCC algorithm over `0 ..< n` and returns SCCs in reverse
/// topological order (dependencies first: Stratum 0 has no outgoing deps).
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
      // Sort nodes within SCC for deterministic stratum ordering
      comp.sort()
      sccs.push(comp)
    }
  }

  for v = 0; v < n; v = v + 1 {
    if index[v] == -1 {
      strongconnect(v)
    }
  }
  // Because `adj[head]` points to `body` (head depends on body), Tarjan emits
  // leaf dependencies FIRST — already in exact evaluation order (Stratum 0..S-1)!
  sccs
}

///|
/// Validates, range-checks, polarity-checks (2-pass E006), and stratifies
/// a parsed `ProgramAst` (combined with any pre-existing schemas in `base_schemas`).
fn check_program(
  ast : ProgramAst,
  base_schemas : Array[RelSchema],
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
  let rules : Array[RuleStmt] = []

  // Step 1: Collect declarations
  for stmt in ast.stmts {
    match stmt {
      Rel(d) => {
        if name_to_id.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate relation declaration `\{d.name}`",
            span=d.span,
            source=ast.source,
          )
        }
        let cols : Array[(String, ColType)] = Array(capacity=d.cols.length())
        for c in d.cols {
          cols.push((c.name, c.ty))
        }
        let id = schemas.length()
        schemas.push({ name: d.name, id, key_cols: cols, lattice: None, })
        name_to_id[d.name] = id
      }
      Lat(d) => {
        if name_to_id.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate lattice declaration `\{d.name}`",
            span=d.span,
            source=ast.source,
          )
        }
        match d.lattice {
          Custom(lname) =>
            if !env.custom_lattices.contains(lname) {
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
          _ => ()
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
      Rule(r) => rules.push(r)
    }
  }

  // Step 2: Validate ground facts (arity + groundness — no unbound variables)
  let empty_bound : Map[String, VarOrigin] = Map([])
  for f in facts {
    let sch = find_rel_schema(schemas, name_to_id, f.rel, f.span, ast.source)
    check_atom_arity(
      sch,
      f.keys.length(),
      f.lat_val is Some(_),
      f.span,
      ast.source,
    )
    for ci = 0; ci < f.keys.length(); ci = ci + 1 {
      let ke = f.keys[ci]
      check_expr_fns_and_vars(
        ke,
        empty_bound,
        env,
        ast.source,
        "ground fact `\{f.rel}`",
      )
      check_col_type(
        sch.key_cols[ci].1,
        infer_expr_type(ke, empty_bound, env),
        ke.span(),
        ast.source,
        "ground fact `\{f.rel}` column `\{sch.key_cols[ci].0}`",
      )
    }
    match (sch.lattice, f.lat_val) {
      (Some((vname, lat_kind)), Some(ve)) => {
        check_expr_fns_and_vars(
          ve,
          empty_bound,
          env,
          ast.source,
          "ground fact `\{f.rel}`",
        )
        check_lattice_val_type(
          lat_kind,
          ve,
          empty_bound,
          env,
          ast.source,
          "ground fact `\{f.rel}` lattice column `\{vname}`",
        )
      }
      _ => ()
    }
  }

  // Step 3: Validate rules (arity, Range Restriction E002, Agg scoping, Pass 1 edges)
  let dep_edges : Array[DepEdge] = []
  let rule_body_schemas : Array[Array[RelSchema?]] = []
  let agg_col_types : Map[(Int32, Int32), ColType] = Map([])

  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let rule = rules[r_idx]
    let head_sch = find_rel_schema(
      schemas,
      name_to_id,
      rule.head.rel,
      rule.head.span,
      ast.source,
    )
    check_atom_arity(
      head_sch,
      rule.head.keys.length(),
      rule.head.lat_val is Some(_),
      rule.head.span,
      ast.source,
    )

    resolve_rule_body_calls(rule.body, schemas, name_to_id, env, ast.source)

    let bound : Map[String, VarOrigin] = Map([])
    let b_schemas : Array[RelSchema?] = Array::make(rule.body.length(), None)

    // 3a. Bind variables from positive atoms first (order-independent positive binding)
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        PosAtom(atom) => {
          let sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            ast.source,
          )
          check_atom_arity(
            sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            ast.source,
          )
          b_schemas[b_idx] = Some(sch)
          for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
            match atom.keys[ci] {
              Var(vname, _) =>
                if !bound.contains(vname) {
                  bound[vname] = KeyCol(sch.key_cols[ci].1)
                }
              _ => ()
            }
          }
          match (sch.lattice, atom.lat_val) {
            (Some((_, lat_kind)), Some(Var(vname, _))) =>
              if !bound.contains(vname) {
                bound[vname] = LatCol(lat_kind, b_idx)
              }
            _ => ()
          }
        }
        _ => ()
      }
    }

    // Snapshot outer positive vars before `let` / `agg` bindings
    let outer_pos_vars : Map[String, Bool] = Map([])
    bound.each(fn(k, _) { outer_pos_vars[k] = true })

    // 3b. Check `let` and `agg` bindings in order (Range Restriction + Soufflé agg rules)
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        LetBind(target~, target_span~, expr~, ..) => {
          if bound.contains(target) {
            raise DatalogError::make(
              UnboundVariable,
              "`let \{target}` shadows an already-bound variable in rule for `\{rule.head.rel}`",
              span=target_span,
              source=ast.source,
              hint="use a fresh variable name or write an equality filter `\{target} == ...`",
            )
          }
          check_expr_fns_and_vars(
            expr,
            bound,
            env,
            ast.source,
            "`let \{target}` expression",
          )
          let ty = infer_expr_type(expr, bound, env)
          bound[target] = LocalLet(ty, Const, None)
        }
        AggBind(target~, target_span~, op~, col~, col_span~, atom~, span~) => {
          if bound.contains(target) {
            raise DatalogError::make(
              UnboundVariable,
              "`let \{target} = agg ...` shadows an already-bound variable",
              span=target_span,
              source=ast.source,
              hint="choose a fresh variable name for the aggregation result",
            )
          }
          let agg_sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            ast.source,
          )
          check_atom_arity(
            agg_sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            ast.source,
          )
          b_schemas[b_idx] = Some(agg_sch)

          // Collect inner vars in `atom` with their column types
          let inner_vars : Map[String, (ColType, Bool)] = Map([]) // (col_type, is_valid_numeric_for_agg)
          for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
            match atom.keys[ci] {
              Var(vname, _) => {
                let cty = agg_sch.key_cols[ci].1
                let num_ok = cty == Int || cty == Float || cty == Any
                inner_vars[vname] = (cty, num_ok)
              }
              _ => ()
            }
          }
          match (agg_sch.lattice, atom.lat_val) {
            (Some((_, lat_kind)), Some(Var(vname, _))) =>
              match lattice_is_numeric_aggregatable(lat_kind) {
                Some(nty) => inner_vars[vname] = (nty, true)
                None =>
                  inner_vars[vname] = (lattice_value_col_type(lat_kind), false)
              }
            _ => ()
          }

          // Determine agg result type & verify `col` for sum/min/max
          let res_ty : ColType = match op {
            Count => Int
            Sum | Min | Max => {
              let col_name = col.unwrap()
              let csp = col_span.unwrap()
              match inner_vars.get(col_name) {
                None =>
                  raise DatalogError::make(
                    UnboundVariable,
                    "aggregation column `\{col_name}` does not appear in `over \{atom.rel}(...)`",
                    span=csp,
                    source=ast.source,
                    hint="bind `\{col_name}` inside `over \{atom.rel}(...)`",
                  )
                Some((cty, num_ok)) => {
                  if !num_ok {
                    raise DatalogError::make(
                      TypeMismatch,
                      "cannot apply numeric aggregation to non-numeric column `\{col_name}`",
                      span=csp,
                      source=ast.source,
                      hint="`sum`/`min`/`max` only support `Int`, `Float`, `Min<T>`, or `Max<T>` columns",
                    )
                  }
                  cty
                }
              }
            }
          }
          agg_col_types[(r_idx, b_idx)] = res_ty
          bound[target] = AggResult(res_ty)

          // Any inner variable that is NOT outer-bound must NOT be referenced outside this AggBind
          // (checked automatically because we do NOT add inner_vars into `bound`!)
          // Emit Strict dependency edge for aggregation!
          dep_edges.push({
            from_rel: agg_sch.id,
            to_rel: head_sch.id,
            kind: Strict("aggregation over `\{agg_sch.name}`"),
            span,
            is_e006: false,
          })
        }
        _ => ()
      }
    }

    // 3c. Check NegAtom and Filter variables (Range Restriction E002)
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        NegAtom(atom, nsp) => {
          let neg_sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            ast.source,
          )
          check_atom_arity(
            neg_sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            ast.source,
          )
          b_schemas[b_idx] = Some(neg_sch)
          for kp in atom.keys {
            match kp {
              Var(vname, vsp) =>
                if !bound.contains(vname) {
                  raise DatalogError::make(
                    UnboundVariable,
                    "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                    span=vsp,
                    source=ast.source,
                    hint="bind `\{vname}` in a positive body atom or use `_`",
                  )
                }
              _ => ()
            }
          }
          match atom.lat_val {
            Some(Var(vname, vsp)) =>
              if !bound.contains(vname) {
                raise DatalogError::make(
                  UnboundVariable,
                  "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                  span=vsp,
                  source=ast.source,
                  hint="use `_` to test key absence (`not \{atom.rel}(...; _)`) or bind `\{vname}` positively",
                )
              }
            _ => ()
          }
          dep_edges.push({
            from_rel: neg_sch.id,
            to_rel: head_sch.id,
            kind: Strict("negation `not \{neg_sch.name}`"),
            span: nsp,
            is_e006: false,
          })
        }
        Filter(e) =>
          check_expr_fns_and_vars(e, bound, env, ast.source, "rule filter")
        _ => ()
      }
    }

    // 3d. Check Head variables, expressions, and declared column types
    for ci = 0; ci < rule.head.keys.length(); ci = ci + 1 {
      let ke = rule.head.keys[ci]
      check_expr_fns_and_vars(
        ke,
        bound,
        env,
        ast.source,
        "head `\{rule.head.rel}`",
      )
      check_col_type(
        head_sch.key_cols[ci].1,
        infer_expr_type(ke, bound, env),
        ke.span(),
        ast.source,
        "head `\{rule.head.rel}` column `\{head_sch.key_cols[ci].0}`",
      )
    }
    match (head_sch.lattice, rule.head.lat_val) {
      (Some((vname, lat_kind)), Some(ve)) => {
        check_expr_fns_and_vars(
          ve,
          bound,
          env,
          ast.source,
          "head lattice value of `\{rule.head.rel}`",
        )
        check_lattice_val_type(
          lat_kind,
          ve,
          bound,
          env,
          ast.source,
          "head `\{rule.head.rel}` lattice column `\{vname}`",
        )
      }
      _ => ()
    }

    // 3e. Also ensure any AggBind group-by variable (appearing in outer rule) was bound by an outer positive atom
    let outer_used_vars : Map[String, Span] = Map([])
    let tmp_vars : Array[(String, Span)] = []
    for ke in rule.head.keys {
      collect_expr_vars(ke, tmp_vars)
    }
    match rule.head.lat_val {
      Some(ve) => collect_expr_vars(ve, tmp_vars)
      None => ()
    }
    for item in rule.body {
      match item {
        Filter(e) | LetBind(expr=e, ..) => collect_expr_vars(e, tmp_vars)
        NegAtom(atom, _) => {
          for kp in atom.keys {
            match kp {
              Var(vn, vsp) => tmp_vars.push((vn, vsp))
              _ => ()
            }
          }
          match atom.lat_val {
            Some(Var(vn, vsp)) => tmp_vars.push((vn, vsp))
            _ => ()
          }
        }
        _ => ()
      }
    }
    for pair in tmp_vars {
      outer_used_vars[pair.0] = pair.1
    }
    for item in rule.body {
      match item {
        AggBind(atom~, ..) =>
          for kp in atom.keys {
            match kp {
              Var(vn, vsp) =>
                if outer_used_vars.contains(vn) && !outer_pos_vars.contains(vn) {
                  raise DatalogError::make(
                    UnboundVariable,
                    "aggregation variable `\{vn}` in `over \{atom.rel}` cannot escape without being bound by an outer positive atom",
                    span=vsp,
                    source=ast.source,
                    hint="bind group-by variable `\{vn}` in an outer positive atom in the rule body",
                  )
                }
              _ => ()
            }
          }
        _ => ()
      }
    }

    // 3f. Pass 1: Per-atom edge labeling (`Monotone` vs `Strict` E006)
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        PosAtom(atom) => {
          let b_sch = b_schemas[b_idx].unwrap()
          match b_sch.lattice {
            None =>
              dep_edges.push({
                from_rel: b_sch.id,
                to_rel: head_sch.id,
                kind: Monotone,
                span: atom.span,
                is_e006: false,
              })
            Some(_) => {
              let single : Map[Int32, Bool] = Map([])
              single[b_idx] = true
              match
                check_rule_monotonicity(rule, head_sch, b_schemas, single, env) {
                None =>
                  dep_edges.push({
                    from_rel: b_sch.id,
                    to_rel: head_sch.id,
                    kind: Monotone,
                    span: atom.span,
                    is_e006: false,
                  })
                Some((reason, err_sp)) =>
                  dep_edges.push({
                    from_rel: b_sch.id,
                    to_rel: head_sch.id,
                    kind: Strict(reason),
                    span: err_sp,
                    is_e006: true,
                  })
              }
            }
          }
        }
        _ => ()
      }
    }

    rule_body_schemas.push(b_schemas)
  }

  // Step 4: Tarjan SCC stratification
  let n_rels = schemas.length()
  let adj : Array[Array[Int32]] = Array::makei(n_rels, fn(_) { [] })
  for e in dep_edges {
    // adj[head] -> body (so leaf dependencies appear first in Tarjan output)
    adj[e.to_rel].push(e.from_rel)
  }
  let sccs = tarjan_scc(n_rels, adj)
  let rel_stratum = Array::make(n_rels, 0)
  for s_idx = 0; s_idx < sccs.length(); s_idx = s_idx + 1 {
    for rid in sccs[s_idx] {
      rel_stratum[rid] = s_idx
    }
  }

  // Verify no `Strict` edge stays within the same SCC
  for e in dep_edges {
    if rel_stratum[e.from_rel] == rel_stratum[e.to_rel] {
      match e.kind {
        Strict(reason) => {
          let from_name = schemas[e.from_rel].name
          let to_name = schemas[e.to_rel].name
          if e.is_e006 {
            raise DatalogError::make(
              NonMonotoneLatticeRead,
              "\{reason} (cycle between `\{from_name}` and `\{to_name}`)",
              span=e.span,
              source=ast.source,
              hint="move the non-monotone read of `\{from_name}` into a separate relation in a strictly higher stratum",
            )
          } else {
            raise DatalogError::make(
              StratificationCycle,
              "unstratifiable cycle through \{reason}: `\{from_name}` -> `\{to_name}` -> `\{from_name}`",
              span=e.span,
              source=ast.source,
              hint="break the cycle so negation or aggregation only reads relations from strictly lower strata",
            )
          }
        }
        Monotone => ()
      }
    }
  }

  // Step 5: Pass 2 — Joint intra-SCC polarity check (catches `d_min + d_max`, `d1 <= d2`, etc.)
  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let rule = rules[r_idx]
    let head_id = name_to_id[rule.head.rel]
    let head_sch = schemas[head_id]
    let h_stratum = rel_stratum[head_id]
    let b_schemas = rule_body_schemas[r_idx]
    let active_in_scc : Map[Int32, Bool] = Map([])
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        PosAtom(_) => {
          let b_sch = b_schemas[b_idx].unwrap()
          if b_sch.lattice is Some(_) && rel_stratum[b_sch.id] == h_stratum {
            active_in_scc[b_idx] = true
          }
        }
        _ => ()
      }
    }
    if active_in_scc.length() > 0 {
      match
        check_rule_monotonicity(rule, head_sch, b_schemas, active_in_scc, env) {
        Some((reason, err_sp)) =>
          raise DatalogError::make(
            NonMonotoneLatticeRead,
            reason,
            span=err_sp,
            source=ast.source,
            hint="separate conflicting lattice reads across strata or avoid non-monotone operations inside recursive cycles",
          )
        None => ()
      }
    }
  }

  // Step 6: Group rules by head stratum, detect recursive strata & build inter-stratum DAG
  let n_strata = sccs.length()
  let strata_rules : Array[Array[Int32]] = Array::makei(n_strata, fn(_) { [] })
  let strata_recursive = Array::make(n_strata, false)
  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let head_id = name_to_id[rules[r_idx].head.rel]
    let s = rel_stratum[head_id]
    strata_rules[s].push(r_idx)
    let b_schemas = rule_body_schemas[r_idx]
    for b_idx = 0; b_idx < rules[r_idx].body.length(); b_idx = b_idx + 1 {
      match rules[r_idx].body[b_idx] {
        PosAtom(_) => {
          let b_id = b_schemas[b_idx].unwrap().id
          if rel_stratum[b_id] == s {
            strata_recursive[s] = true
          }
        }
        _ => ()
      }
    }
  }

  // Inter-stratum edges: from_stratum -> (to_stratum, is_strict)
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
    agg_col_types,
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
