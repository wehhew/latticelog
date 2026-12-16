///|
/// Role of a positive body atom relative to the driving `Delta` atom in a
/// semi-naive rule branch (bound BEFORE greedy join reordering).
priv enum WindowRole {
  Old
  Delta
  Total
}

///|
/// Half-open epoch window `(lo_excl, hi_incl]` unifying cold start, Unified
/// Round 1, multi-upstream Bootstrap, mutual recursion, and non-recursive strata (`Cut 3`).
priv struct EpochWindow {
  lo_excl : Int32
  hi_incl : Int32
  use_delta_tids : Bool
}

///|
fn EpochWindow::is_empty(self : EpochWindow) -> Bool {
  self.lo_excl >= self.hi_incl
}

///|
fn EpochWindow::matches(self : EpochWindow, ep : Int32) -> Bool {
  ep > self.lo_excl && ep <= self.hi_incl
}

///|
priv struct BranchWindows {
  old_win : EpochWindow
  delta_win : EpochWindow
  total_win : EpochWindow
}

///|
fn BranchWindows::for_role(
  self : BranchWindows,
  role : WindowRole,
) -> EpochWindow {
  match role {
    Old => self.old_win
    Delta => self.delta_win
    Total => self.total_win
  }
}

///|
/// Compiled expression with pre-interned `ValId` literals and register indices.
priv enum CompiledExpr {
  Const(ValId)
  Reg(Int32)
  SetLit(FixedArray[CompiledExpr])
  Unary(UnOp, CompiledExpr)
  Binary(BinOp, CompiledExpr, CompiledExpr)
  Call(String, FixedArray[CompiledExpr])
}

///|
/// Access strategy for stratified `NegAtom` checks on frozen lower strata.
priv enum NegMode {
  NegPk(FixedArray[Int32])
  NegIndex(Int32, FixedArray[Int32])
  NegScan
}

///|
/// Linear instruction stream executed by `exec_ops` over a flat register frame (`Cut 4`).
/// Pure immutable data; leaf `EmitHead` funnels all derivations through a single
/// `emit_head` seam (`Cut 5`) for Stage 5 Provenance.
priv enum PlanOp {
  ScanFull(
    rel_id~ : Int32,
    pos_idx~ : Int32,
    role~ : WindowRole,
    eq_checks~ : FixedArray[(Int32, Int32)],
    intra_eq~ : FixedArray[(Int32, Int32)],
    binds~ : FixedArray[(Int32, Int32)],
  )
  ProbePk(
    rel_id~ : Int32,
    pos_idx~ : Int32,
    role~ : WindowRole,
    key_regs~ : FixedArray[Int32],
    eq_checks~ : FixedArray[(Int32, Int32)],
    intra_eq~ : FixedArray[(Int32, Int32)],
    binds~ : FixedArray[(Int32, Int32)],
  )
  ProbeIndex(
    rel_id~ : Int32,
    pos_idx~ : Int32,
    role~ : WindowRole,
    idx_id~ : Int32,
    probe_regs~ : FixedArray[Int32],
    eq_checks~ : FixedArray[(Int32, Int32)],
    intra_eq~ : FixedArray[(Int32, Int32)],
    binds~ : FixedArray[(Int32, Int32)],
  )
  NegCheck(
    rel_id~ : Int32,
    mode~ : NegMode,
    eq_checks~ : FixedArray[(Int32, Int32)],
  )
  Filter(CompiledExpr)
  EvalLet(dst_reg~ : Int32, expr~ : CompiledExpr)
  CheckLetEq(dst_reg~ : Int32, expr~ : CompiledExpr)
  Agg(
    cache_slot~ : Int32,
    agg_idx~ : Int32,
    dst_reg~ : Int32,
    rel_id~ : Int32,
    op~ : AggOp,
    col_idx~ : Int32,
    static_ty~ : ColType,
    agg_col_outer_reg~ : Int32,
    group_cols~ : FixedArray[Int32],
    group_regs~ : FixedArray[Int32],
    eq_checks~ : FixedArray[(Int32, Int32)],
    intra_eq~ : FixedArray[(Int32, Int32)],
  )
  EmitHead(
    head_rel_id~ : Int32,
    key_exprs~ : FixedArray[CompiledExpr],
    lat_expr~ : CompiledExpr?,
  )
}

///|
/// One semi-naive evaluation branch (fixed driving atom + O(1) pre-check table list).
priv struct CompiledBranch {
  drive_in_stratum : Bool
  atom_checks : FixedArray[(Int32, WindowRole)]
  ops : FixedArray[PlanOp]
}

///|
/// Static negation pattern metadata captured once per rule for Stage 5 provenance.
priv struct CompiledNegSpec {
  rel_id : Int32
  stratum : Int32
  key_pat_regs : FixedArray[Int32] // -1 for wildcard `_`
  all_keys_bound : Bool
  val_pat_reg : Int32 // -1 for wildcard `_` or non-lat
  is_lat : Bool
}

