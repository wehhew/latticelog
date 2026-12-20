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
#derive(Eq)
priv enum ExprType {
  Scalar(ColType)
  Flat(ColType)
  TopLit
  Custom(String)
}

///|
/// Domain-indexed monotonicity tone of an expression wrt active same-SCC lattice vars.
#derive(Eq)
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
/// External registry snapshot passed into static validation.
priv struct CheckEnv {
  custom_lattices : Map[String, Int32]
  custom_fn_idx : Map[String, Int32]
  custom_fn_meta : Array[(Int32, Bool)] // index -> (arity, is_monotone)
}

///|
fn empty_check_env() -> CheckEnv {
  { custom_lattices: Map([]), custom_fn_idx: Map([]), custom_fn_meta: [] }
}

///|
fn CheckEnv::add_lattice(self : CheckEnv, name : String) -> Unit {
  self.custom_lattices[name] = 1
}

///|
fn CheckEnv::has_lattice(self : CheckEnv, name : String) -> Bool {
  self.custom_lattices.contains(name)
}

///|
fn CheckEnv::add_fn(
  self : CheckEnv,
  name : String,
  arity : Int32,
  is_monotone : Bool,
) -> Unit {
  match self.custom_fn_idx.get(name) {
    Some(i) => self.custom_fn_meta[i] = (arity, is_monotone)
    None => {
      let i = self.custom_fn_meta.length()
      self.custom_fn_meta.push((arity, is_monotone))
      self.custom_fn_idx[name] = i
    }
  }
}

///|
fn CheckEnv::has_fn(self : CheckEnv, name : String) -> Bool {
  self.custom_fn_idx.contains(name)
}

///|
fn CheckEnv::get_fn(self : CheckEnv, name : String) -> (Int32, Bool)? {
  match self.custom_fn_idx.get(name) {
    Some(i) => Some(self.custom_fn_meta[i])
    None => None
  }
}

///|
fn CheckEnv::push_fn_names(self : CheckEnv, out : Array[String]) -> Unit {
  self.custom_fn_idx.each((k, _) => out.push(k))
}

///|
fn CheckEnv::push_lattice_names(self : CheckEnv, out : Array[String]) -> Unit {
  self.custom_lattices.each((k, _) => out.push(k))
}

///|
/// Variable-to-`ExprType` environment backed by `Map[String, Int32]` + `Array[ExprType]`.
priv struct ExprTypeEnv {
  idx : Map[String, Int32]
  vals : Array[ExprType]
}

///|
fn ExprTypeEnv::new() -> ExprTypeEnv {
  { idx: Map([]), vals: [] }
}

///|
fn ExprTypeEnv::get(self : ExprTypeEnv, name : String) -> ExprType? {
  match self.idx.get(name) {
    Some(i) => Some(self.vals[i])
    None => None
  }
}

///|
fn ExprTypeEnv::set(self : ExprTypeEnv, name : String, ty : ExprType) -> Unit {
  match self.idx.get(name) {
    Some(i) => self.vals[i] = ty
    None => {
      let i = self.vals.length()
      self.vals.push(ty)
      self.idx[name] = i
    }
  }
}

///|
fn ExprTypeEnv::push_names(self : ExprTypeEnv, out : Array[String]) -> Unit {
  self.idx.each((k, _) => out.push(k))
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
  /// Per-rule metadata for each `AggBind`: `(body_idx, res_col_type, group_by_vars)`.
  agg_meta : Array[Array[(Int32, ColType, Array[String])]]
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
}

///|
fn CheckedProgram::get_agg_meta(
  self : CheckedProgram,
  r_idx : Int32,
  b_idx : Int32,
) -> (ColType, Array[String]) {
  for entry in self.agg_meta[r_idx] {
    if entry.0 == b_idx {
      return (entry.1, entry.2)
    }
  }
  abort("internal invariant violated: missing AggBind metadata")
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
      if in_neg && (lookup_builtin_arity(name) is Some(_) || env.has_fn(name)) {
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
        } else if lookup_builtin_arity(name) is None && !env.has_fn(name) {
          let candidates : Array[String] = []
          for s in schemas {
            candidates.push(s.name)
          }
          for bn in all_builtin_fn_names() {
            candidates.push(bn)
          }
          env.push_fn_names(candidates)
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
  var_types : ExprTypeEnv,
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
          var_types.push_names(candidates)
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
          match env.get_fn(name) {
            Some((ar, _)) => Some(ar)
            None => None
          }
      }
      match expected_arity {
        None => {
          let known = all_builtin_fn_names()
          env.push_fn_names(known)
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
        "iv_point" | "iv_le" | "iv_ge" | "iv_lt" | "iv_gt" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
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
        "iv_add" | "iv_sub" | "iv_mul" | "iv_meet" | "iv_join" => {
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
        "is_subset" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Set),
              arg_types[0],
              args[0].span(),
              src,
              "`is_subset`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Set),
              arg_types[1],
              args[1].span(),
              src,
              "`is_subset`",
            ),
          )
          Scalar(Bool)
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
        "str_len" | "parse_int" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Int)
        }
        "str_lower" | "str_upper" | "str_trim" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`\{name}`",
            ),
          )
          Scalar(Str)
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
        "str_contains" | "str_starts_with" | "str_ends_with" => {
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
        "str_index_of" | "str_last_index_of" => {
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
          Scalar(Int)
        }
        "str_slice" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`str_slice`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[1],
              args[1].span(),
              src,
              "`str_slice`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Int),
              arg_types[2],
              args[2].span(),
              src,
              "`str_slice`",
            ),
          )
          Scalar(Str)
        }
        "str_split_set" => {
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[0],
              args[0].span(),
              src,
              "`str_split_set`",
            ),
          )
          ignore(
            unify_expr_type_or_err(
              Scalar(Str),
              arg_types[1],
              args[1].span(),
              src,
              "`str_split_set`",
            ),
          )
          Scalar(Set)
        }
        "to_str" => Scalar(Str)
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
  var_types : ExprTypeEnv,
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
fn check_unique_col_names(
  rel_name : String,
  cols : Array[ColSpec],
  extra_val : String?,
  sp : Span,
  src : String,
) -> Unit raise DatalogError {
  let seen : Map[String, Int32] = Map([])
  for c in cols {
    if seen.contains(c.name) {
      raise DatalogError::make(
        DuplicateDeclaration,
        "duplicate column name `\{c.name}` in declaration of `\{rel_name}`",
        span=sp,
        source=src,
      )
    }
    seen[c.name] = 1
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
