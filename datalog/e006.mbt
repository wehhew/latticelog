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
        // Monotone interval arithmetic & lattice ops
        "iv_add" | "iv_sub" | "iv_mul" | "iv_meet" | "iv_join" =>
          match combine_same_mono(tones[0], tones[1]) {
            Mono(Interval) => Mono(Interval)
            _ => NonMono
          }
        // Discrete-only interval / flat / scalar / string functions
        "iv"
        | "iv_point"
        | "iv_le"
        | "iv_ge"
        | "iv_lt"
        | "iv_gt"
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
        | "str_starts_with"
        | "str_ends_with"
        | "str_lower"
        | "str_upper"
        | "str_trim"
        | "str_index_of"
        | "str_last_index_of"
        | "str_slice"
        | "str_split_set"
        | "to_str"
        | "parse_int" => NonMono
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
        "is_subset" =>
          if tones[0] == Discrete && tones[1] == Mono(SetUnion) {
            Mono(BoolOr)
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
                          "lattice variable `\{vname}` joined across multiple body atoms in the same stratum",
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
          return Some(
            (
              "`let \{target}` unified with active same-stratum lattice variable",
              expr.span(),
            ),
          )
        }
        let tone = eval_expr_tone(expr, active_tone, env)
        if tone == NonMono {
          return Some(
            (
              "non-monotone `let \{target}` expression on same-stratum lattice variable",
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
                "lattice variable `\{vname}` escapes into key column of `\{atom.rel}`",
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
              "non-discrete variable `\{vname}` matched in lattice column of `\{atom.rel}`",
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
                "lattice variable `\{vname}` used inside negated atom `not \{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) {
          return Some(
            (
              "lattice variable `\{vname}` used inside negated atom `not \{atom.rel}`",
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
                "lattice variable `\{vname}` used as group-by key in `agg over \{atom.rel}`",
                vsp,
              ),
            )
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) &&
          is_non_discrete(active_tone, vname) {
          return Some(
            (
              "lattice variable `\{vname}` used inside `agg over \{atom.rel}`",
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
            "non-monotone or anti-monotone filter on lattice variable in the same stratum",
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
          "lattice variable escapes into key column of head `\{rule.head.rel}`",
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
            "head value expression of `\{rule.head.rel}` is non-monotone or antitone wrt target lattice",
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