///|
/// Static aggregate metadata captured once per rule for Stage 5 provenance.
priv struct CompiledAggSpec {
  agg_idx : Int32
  op : AggOp
  rel_id : Int32
  dst_reg : Int32
  group_regs : FixedArray[Int32]
}

///|
/// Compiled rule ready for zero-allocation execution across rounds.
priv struct CompiledRule {
  rule_id : Int32
  rule_name : String
  head_rel_id : Int32
  pos_count : Int32
  pos_rel_ids : FixedArray[Int32]
  agg_count : Int32
  neg_specs : FixedArray[CompiledNegSpec]
  agg_specs : FixedArray[CompiledAggSpec]
  var_count : Int32
  const_vals : FixedArray[ValId]
  branches : FixedArray[CompiledBranch]
  head_key_types : FixedArray[ColType]
  head_lat_kind : LatticeKind?
}

///|
/// Compiled program artifact linking `CheckedProgram` to `IndexRegistry` and rules.
priv struct CompiledProgram {
  checked : CheckedProgram
  index_reg : IndexRegistry
  rules : Array[CompiledRule]
  stratum_agg_slots : Array[Int32]
}

///|
fn plan_expr_can_error(expr : Expr) -> Bool {
  match expr {
    LitInt(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_)
    | Var(_) => false
    LitFloat(d, _) => !d.is_finite()
    LitSet(xs, _) => {
      for x in xs {
        if plan_expr_can_error(x) {
          return true
        }
      }
      false
    }
    Unary(Not, inner, _) => !plan_expr_is_guaranteed_bool(inner)
    Unary(Neg, _, _) => true
    Binary(Eq | Ne, l, r, _) => plan_expr_can_error(l) || plan_expr_can_error(r)
    Binary(And | Or, l, r, _) =>
      !(plan_expr_is_guaranteed_bool(l) && plan_expr_is_guaranteed_bool(r))
    Binary(_, _, _, _) => true
    Call(name, args, _) =>
      match name {
        "iv_empty" | "iv_top" if args.length() == 0 => false
        "is_top" | "flat" | "flat_unwrap" if args.length() == 1 =>
          plan_expr_can_error(args[0])
        _ => true
      }
  }
}

///|
fn plan_expr_is_guaranteed_bool(expr : Expr) -> Bool {
  match expr {
    LitBool(_) => true
    Binary(Eq | Ne, l, r, _) =>
      !plan_expr_can_error(l) && !plan_expr_can_error(r)
    Call("is_top", args, _) if args.length() == 1 =>
      !plan_expr_can_error(args[0])
    Unary(Not, inner, _) => plan_expr_is_guaranteed_bool(inner)
    Binary(And | Or, l, r, _) =>
      plan_expr_is_guaranteed_bool(l) && plan_expr_is_guaranteed_bool(r)
    _ => false
  }
}

///|
/// True iff evaluating `expr` at runtime performs ZERO `ValTable` pool allocations
/// (all literals are pre-interned into `Const(ValId)` during `load_program` Phase 3).
fn plan_expr_no_alloc(expr : Expr) -> Bool {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_)
    | Var(_) => true
    LitSet(_) => false
    Unary(Not, inner, _) => plan_expr_no_alloc(inner)
    Unary(Neg, _, _) => false
    Binary(Eq | Ne | And | Or, l, r, _) =>
      plan_expr_no_alloc(l) && plan_expr_no_alloc(r)
    Binary(_, _, _, _) => false
    Call(name, args, _) =>
      match name {
        "iv_empty" | "iv_top" if args.length() == 0 => true
        "is_top" | "flat" | "flat_unwrap" if args.length() == 1 =>
          plan_expr_no_alloc(args[0])
        _ => false
      }
  }
}

///|
fn plan_expr_is_guaranteed_bool_noalloc(expr : Expr) -> Bool {
  plan_expr_is_guaranteed_bool(expr) && plan_expr_no_alloc(expr)
}

///|
fn plan_expr_is_infallible_noalloc(expr : Expr) -> Bool {
  !plan_expr_can_error(expr) && plan_expr_no_alloc(expr)
}

///|
fn plan_item_can_error(item : BodyItem) -> Bool {
  match item {
    NegAtom(_) => false
    Filter(e) => !plan_expr_is_guaranteed_bool(e)
    LetBind(expr~, ..) => plan_expr_can_error(expr)
    AggBind(op~, ..) => op != Count
    PosAtom(_) => false
  }
}

///|
fn plan_all_expr_vars_bound(expr : Expr, bound : Map[String, Bool]) -> Bool {
  let vs : Array[(String, Span)] = []
  collect_expr_vars(expr, vs)
  for p in vs {
    if !bound.contains(p.0) {
      return false
    }
  }
  true
}

///|
fn plan_all_atom_vars_bound(atom : AtomPat, bound : Map[String, Bool]) -> Bool {
  for kp in atom.keys {
    if kp is Var(v, _) && !bound.contains(v) {
      return false
    }
  }
  match atom.lat_val {
    Some(Var(v, _)) => bound.contains(v)
    _ => true
  }
}

