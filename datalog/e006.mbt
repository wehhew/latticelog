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
fn lattice_kind_label(k : LatticeKind) -> String {
  match k {
    MinInt => "Min<Int>"
    MaxInt => "Max<Int>"
    MinFloat => "Min<Float>"
    MaxFloat => "Max<Float>"
    BoolOr => "BoolOr"
    BoolAnd => "BoolAnd"
    SetUnion => "SetUnion"
    Flat(inner) => "Flat<\{col_type_name(inner)}>"
    Interval => "Interval"
    Custom(name) => name
  }
}

///|
fn tone_label(t : ValTone) -> String {
  match t {
    Discrete => "Discrete"
    NonMono => "NonMono"
    Mono(k) => "Mono(\{lattice_kind_label(k)})"
  }
}

///|
fn lattice_kind_label_of(active_tone : ValToneEnv, vname : String) -> String {
  match active_tone.get(vname) {
    Some(Mono(k)) => lattice_kind_label(k)
    Some(NonMono) => "NonMono"
    Some(Discrete) | None => "?"
  }
}

///|
fn lat_var_desc(active_tone : ValToneEnv, vname : String) -> String {
  "`\{vname}` (\{lattice_kind_label_of(active_tone, vname)})"
}

///|
fn first_lat_owner_label(
  rule : RuleStmt,
  active_atom_indices : Array[Bool],
  active_tone : ValToneEnv,
) -> String {
  for idx = 0; idx < rule.body.length(); idx = idx + 1 {
    if active_atom_indices[idx] {
      match rule.body[idx] {
        PosAtom(atom) =>
          match atom.lat_val {
            Some(Var(vname, _)) =>
              if is_non_discrete(active_tone, vname) {
                return lat_var_desc(active_tone, vname)
              }
            _ => ()
          }
        _ => ()
      }
    }
  }
  "lattice"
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
              "lattice variable \{lat_var_desc(active_tone, vname)} used inside `agg over \{atom.rel}`",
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
            "filter \{first_lat_owner_label(rule, active_atom_indices, active_tone)} tone \{tone_label(t)}",
            e.span(),
          ),
        )
      }
    }
  }

  // Pass D: Head keys must be `Discrete`; Head lattice value must be `Discrete` or `Mono(head_lat)`
  for ke in rule.head.keys {
    let t = eval_expr_tone(ke, active_tone, env)
    if t != Discrete {
      return Some(
        (
          "\{first_lat_owner_label(rule, active_atom_indices, active_tone)} in key of head `\{rule.head.rel}`",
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
        let target = lattice_kind_label(head_lat)
        let who = first_lat_owner_label(rule, active_atom_indices, active_tone)
        let reason = "head `\{rule.head.rel}` \{who} tone \{tone_label(t)}; target \{target}"
        return Some((reason, ve.span()))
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
  let state = Array::make(m, 0) // 0=unvisited, 1=visiting, 2=done
  let order : Array[Int32] = Array(capacity=m)

  let collect_node_edges = fn(
    u : Int32,
  ) -> Array[(Int32, String, Span, Bool)] raise DatalogError {
    let edges : Array[(Int32, String, Span, Bool)] = []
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
          if dep_owner.get(vname) is Some(dep_u) {
            edges.push((dep_u, vname, vsp, false))
          }
        }
      }
      AggBind(target~, atom~, ..) => {
        for kp in atom.keys {
          if kp is Var(vname, vsp) && vname != target {
            if dep_owner.get(vname) is Some(dep_u) {
              edges.push((dep_u, vname, vsp, true))
            }
          }
        }
        if atom.lat_val is Some(Var(vname, vsp)) && vname != target {
          if dep_owner.get(vname) is Some(dep_u) {
            edges.push((dep_u, vname, vsp, true))
          }
        }
      }
      _ => ()
    }
    edges
  }

  let dfs_stack : Array[(Int32, Array[(Int32, String, Span, Bool)], Int32)] = []
  for start = 0; start < m; start = start + 1 {
    if state[start] != 0 {
      continue
    }
    state[start] = 1
    dfs_stack.push((start, collect_node_edges(start), 0))
    while dfs_stack.length() > 0 {
      let top = dfs_stack.length() - 1
      let (u, edges, ei) = dfs_stack[top]
      if ei < edges.length() {
        dfs_stack[top] = (u, edges, ei + 1)
        let (dep_u, vname, vsp, is_agg) = edges[ei]
        if state[dep_u] == 1 {
          if is_agg {
            raise DatalogError::make(
              UnboundVariable,
              "cyclic dependency between `agg` and `let` involving `\{vname}`",
              span=vsp,
              source=src,
              hint="break the cycle between `agg` group-by variables and `let` bindings",
            )
          } else {
            raise DatalogError::make(
              UnboundVariable,
              "cyclic dependency involving `\{vname}`",
              span=vsp,
              source=src,
              hint="break the cycle between `let` and `agg` bindings",
            )
          }
        } else if state[dep_u] == 0 {
          state[dep_u] = 1
          dfs_stack.push((dep_u, collect_node_edges(dep_u), 0))
        }
      } else {
        state[u] = 2
        order.push(bind_indices[u])
        ignore(dfs_stack.pop())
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
  let call_stack : Array[(Int32, Int32)] = []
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
    call_stack.push((start, 0))
    while call_stack.length() > 0 {
      let top = call_stack.length() - 1
      let (v, ei) = call_stack[top]
      let nbrs = adj[v]
      if ei < nbrs.length() {
        let w = nbrs[ei]
        call_stack[top] = (v, ei + 1)
        if index[w] == -1 {
          index[w] = next_idx
          lowlink[w] = next_idx
          next_idx += 1
          stack.push(w)
          on_stack[w] = true
          call_stack.push((w, 0))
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
        ignore(call_stack.pop())
        if call_stack.length() > 0 {
          let parent = call_stack[call_stack.length() - 1].0
          if lowlink[v] < lowlink[parent] {
            lowlink[parent] = lowlink[v]
          }
        }
      }
    }
  }
  sccs
}

///|
fn scc_cycle_witness(
  u : Int32,
  v : Int32,
  rev_adj : Array[Array[Int32]],
  rel_stratum : Array[Int32],
) -> Array[Int32] {
  if u == v {
    return [u, u]
  }
  let n = rev_adj.length()
  let parent = Array::make(n, -1)
  let seen = Array::make(n, false)
  let q : Array[Int32] = [v]
  seen[v] = true
  let scc = rel_stratum[u]
  let mut qi = 0
  while qi < q.length() && !seen[u] {
    let cur = q[qi]
    qi += 1
    for nxt = 0; nxt < n; nxt = nxt + 1 {
      if !seen[nxt] && rel_stratum[nxt] == scc {
        let mut has = false
        for p in rev_adj[nxt] {
          if p == cur {
            has = true
            break
          }
        }
        if has {
          seen[nxt] = true
          parent[nxt] = cur
          q.push(nxt)
        }
      }
    }
  }
  let cycle : Array[Int32] = [u]
  if !seen[u] {
    return [u, v, u]
  }
  let rev : Array[Int32] = []
  let mut x = u
  while x != -1 {
    rev.push(x)
    if x == v {
      break
    }
    x = parent[x]
  }
  for i = rev.length() - 1; i >= 0; i = i - 1 {
    cycle.push(rev[i])
  }
  cycle
}
