// 【文件说明】E006 单调性检查器：拦截“循环还没算完就做了会反悔的判断”。
// - 给每个表达式打上安全标签 ValTone：Discrete（固定值）、Mono（只朝安全方向变化）、
//   NonMono（可能反悔，直接报 E006）。
// - 同一循环组（SCC）内只允许单调读取；判等、反向阈值、拆包等操作要挪到下一层。

///|
fn is_nonneg_numeric_literal(e : Expr) -> Bool {
  match e {
    LitInt(v, _) => v >= 0L
    LitFloat(d, _) => d >= 0.0
    _ => false
  }
}

///|
/// Variable-to-`ValTone` environment backed by `Map[String, Int32]` + `Array[ValTone]`.
priv struct ValToneEnv {
  idx : Map[String, Int32]
  vals : Array[ValTone]
}

///|
fn ValToneEnv::new() -> ValToneEnv {
  { idx: Map([]), vals: [], }
}

///|
fn ValToneEnv::get(self : ValToneEnv, name : String) -> ValTone? {
  match self.idx.get(name) {
    Some(i) => Some(self.vals[i])
    None => None
  }
}

///|
fn ValToneEnv::set(self : ValToneEnv, name : String, tone : ValTone) -> Unit {
  match self.idx.get(name) {
    Some(i) => self.vals[i] = tone
    None => {
      let i = self.vals.length()
      self.vals.push(tone)
      self.idx[name] = i
    }
  }
}

///|
fn is_non_discrete(active_tone : ValToneEnv, vname : String) -> Bool {
  match active_tone.get(vname) {
    Some(Discrete) | None => false
    Some(_) => true
  }
}

///|
fn lattice_kind_name(lat : LatticeKind) -> String {
  match lat {
    MinInt => "Min<Int>"
    MaxInt => "Max<Int>"
    MinFloat => "Min<Float>"
    MaxFloat => "Max<Float>"
    BoolOr => "BoolOr"
    BoolAnd => "BoolAnd"
    SetUnion => "SetUnion"
    Flat(c) => "Flat<\{col_type_name(c)}>"
    Interval => "Interval"
    Custom(n) => n
  }
}

///|
fn val_tone_name(t : ValTone) -> String {
  match t {
    Mono(lat) => "Mono(\{lattice_kind_name(lat)})"
    _ => "NonMono"
  }
}

///|
fn var_tone_desc(active_tone : ValToneEnv, vname : String) -> String {
  if vname == "" {
    return "lattice variable"
  }
  match active_tone.get(vname) {
    Some(Mono(lat)) => "`\{vname}` (\{lattice_kind_name(lat)})"
    _ => "`\{vname}`"
  }
}

///|
fn e006_var_err(
  active_tone : ValToneEnv,
  prefix : String,
  vname : String,
  mid : String,
  rel : String,
  sp : Span,
) -> (String, Span)? {
  Some(("\{prefix}\{var_tone_desc(active_tone, vname)}\{mid}\{rel}`", sp))
}

///|
fn first_non_discrete_pat(
  pats : Array[Pattern],
  lat_val : Pattern?,
  active_tone : ValToneEnv,
) -> (String, Span)? {
  for kp in pats {
    if kp is Var(vname, vsp) && is_non_discrete(active_tone, vname) {
      return Some((vname, vsp))
    }
  }
  if lat_val is Some(Var(vname, vsp)) && is_non_discrete(active_tone, vname) {
    return Some((vname, vsp))
  }
  None
}

///|
fn find_expr_var(
  expr : Expr,
  active_tone : ValToneEnv?,
  dep_owner : Map[String, Int32]?,
  want_u : Int32,
) -> (String, Span)? {
  match expr {
    Var(name, sp) => {
      let matched = match active_tone {
        Some(at) => is_non_discrete(at, name)
        None =>
          match dep_owner {
            Some(dm) => dm.get(name) == Some(want_u)
            None => false
          }
      }
      if matched {
        Some((name, sp))
      } else {
        None
      }
    }
    Unary(_, inner, _) => find_expr_var(inner, active_tone, dep_owner, want_u)
    Binary(_, l, r, _) =>
      match find_expr_var(l, active_tone, dep_owner, want_u) {
        Some(res) => Some(res)
        None => find_expr_var(r, active_tone, dep_owner, want_u)
      }
    LitSet(elems, _) | Call(_, elems, _) => {
      for e in elems {
        if find_expr_var(e, active_tone, dep_owner, want_u) is Some(res) {
          return Some(res)
        }
      }
      None
    }
    _ => None
  }
}