///|
fn plan_item_is_ready(
  item : BodyItem,
  bound : Map[String, Bool],
  pending_bind_targets : Map[String, Bool],
) -> Bool {
  match item {
    NegAtom(a, _) => plan_all_atom_vars_bound(a, bound)
    Filter(e) | LetBind(expr=e, ..) => plan_all_expr_vars_bound(e, bound)
    AggBind(target~, atom~, ..) => {
      for kp in atom.keys {
        if kp is Var(v, _) &&
          v != target &&
          pending_bind_targets.contains(v) &&
          !bound.contains(v) {
          return false
        }
      }
      match atom.lat_val {
        Some(Var(v, _)) if v != target &&
          pending_bind_targets.contains(v) &&
          !bound.contains(v) => false
        _ => true
      }
    }
    PosAtom(_) => true
  }
}

///|
fn intern_pattern_literal(
  pat : Pattern,
  vt : ValTable,
) -> ValId? raise DatalogError {
  match pat {
    LitInt(i, _) => Some(vt.intern_int(i))
    LitFloat(d, _) => Some(vt.intern_float(d))
    LitBool(b, _) => Some(ValTable::intern_bool(b))
    LitStr(s, _) => Some(vt.intern_str(s))
    LitTop(_) => Some(val_top)
    LitIntervalEmpty(_) => Some(val_interval_empty)
    Wildcard(_) | Var(_, _) => None
  }
}

///|
fn compile_expr(
  expr : Expr,
  var_to_reg : Map[String, Int32],
  vt : ValTable,
) -> CompiledExpr raise DatalogError {
  match expr {
    LitInt(i, _) => Const(vt.intern_int(i))
    LitFloat(d, _) => Const(vt.intern_float(d))
    LitBool(b, _) => Const(ValTable::intern_bool(b))
    LitStr(s, _) => Const(vt.intern_str(s))
    LitTop(_) => Const(val_top)
    LitIntervalEmpty(_) => Const(val_interval_empty)
    Var(v, _) => Reg(var_to_reg[v])
    LitSet(xs, _) => {
      let arr = FixedArray::make(xs.length(), CompiledExpr::Const(val_bottom))
      for i = 0; i < xs.length(); i = i + 1 {
        arr.unsafe_set(i, compile_expr(xs[i], var_to_reg, vt))
      }
      SetLit(arr)
    }
    Unary(op, inner, _) => Unary(op, compile_expr(inner, var_to_reg, vt))
    Binary(op, l, r, _) =>
      Binary(
        op,
        compile_expr(l, var_to_reg, vt),
        compile_expr(r, var_to_reg, vt),
      )
    Call(name, args, _) => {
      let arr = FixedArray::make(args.length(), CompiledExpr::Const(val_bottom))
      for i = 0; i < args.length(); i = i + 1 {
        arr.unsafe_set(i, compile_expr(args[i], var_to_reg, vt))
      }
      Call(name, arr)
    }
  }
}

///|
fn array_to_fixed_pairs(
  xs : Array[(Int32, Int32)],
) -> FixedArray[(Int32, Int32)] {
  let out = FixedArray::make(xs.length(), (0, 0))
  for i = 0; i < xs.length(); i = i + 1 {
    out.unsafe_set(i, xs[i])
  }
  out
}

///|
fn array_to_fixed_i32(xs : Array[Int32]) -> FixedArray[Int32] {
  let out = FixedArray::make(xs.length(), 0)
  for i = 0; i < xs.length(); i = i + 1 {
    out.unsafe_set(i, xs[i])
  }
  out
}

///|
/// Greedy static score for choosing the next `PosAtom` in a join order.
/// Strict preference: full-PK point lookup (`ProbePk`) > connected partial bound
/// (`ProbeIndex` / EDB / literal selectivity) > disconnected scan (never Cartesian
/// when any connected atom exists).
fn score_pos_atom(
  atom : AtomPat,
  sch : RelSchema,
  bound : Map[String, Bool],
  atom_stratum : Int32,
  rule_stratum : Int32,
) -> Int32 {
  let klen = sch.key_cols.length()
  let mut bound_keys = 0
  let mut lit_keys = 0
  let mut has_shared_var = false
  for ci = 0; ci < klen; ci = ci + 1 {
    match atom.keys[ci] {
      Wildcard(_) => ()
      Var(v, _) =>
        if bound.contains(v) {
          bound_keys += 1
          has_shared_var = true
        }
      _ => {
        bound_keys += 1
        lit_keys += 1
      }
    }
  }
  let mut val_bound = false
  if atom.lat_val is Some(pat) {
    match pat {
      Wildcard(_) => ()
      Var(v, _) =>
        if bound.contains(v) {
          val_bound = true
          has_shared_var = true
        }
      _ => val_bound = true
    }
  }
  let is_lat = sch.lattice is Some(_)
  // Full primary-key lookup (`ProbePk`, fanout <= 1 for `lat` / `rel`)
  if bound_keys == klen {
    return if is_lat { 10_000 } else { 9_000 }
  }
  let connected = has_shared_var || bound_keys > 0 || val_bound
  let mut score = if connected { 1_000 } else { 0 }
  if klen > 0 {
    score += bound_keys * 500 / klen
  }
  score += lit_keys * 80
  if val_bound && atom_stratum < rule_stratum {
    score += 120
  }
  if atom_stratum < rule_stratum {
    score += 40
  }
  score
}