///|
fn find_non_discrete_expr_var(expr : Expr, active_tone : ValToneEnv) -> String {
  match find_expr_var(expr, Some(active_tone), None, 0) {
    Some((v, _)) => v
    None => ""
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
/// Computes domain-indexed `ValTone` for `expr` wrt `active_tone`.
fn eval_expr_tone(
  expr : Expr,
  active_tone : ValToneEnv,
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
      let op = match lookup_builtin_op(name) {
        Some(o) => o
        None =>
          return match env.get_fn(name) {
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
      match op {
        // Only legal same-SCC interval predicates
        IvLoLe | IvHiGe | IvContains =>
          if tones[0] == Mono(Interval) && tones[1] == Discrete {
            Mono(BoolOr)
          } else {
            NonMono
          }
        IvNotEmpty =>
          if tones[0] == Mono(Interval) {
            Mono(BoolOr)
          } else {
            NonMono
          }
        // Monotone interval arithmetic & lattice ops
        IvAdd | IvSub | IvMul | IvMeet | IvJoin =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(Interval) => Mono(Interval)
            _ => NonMono
          }
        // Set ops
        Union | Intersect =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(SetUnion) => Mono(SetUnion)
            _ => NonMono
          }
        Diff =>
          if tones[1] == Discrete && tones[0] == Mono(SetUnion) {
            Mono(SetUnion)
          } else {
            NonMono
          }
        IsSubset =>
          if tones[0] == Discrete && tones[1] == Mono(SetUnion) {
            Mono(BoolOr)
          } else {
            NonMono
          }
        Size => if tones[0] == Mono(SetUnion) { Mono(MaxInt) } else { NonMono }
        // Flat ops
        IsTop => if tones[0] is Mono(Flat(_)) { Mono(BoolOr) } else { NonMono }
        FlatAdd | FlatSub | FlatMul =>
          match (tones[0], tones[1]) {
            (Mono(Flat(Int)), Discrete)
            | (Discrete, Mono(Flat(Int)))
            | (Mono(Flat(Int)), Mono(Flat(Int))) => Mono(Flat(Int))
            (Mono(Flat(Float)), Discrete)
            | (Discrete, Mono(Flat(Float)))
            | (Mono(Flat(Float)), Mono(Flat(Float))) => Mono(Flat(Float))
            _ => NonMono
          }
        // Numeric monotone ops & conversions
        MinVal | MaxVal =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(lat) if is_ordered_num_lattice(lat) => Mono(lat)
            _ => NonMono
          }
        ToFloat =>
          match tones[0] {
            Mono(MinInt) => Mono(MinFloat)
            Mono(MaxInt) => Mono(MaxFloat)
            _ => NonMono
          }
        ToInt =>
          match tones[0] {
            Mono(MinFloat) => Mono(MinInt)
            Mono(MaxFloat) => Mono(MaxInt)
            _ => NonMono
          }
        _ => NonMono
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
  active_atom_indices : Array[Bool],
  env : CheckEnv,
) -> (String, Span)? {
  let active_tone = ValToneEnv::new()
  let active_lat_owner : Map[String, Int32] = Map([])

  // 0. Bind active lattice variables and reject constant patterns / duplicate active joins
  for idx = 0; idx < rule.body.length(); idx = idx + 1 {
    if !active_atom_indices[idx] {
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
                          "lattice variable `\{vname}` joined across multiple body atoms in the same stratum",
                          vsp,
                        ),
                      )
                    } else {
                      active_lat_owner[vname] = idx
                      active_tone.set(vname, Mono(lat_kind))
                    }
                  _ =>
                    return Some(
                      (
                        "constant equality pattern in lattice column of `\{atom.rel}` is non-monotone",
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
          let vctx = var_tone_desc(active_tone, target)
          return Some(
            (
              "`let` target \{vctx} unified with active lattice variable",
              expr.span(),
            ),
          )
        }
        let tone = eval_expr_tone(expr, active_tone, env)
        if tone == NonMono {
          let vctx = var_tone_desc(
            active_tone,
            find_non_discrete_expr_var(expr, active_tone),
          )
          return Some(
            ("non-monotone `let \{target}` on \{vctx} (NonMono)", expr.span()),
          )
        }
        active_tone.set(target, tone)
      }
      _ => ()
    }
  }

  // Pass B: verify no non-discrete variable escapes into key columns, cross-atom
  // lattice joins (including `let`-aliased vars on `atom.lat_val`), `not`, or `agg`.
  for idx = 0; idx < rule.body.length(); idx = idx + 1 {
    match rule.body[idx] {
      PosAtom(atom) => {
        if first_non_discrete_pat(atom.keys, None, active_tone)
          is Some((vname, vsp)) {
          return e006_var_err(
            active_tone,
            "lattice variable ",
            vname,
            " escapes into key column of `",
            atom.rel,
            vsp,
          )
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) &&
          active_lat_owner.get(vname) != Some(idx) {
          return e006_var_err(
            active_tone,
            "non-discrete variable ",
            vname,
            " matched in lattice column of `",
            atom.rel,
            vsp,
          )
        }
      }
      NegAtom(atom, _) =>
        if first_non_discrete_pat(atom.keys, atom.lat_val, active_tone)
          is Some((vname, vsp)) {
          return e006_var_err(
            active_tone,
            "lattice variable ",
            vname,
            " used inside negated atom `not ",
            atom.rel,
            vsp,
          )
        }
      AggBind(atom~, ..) => {
        if first_non_discrete_pat(atom.keys, None, active_tone)
          is Some((vname, vsp)) {
          return e006_var_err(
            active_tone,
            "lattice variable ",
            vname,
            " used as group-by key in `agg over ",
            atom.rel,
            vsp,
          )
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) {
          return e006_var_err(
            active_tone,
            "lattice variable ",
            vname,
            " used inside `agg over ",
            atom.rel,
            vsp,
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
        let vctx = var_tone_desc(
          active_tone,
          find_non_discrete_expr_var(e, active_tone),
        )
        return Some(
          (
            "non-monotone filter on \{vctx} (tone \{val_tone_name(t)}, requires Discrete or Mono(BoolOr))",
            e.span(),
          ),
        )
      }
    }
  }

  // Pass D: Head keys must be `Discrete`; Head lattice value must be `Discrete` or `Mono(head_lat)`
  for ke in rule.head.keys {
    if eval_expr_tone(ke, active_tone, env) != Discrete {
      return e006_var_err(
        active_tone,
        "lattice variable ",
        find_non_discrete_expr_var(ke, active_tone),
        " escapes into key column of head `",
        rule.head.rel,
        ke.span(),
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
        let vctx = var_tone_desc(
          active_tone,
          find_non_discrete_expr_var(ve, active_tone),
        )
        return Some(
          (
            "head value of `\{rule.head.rel}` on \{vctx} has tone \{val_tone_name(t)}, incompatible with `\{lattice_kind_name(head_lat)}`",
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
fn collect_expr_bind_deps(
  expr : Expr,
  target : String,
  pos_vars : Map[String, Int32],
  dep_owner : Map[String, Int32],
  src : String,
  out : Array[Int32],
) -> Unit raise DatalogError {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => ()
    Var(vname, vsp) => {
      if vname == target && !pos_vars.contains(target) {
        raise DatalogError::make(
          UnboundVariable,
          "cyclic `let` dependency: `\{target}` references itself",
          span=vsp,
          source=src,
        )
      }
      if dep_owner.get(vname) is Some(dep_u) {
        out.push(dep_u)
      }
    }
    Unary(_, inner, _) =>
      collect_expr_bind_deps(inner, target, pos_vars, dep_owner, src, out)
    Binary(_, l, r, _) => {
      collect_expr_bind_deps(l, target, pos_vars, dep_owner, src, out)
      collect_expr_bind_deps(r, target, pos_vars, dep_owner, src, out)
    }
    LitSet(elems, _) | Call(_, elems, _) =>
      for e in elems {
        collect_expr_bind_deps(e, target, pos_vars, dep_owner, src, out)
      }
  }
}

///|
fn find_bind_dep_error_info(
  item : BodyItem,
  dep_owner : Map[String, Int32],
  want_u : Int32,
) -> (String, Span, Bool) {
  match item {
    LetBind(expr~, ..) =>
      match find_expr_var(expr, None, Some(dep_owner), want_u) {
        Some((vname, vsp)) => (vname, vsp, false)
        None => abort("unreachable")
      }
    AggBind(target~, atom~, ..) => {
      for kp in atom.keys {
        if kp is Var(vname, vsp) &&
          vname != target &&
          dep_owner.get(vname) == Some(want_u) {
          return (vname, vsp, true)
        }
      }
      if atom.lat_val is Some(Var(vname, vsp)) &&
        vname != target &&
        dep_owner.get(vname) == Some(want_u) {
        return (vname, vsp, true)
      }
      abort("unreachable")
    }
    _ => abort("unreachable")
  }
}

///|
fn topo_sort_binds(
  rule : RuleStmt,
  pos_vars : Map[String, Int32],
  src : String,
) -> Array[Int32] raise DatalogError {
  let bind_indices : Array[Int32] = []
  let let_targets : Map[String, Int32] = Map([])
  let agg_targets : Map[String, Int32] = Map([])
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
        let_targets[target] = 1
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
        agg_targets[target] = 1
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
  let adj : Array[Array[Int32]] = Array::makei(m, _ => [])
  for u = 0; u < m; u = u + 1 {
    let edges = adj[u]
    match rule.body[bind_indices[u]] {
      LetBind(target~, expr~, ..) =>
        collect_expr_bind_deps(expr, target, pos_vars, dep_owner, src, edges)
      AggBind(target~, atom~, ..) => {
        for kp in atom.keys {
          if kp is Var(vname, _) && vname != target {
            if dep_owner.get(vname) is Some(dep_u) {
              edges.push(dep_u)
            }
          }
        }
        if atom.lat_val is Some(Var(vname, _)) && vname != target {
          if dep_owner.get(vname) is Some(dep_u) {
            edges.push(dep_u)
          }
        }
      }
      _ => ()
    }
  }
  let state = Array::make(m, 0) // 0=unvisited, 1=visiting, 2=done
  let order : Array[Int32] = Array(capacity=m)
  let dfs_u : Array[Int32] = []
  let dfs_ei : Array[Int32] = []
  for start = 0; start < m; start = start + 1 {
    if state[start] != 0 {
      continue
    }
    state[start] = 1
    dfs_u.push(start)
    dfs_ei.push(0)
    while dfs_u.length() > 0 {
      let top = dfs_u.length() - 1
      let u = dfs_u[top]
      let ei = dfs_ei[top]
      let edges = adj[u]
      if ei < edges.length() {
        dfs_ei[top] = ei + 1
        let dep_u = edges[ei]
        if state[dep_u] == 1 {
          let (vname, vsp, is_agg) = find_bind_dep_error_info(
            rule.body[bind_indices[u]],
            dep_owner,
            dep_u,
          )
          let msg = if is_agg {
            "cyclic dependency between `agg` and `let` involving `\{vname}`"
          } else {
            "cyclic dependency involving `\{vname}`"
          }
          let hint = if is_agg {
            "break the cycle between `agg` group-by variables and `let` bindings"
          } else {
            "break the cycle between `let` and `agg` bindings"
          }
          raise DatalogError::make(
            UnboundVariable,
            msg,
            span=vsp,
            source=src,
            hint~,
          )
        } else if state[dep_u] == 0 {
          state[dep_u] = 1
          dfs_u.push(dep_u)
          dfs_ei.push(0)
        }
      } else {
        state[u] = 2
        order.push(bind_indices[u])
        ignore(dfs_u.pop())
        ignore(dfs_ei.pop())
      }
    }
  }
  order
}

///|
/// Iterative Tarjan SCC in reverse topological order (leaf dependencies first).
fn tarjan_scc(n : Int32, adj : Array[Array[Int32]]) -> Array[Array[Int32]] {
  let index = Array::make(n, -1)
  let lowlink = Array::make(n, 0)
  let on_stack = Array::make(n, false)
  let stack : Array[Int32] = []
  let sccs : Array[Array[Int32]] = []
  let call_v : Array[Int32] = []
  let call_ei : Array[Int32] = []
  let mut next_idx = 0

  for start = 0; start < n; start = start + 1 {
    if index[start] != -1 {
      continue
    }
    index[start] = next_idx
    lowlink[start] = next_idx
    next_idx += 1
    stack.push(start)
    on_stack[start] = true
    call_v.push(start)
    call_ei.push(0)
    while call_v.length() > 0 {
      let top = call_v.length() - 1
      let v = call_v[top]
      let ei = call_ei[top]
      let nbrs = adj[v]
      if ei < nbrs.length() {
        let w = nbrs[ei]
        call_ei[top] = ei + 1
        if index[w] == -1 {
          index[w] = next_idx
          lowlink[w] = next_idx
          next_idx += 1
          stack.push(w)
          on_stack[w] = true
          call_v.push(w)
          call_ei.push(0)
        } else if on_stack[w] {
          if index[w] < lowlink[v] {
            lowlink[v] = index[w]
          }
        }
      } else {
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
          comp.sort_by((a, b) => a.compare(b))
          sccs.push(comp)
        }
        ignore(call_v.pop())
        ignore(call_ei.pop())
        if call_v.length() > 0 {
          let parent = call_v[call_v.length() - 1]
          if lowlink[v] < lowlink[parent] {
            lowlink[parent] = lowlink[v]
          }
        }
      }
    }
  }
  sccs
}