///|
/// Compiles a `CheckedProgram` into flat `FixedArray[PlanOp]` branches and
/// deduplicated `IndexRegistry`, interning all rule literals during Phase 3.
fn compile_program(
  checked : CheckedProgram,
  vt : ValTable,
) -> CompiledProgram raise DatalogError {
  let n_rels = checked.schemas.length()
  let n_strata = checked.strata_rels.length()
  let index_reg = new_index_registry(n_rels)
  let stratum_agg_slots = Array::make(n_strata, 0)
  let compiled_rules : Array[CompiledRule] = Array(
    capacity=checked.rules.length(),
  )

  for r_idx = 0; r_idx < checked.rules.length(); r_idx = r_idx + 1 {
    let rule = checked.rules[r_idx]
    let head_id = checked.name_to_id[rule.head.rel]
    let head_sch = checked.schemas[head_id]
    let rule_stratum = checked.rel_stratum[head_id]

    // Collect positive atoms vs non-positive items preserving original indices
    let pos_atoms : Array[AtomPat] = []
    let pos_schemas : Array[RelSchema] = []
    let rest_items : Array[(Int32, BodyItem)] = []
    let pos_vars : Map[String, Bool] = Map([])
    let var_to_reg : Map[String, Int32] = Map([])
    let mut next_var_reg = 0

    let alloc_var = fn(name : String) -> Int32 {
      match var_to_reg.get(name) {
        Some(r) => r
        None => {
          let r = next_var_reg
          var_to_reg[name] = r
          next_var_reg += 1
          r
        }
      }
    }

    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        PosAtom(atom) => {
          let sid = checked.name_to_id[atom.rel]
          pos_atoms.push(atom)
          pos_schemas.push(checked.schemas[sid])
          for kp in atom.keys {
            if kp is Var(v, _) {
              pos_vars[v] = true
              ignore(alloc_var(v))
            }
          }
          if atom.lat_val is Some(Var(v, _)) {
            pos_vars[v] = true
            ignore(alloc_var(v))
          }
        }
        item => {
          match item {
            LetBind(target~, ..) | AggBind(target~, ..) =>
              ignore(alloc_var(target))
            _ => ()
          }
          rest_items.push((b_idx, item))
        }
      }
    }

    let var_count = next_var_reg
    let const_list : Array[ValId] = []
    let const_map : Map[UInt32, Int32] = Map([])
    let alloc_const = fn(vid : ValId) -> Int32 {
      match const_map.get(vid.0) {
        Some(r) => r
        None => {
          let r = var_count + const_list.length()
          const_list.push(vid)
          const_map[vid.0] = r
          r
        }
      }
    }

    // Pre-allocate exclusive LazyGroupCache slot per `AggBind` in this rule
    let agg_cache_slots : Map[Int32, (Int32, Int32)] = Map([]) // body_idx -> (cache_slot, local_agg_idx)
    let mut local_agg_count = 0
    for pair in rest_items {
      let (b_idx, item) = pair
      if item is AggBind(_) {
        let slot = stratum_agg_slots[rule_stratum]
        stratum_agg_slots[rule_stratum] = slot + 1
        agg_cache_slots[b_idx] = (slot, local_agg_count)
        local_agg_count += 1
      }
    }

    let pending_bind_targets : Map[String, Bool] = Map([])
    for pair in rest_items {
      match pair.1 {
        LetBind(target~, ..) =>
          if !pos_vars.contains(target) {
            pending_bind_targets[target] = true
          }
        AggBind(target~, ..) => pending_bind_targets[target] = true
        _ => ()
      }
    }

    // Pre-compile head expressions
    let head_key_exprs = FixedArray::make(
      rule.head.keys.length(),
      CompiledExpr::Const(val_bottom),
    )
    for ci = 0; ci < rule.head.keys.length(); ci = ci + 1 {
      head_key_exprs.unsafe_set(
        ci,
        compile_expr(rule.head.keys[ci], var_to_reg, vt),
      )
    }
    let head_lat_expr : CompiledExpr? = match rule.head.lat_val {
      Some(ve) => Some(compile_expr(ve, var_to_reg, vt))
      None => None
    }
    let head_key_types = FixedArray::make(head_sch.key_cols.length(), Any)
    for ci = 0; ci < head_sch.key_cols.length(); ci = ci + 1 {
      head_key_types.unsafe_set(ci, head_sch.key_cols[ci].1)
    }
    let head_lat_kind : LatticeKind? = match head_sch.lattice {
      Some((_, lk)) => Some(lk)
      None => None
    }

    // Build static provenance metadata once per rule (shared across all branches)
    let pos_rel_ids = FixedArray::makei(pos_schemas.length(), i => {
      pos_schemas[i].id
    })
    let neg_spec_list : Array[CompiledNegSpec] = []
    let agg_spec_list : Array[CompiledAggSpec] = []
    for pair in rest_items {
      let (b_idx, item) = pair
      match item {
        NegAtom(na, _) => {
          let rid = checked.name_to_id[na.rel]
          let sch = checked.schemas[rid]
          let klen = sch.key_cols.length()
          let key_pat_regs = FixedArray::make(klen, -1)
          let mut all_bound = true
          for c = 0; c < klen; c = c + 1 {
            match na.keys[c] {
              Wildcard(_) => all_bound = false
              Var(v, _) => key_pat_regs.unsafe_set(c, var_to_reg[v])
              pat => {
                let vid = intern_pattern_literal(pat, vt).unwrap()
                key_pat_regs.unsafe_set(c, alloc_const(vid))
              }
            }
          }
          let val_pat_reg = match na.lat_val {
            None | Some(Wildcard(_)) => -1
            Some(Var(v, _)) => var_to_reg[v]
            Some(pat) => {
              let vid = intern_pattern_literal(pat, vt).unwrap()
              alloc_const(vid)
            }
          }
          neg_spec_list.push({
            rel_id: rid,
            stratum: checked.rel_stratum[rid],
            key_pat_regs,
            all_keys_bound: all_bound,
            val_pat_reg,
            is_lat: sch.lattice is Some(_),
          })
        }
        AggBind(target~, op~, atom~, ..) => {
          let rid = checked.name_to_id[atom.rel]
          let sch = checked.schemas[rid]
          let (_, agg_idx) = agg_cache_slots[b_idx]
          let group_by_names = checked.agg_group_by[(r_idx, b_idx)]
          let group_by_set : Map[String, Bool] = Map([])
          for g in group_by_names {
            group_by_set[g] = true
          }
          let gregs : Array[Int32] = []
          let seen_g : Map[String, Bool] = Map([])
          for c = 0; c < sch.key_cols.length(); c = c + 1 {
            if atom.keys[c] is Var(v, _) &&
              group_by_set.contains(v) &&
              !seen_g.contains(v) {
              seen_g[v] = true
              gregs.push(var_to_reg[v])
            }
          }
          if atom.lat_val is Some(Var(v, _)) &&
            group_by_set.contains(v) &&
            !seen_g.contains(v) {
            seen_g[v] = true
            gregs.push(var_to_reg[v])
          }
          agg_spec_list.push({
            agg_idx,
            op,
            rel_id: rid,
            dst_reg: var_to_reg[target],
            group_regs: array_to_fixed_i32(gregs),
          })
        }
        _ => ()
      }
    }
    let neg_specs = FixedArray::makei(neg_spec_list.length(), i => {
      neg_spec_list[i]
    })
    let agg_specs = FixedArray::makei(agg_spec_list.length(), i => {
      agg_spec_list[i]
    })
    let r_src = checked.rule_sources[r_idx]
    let rsp = rule.span
    let rule_name = if rsp.offset >= 0 &&
      rsp.length > 0 &&
      rsp.offset + rsp.length <= r_src.length() {
      let sub = r_src.clamped_view(
        start=rsp.offset,
        end=rsp.offset + rsp.length,
      )
      sub.to_owned()
    } else {
      head_sch.name
    }

    // Helper: compile a single `PosAtom` step given currently bound vars
    let compile_pos_atom_op = fn(
      atom : AtomPat,
      sch : RelSchema,
      pos_idx : Int32,
      role : WindowRole,
      bound : Map[String, Bool],
    ) -> PlanOp raise DatalogError {
      let klen = sch.key_cols.length()
      let total_cols = match sch.lattice {
        None => klen
        Some(_) => klen + 1
      }
      let bound_col_reg : Array[Int32] = Array::make(total_cols, -1)
      let all_eq : Array[(Int32, Int32)] = []
      let intra_eq : Array[(Int32, Int32)] = []
      let binds : Array[(Int32, Int32)] = []
      let new_var_first_col : Map[String, Int32] = Map([])

      let handle_pat = fn(c : Int32, pat : Pattern) -> Unit raise DatalogError {
        match pat {
          Wildcard(_) => ()
          Var(v, _) =>
            if bound.contains(v) {
              let reg = var_to_reg[v]
              bound_col_reg[c] = reg
              all_eq.push((c, reg))
            } else {
              match new_var_first_col.get(v) {
                Some(first_c) => intra_eq.push((first_c, c))
                None => {
                  new_var_first_col[v] = c
                  binds.push((c, var_to_reg[v]))
                }
              }
            }
          _ => {
            let vid = intern_pattern_literal(pat, vt).unwrap()
            let creg = alloc_const(vid)
            bound_col_reg[c] = creg
            all_eq.push((c, creg))
          }
        }
      }

      for c = 0; c < klen; c = c + 1 {
        handle_pat(c, atom.keys[c])
      }
      if atom.lat_val is Some(vp) {
        handle_pat(klen, vp)
      }
      // Mark newly bound variables
      new_var_first_col.each((v, _) => bound[v] = true)

      // Check full primary-key availability (`ProbePk` whenever ALL `0 ..< klen` are bound!)
      let mut all_keys_bound = true
      for c = 0; c < klen; c = c + 1 {
        if bound_col_reg[c] < 0 {
          all_keys_bound = false
          break
        }
      }
      if all_keys_bound {
        let key_regs = FixedArray::make(klen, 0)
        for c = 0; c < klen; c = c + 1 {
          key_regs.unsafe_set(c, bound_col_reg[c])
        }
        let extra_eq : Array[(Int32, Int32)] = []
        for pair in all_eq {
          if pair.0 >= klen {
            extra_eq.push(pair)
          }
        }
        return ProbePk(
          rel_id=sch.id,
          pos_idx~,
          role~,
          key_regs~,
          eq_checks=array_to_fixed_pairs(extra_eq),
          intra_eq=array_to_fixed_pairs(intra_eq),
          binds=array_to_fixed_pairs(binds),
        )
      }

      // Otherwise try secondary `FlatHashIndex` (val col strictly forbidden in same stratum!)
      let atom_stratum = checked.rel_stratum[sch.id]
      let allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)
      let cand_cols : Array[Int32] = []
      for c = 0; c < total_cols; c = c + 1 {
        if bound_col_reg[c] >= 0 {
          cand_cols.push(c)
        }
      }
      let idx_id = index_reg.register(sch, cand_cols, allow_val_col)
      if idx_id >= 0 {
        let spec = index_reg.per_rel[sch.id][idx_id]
        let probe_regs = FixedArray::make(spec.cols.length(), 0)
        for i = 0; i < spec.cols.length(); i = i + 1 {
          probe_regs.unsafe_set(i, bound_col_reg[spec.cols.unsafe_get(i)])
        }
        return ProbeIndex(
          rel_id=sch.id,
          pos_idx~,
          role~,
          idx_id~,
          probe_regs~,
          eq_checks=array_to_fixed_pairs(all_eq),
          intra_eq=array_to_fixed_pairs(intra_eq),
          binds=array_to_fixed_pairs(binds),
        )
      }

      ScanFull(
        rel_id=sch.id,
        pos_idx~,
        role~,
        eq_checks=array_to_fixed_pairs(all_eq),
        intra_eq=array_to_fixed_pairs(intra_eq),
        binds=array_to_fixed_pairs(binds),
      )
    }

    // Helper: compile a `NegAtom` step
    let compile_neg_op = fn(atom : AtomPat) -> PlanOp raise DatalogError {
      let rid = checked.name_to_id[atom.rel]
      let sch = checked.schemas[rid]
      let klen = sch.key_cols.length()
      let total_cols = match sch.lattice {
        None => klen
        Some(_) => klen + 1
      }
      let bound_col_reg : Array[Int32] = Array::make(total_cols, -1)
      let all_eq : Array[(Int32, Int32)] = []

      let handle_neg_pat = fn(
        c : Int32,
        pat : Pattern,
      ) -> Unit raise DatalogError {
        match pat {
          Wildcard(_) => ()
          Var(v, _) => {
            let reg = var_to_reg[v]
            bound_col_reg[c] = reg
            all_eq.push((c, reg))
          }
          _ => {
            let vid = intern_pattern_literal(pat, vt).unwrap()
            let creg = alloc_const(vid)
            bound_col_reg[c] = creg
            all_eq.push((c, creg))
          }
        }
      }
      for c = 0; c < klen; c = c + 1 {
        handle_neg_pat(c, atom.keys[c])
      }
      if atom.lat_val is Some(vp) {
        handle_neg_pat(klen, vp)
      }
      let mut all_keys_bound = true
      for c = 0; c < klen; c = c + 1 {
        if bound_col_reg[c] < 0 {
          all_keys_bound = false
          break
        }
      }
      let mode : NegMode = if all_keys_bound {
        let key_regs = FixedArray::make(klen, 0)
        for c = 0; c < klen; c = c + 1 {
          key_regs.unsafe_set(c, bound_col_reg[c])
        }
        NegPk(key_regs)
      } else {
        let cand_cols : Array[Int32] = []
        for c = 0; c < total_cols; c = c + 1 {
          if bound_col_reg[c] >= 0 {
            cand_cols.push(c)
          }
        }
        // NegAtom always reads strictly lower (frozen) stratum -> val col index legal
        let allow_val = sch.lattice is Some(_)
        let idx_id = index_reg.register(sch, cand_cols, allow_val)
        if idx_id >= 0 {
          let spec = index_reg.per_rel[rid][idx_id]
          let probe_regs = FixedArray::make(spec.cols.length(), 0)
          for i = 0; i < spec.cols.length(); i = i + 1 {
            probe_regs.unsafe_set(i, bound_col_reg[spec.cols.unsafe_get(i)])
          }
          NegIndex(idx_id, probe_regs)
        } else {
          NegScan
        }
      }
      let eq_final = match mode {
        NegPk(_) => {
          let extra : Array[(Int32, Int32)] = []
          for pair in all_eq {
            if pair.0 >= klen {
              extra.push(pair)
            }
          }
          extra
        }
        _ => all_eq
      }
      NegCheck(rel_id=rid, mode~, eq_checks=array_to_fixed_pairs(eq_final))
    }

    // Helper: compile an `AggBind` step
    let compile_agg_op = fn(
      b_idx : Int32,
      target : String,
      op : AggOp,
      col : String?,
      atom : AtomPat,
    ) -> PlanOp raise DatalogError {
      let rid = checked.name_to_id[atom.rel]
      let sch = checked.schemas[rid]
      let klen = sch.key_cols.length()
      let group_by_names = checked.agg_group_by[(r_idx, b_idx)]
      let group_by_set : Map[String, Bool] = Map([])
      for g in group_by_names {
        group_by_set[g] = true
      }
      let static_ty = checked.agg_col_types[(r_idx, b_idx)]
      let (cache_slot, agg_idx) = agg_cache_slots[b_idx]

      let group_cols : Array[Int32] = []
      let group_regs : Array[Int32] = []
      let eq_checks : Array[(Int32, Int32)] = []
      let intra_eq : Array[(Int32, Int32)] = []
      let seen_var_col : Map[String, Int32] = Map([])
      let mut col_idx = -1
      let mut agg_col_outer_reg = -1

      let handle_agg_pat = fn(
        c : Int32,
        pat : Pattern,
      ) -> Unit raise DatalogError {
        match pat {
          Wildcard(_) => ()
          Var(v, _) => {
            if col == Some(v) && col_idx < 0 {
              col_idx = c
              if group_by_set.contains(v) {
                agg_col_outer_reg = var_to_reg[v]
              }
            }
            match seen_var_col.get(v) {
              Some(first_c) => intra_eq.push((first_c, c))
              None => {
                seen_var_col[v] = c
                if group_by_set.contains(v) {
                  group_cols.push(c)
                  group_regs.push(var_to_reg[v])
                }
              }
            }
          }
          _ => {
            let vid = intern_pattern_literal(pat, vt).unwrap()
            eq_checks.push((c, alloc_const(vid)))
          }
        }
      }
      for c = 0; c < klen; c = c + 1 {
        handle_agg_pat(c, atom.keys[c])
      }
      if atom.lat_val is Some(vp) {
        handle_agg_pat(klen, vp)
      }
      Agg(
        cache_slot~,
        agg_idx~,
        dst_reg=var_to_reg[target],
        rel_id=rid,
        op~,
        col_idx~,
        static_ty~,
        agg_col_outer_reg~,
        group_cols=array_to_fixed_i32(group_cols),
        group_regs=array_to_fixed_i32(group_regs),
        eq_checks=array_to_fixed_pairs(eq_checks),
        intra_eq=array_to_fixed_pairs(intra_eq),
      )
    }

    // Build branches: 1 branch for 0-PosAtom rule, or `pos_atoms.length()` branches (one per driving atom)
    let n_pos = pos_atoms.length()
    let branch_count = if n_pos == 0 { 1 } else { n_pos }
    let branches : Array[CompiledBranch] = Array(capacity=branch_count)

    for br = 0; br < branch_count; br = br + 1 {
      let ops : Array[PlanOp] = []
      let bound : Map[String, Bool] = Map([])
      let rest_done = Array::make(rest_items.length(), false)
      let atom_checks_arr : Array[(Int32, WindowRole)] = []

      // Safe pushdown helper: ONLY pushes statically error-free & zero-alloc items
      let drain_safe_pushdowns = fn() -> Unit raise DatalogError {
        let mut progress = true
        while progress {
          progress = false
          for ri = 0; ri < rest_items.length(); ri = ri + 1 {
            if rest_done[ri] {
              continue
            }
            match rest_items[ri].1 {
              NegAtom(na, _) =>
                if plan_all_atom_vars_bound(na, bound) {
                  rest_done[ri] = true
                  ops.push(compile_neg_op(na))
                  progress = true
                }
              Filter(fe) =>
                if plan_expr_is_guaranteed_bool_noalloc(fe) &&
                  plan_all_expr_vars_bound(fe, bound) {
                  rest_done[ri] = true
                  ops.push(Filter(compile_expr(fe, var_to_reg, vt)))
                  progress = true
                }
              LetBind(target~, expr~, ..) =>
                if bound.contains(target) &&
                  plan_expr_is_infallible_noalloc(expr) &&
                  plan_all_expr_vars_bound(expr, bound) {
                  rest_done[ri] = true
                  ops.push(
                    CheckLetEq(
                      dst_reg=var_to_reg[target],
                      expr=compile_expr(expr, var_to_reg, vt),
                    ),
                  )
                  progress = true
                }
              _ => ()
            }
          }
        }
      }

      if n_pos > 0 {
        // Assign fixed `WindowRole` by canonical AST index BEFORE join reordering!
        let roles = Array::makei(n_pos, i => {
          if i < br {
            Old
          } else if i == br {
            Delta
          } else {
            Total
          }
        })
        for i = 0; i < n_pos; i = i + 1 {
          atom_checks_arr.push((pos_schemas[i].id, roles[i]))
        }
        // Step 1: Driving atom `br` ALWAYS goes first
        let pos_done = Array::make(n_pos, false)
        pos_done[br] = true
        ops.push(
          compile_pos_atom_op(pos_atoms[br], pos_schemas[br], br, Delta, bound),
        )
        drain_safe_pushdowns()

        // Step 2: Greedy static Delta-First ordering for remaining `PosAtom`s
        for _step = 1; _step < n_pos; _step = _step + 1 {
          let mut best_i = -1
          let mut best_score = -1
          for i = 0; i < n_pos; i = i + 1 {
            if pos_done[i] {
              continue
            }
            let sc = score_pos_atom(
              pos_atoms[i],
              pos_schemas[i],
              bound,
              checked.rel_stratum[pos_schemas[i].id],
              rule_stratum,
            )
            if sc > best_score {
              best_score = sc
              best_i = i
            }
          }
          pos_done[best_i] = true
          ops.push(
            compile_pos_atom_op(
              pos_atoms[best_i],
              pos_schemas[best_i],
              best_i,
              roles[best_i],
              bound,
            ),
          )
          drain_safe_pushdowns()
        }
      }

      // Step 3: Post-PosAtom exact two-tier fixpoint scheduler (matches `RefOracle` 100%)
      let mut remaining = 0
      for ri = 0; ri < rest_items.length(); ri = ri + 1 {
        if !rest_done[ri] {
          remaining += 1
        }
      }
      while remaining > 0 {
        let mut picked = -1
        // Tier 0: first ready infallible item
        for ri = 0; ri < rest_items.length(); ri = ri + 1 {
          if !rest_done[ri] &&
            !plan_item_can_error(rest_items[ri].1) &&
            plan_item_is_ready(rest_items[ri].1, bound, pending_bind_targets) {
            picked = ri
            break
          }
        }
        // Tier 1: first ready remaining item in source order
        if picked < 0 {
          for ri = 0; ri < rest_items.length(); ri = ri + 1 {
            if !rest_done[ri] &&
              plan_item_is_ready(rest_items[ri].1, bound, pending_bind_targets) {
              picked = ri
              break
            }
          }
        }
        if picked < 0 {
          abort(
            "internal invariant violated: unresolvable body item after check_program",
          )
        }
        rest_done[picked] = true
        remaining -= 1
        let (b_idx, item) = rest_items[picked]
        match item {
          NegAtom(na, _) => ops.push(compile_neg_op(na))
          Filter(fe) => ops.push(Filter(compile_expr(fe, var_to_reg, vt)))
          LetBind(target~, expr~, ..) => {
            let ce = compile_expr(expr, var_to_reg, vt)
            let dst = var_to_reg[target]
            if bound.contains(target) {
              ops.push(CheckLetEq(dst_reg=dst, expr=ce))
            } else {
              bound[target] = true
              ops.push(EvalLet(dst_reg=dst, expr=ce))
            }
          }
          AggBind(target~, op~, col~, atom~, ..) => {
            ops.push(compile_agg_op(b_idx, target, op, col, atom))
            bound[target] = true
          }
          PosAtom(_) => ()
        }
      }

      // Step 4: Leaf `EmitHead`
      ops.push(
        EmitHead(
          head_rel_id=head_id,
          key_exprs=head_key_exprs,
          lat_expr=head_lat_expr,
        ),
      )

      let ops_fixed = FixedArray::make(
        ops.length(),
        EmitHead(
          head_rel_id=head_id,
          key_exprs=head_key_exprs,
          lat_expr=head_lat_expr,
        ),
      )
      for oi = 0; oi < ops.length(); oi = oi + 1 {
        ops_fixed.unsafe_set(oi, ops[oi])
      }
      let checks_fixed = FixedArray::make(atom_checks_arr.length(), (0, Total))
      for ci = 0; ci < atom_checks_arr.length(); ci = ci + 1 {
        checks_fixed.unsafe_set(ci, atom_checks_arr[ci])
      }
      let drive_in_stratum = if n_pos > 0 {
        checked.rel_stratum[pos_schemas[br].id] == rule_stratum
      } else {
        false
      }
      branches.push({
        drive_in_stratum,
        atom_checks: checks_fixed,
        ops: ops_fixed,
      })
    }

    let const_vals = FixedArray::make(const_list.length(), val_bottom)
    for ci = 0; ci < const_list.length(); ci = ci + 1 {
      const_vals.unsafe_set(ci, const_list[ci])
    }
    let branches_fixed = FixedArray::make(branches.length(), branches[0])
    for bi = 0; bi < branches.length(); bi = bi + 1 {
      branches_fixed.unsafe_set(bi, branches[bi])
    }
    compiled_rules.push({
      rule_id: r_idx,
      rule_name,
      head_rel_id: head_id,
      pos_count: n_pos,
      pos_rel_ids,
      agg_count: local_agg_count,
      neg_specs,
      agg_specs,
      var_count,
      const_vals,
      branches: branches_fixed,
      head_key_types,
      head_lat_kind,
    })
  }

  { checked, index_reg, rules: compiled_rules, stratum_agg_slots, }
}
