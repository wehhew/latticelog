// 【文件说明】查询计划编译器：把检查过的规则编译成线性 `PlanOp` 指令流。
// - 半朴素求值：每条规则按“正原子”拆成多个分支，每个分支用 `EpochWindow`
//   半开区间 (lo_excl, hi_incl] 限定只扫描本轮新增数据，避免重复推导。
// - 角色（Old / Delta / Total）必须在贪心连接重排之前绑定，这是不重复推导的关键。
// - v0.2.0 优化器：`DedupCut`（扇出前去重）、`ProbeIntersectMin`（双路求交选短桶）
//   以及分页 Zone Map 跳页，均需满足健全性前提才会启用。

///|
/// Role of a positive body atom relative to the driving `Delta` atom in a
/// semi-naive rule branch (bound BEFORE greedy join reordering).
priv enum WindowRole {
  Old
  Delta
  Total
}

///|
fn WindowRole::to_tag(self : WindowRole) -> Int32 {
  match self {
    Old => 0
    Delta => 1
    Total => 2
  }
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
fn BranchWindows::for_role_tag(
  self : BranchWindows,
  tag : Int32,
) -> EpochWindow {
  if tag == 0 {
    self.old_win
  } else if tag == 1 {
    self.delta_win
  } else {
    self.total_win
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
  Builtin0(BuiltinOp)
  Builtin1(BuiltinOp, CompiledExpr)
  Builtin2(BuiltinOp, CompiledExpr, CompiledExpr)
  Builtin3(BuiltinOp, CompiledExpr, CompiledExpr, CompiledExpr)
  CallCustom(String, FixedArray[CompiledExpr])
}

///|
/// Access strategy for stratified `NegAtom` checks on frozen lower strata.
priv enum NegMode {
  NegPk(FixedArray[Int32])
  NegIndex(Int32, FixedArray[Int32])
  NegScan
}

///|
/// One side of a symmetric 2-way `ProbeIntersectMin` join (outer `ProbeIndex` + inner `ProbePk`).
priv struct IntersectSide {
  rel_id : Int32
  pos_idx : Int32
  role : WindowRole
  idx_id : Int32
  probe_regs : FixedArray[Int32]
  eq_outer : FixedArray[Int32]
  intra_outer : FixedArray[Int32]
  binds_outer : FixedArray[Int32]
  key_regs_inner : FixedArray[Int32]
  eq_inner : FixedArray[Int32]
  intra_inner : FixedArray[Int32]
  binds_inner : FixedArray[Int32]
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
    eq_checks~ : FixedArray[Int32],
    intra_eq~ : FixedArray[Int32],
    binds~ : FixedArray[Int32],
    zone_preds~ : FixedArray[ZonePred],
  )
  ProbePk(
    rel_id~ : Int32,
    pos_idx~ : Int32,
    role~ : WindowRole,
    key_regs~ : FixedArray[Int32],
    eq_checks~ : FixedArray[Int32],
    intra_eq~ : FixedArray[Int32],
    binds~ : FixedArray[Int32],
  )
  ProbeIndex(
    rel_id~ : Int32,
    pos_idx~ : Int32,
    role~ : WindowRole,
    idx_id~ : Int32,
    probe_regs~ : FixedArray[Int32],
    eq_checks~ : FixedArray[Int32],
    intra_eq~ : FixedArray[Int32],
    binds~ : FixedArray[Int32],
  )
  ProbeIntersectMin(side_a~ : IntersectSide, side_b~ : IntersectSide)
  DedupCut(
    slot~ : Int32,
    live_regs~ : FixedArray[Int32],
    precheck_rel_id~ : Int32,
    precheck_idx_id~ : Int32,
    precheck_regs~ : FixedArray[Int32],
  )
  NegCheck(rel_id~ : Int32, mode~ : NegMode, eq_checks~ : FixedArray[Int32])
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
    eq_checks~ : FixedArray[Int32],
    intra_eq~ : FixedArray[Int32],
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
  /// Flat interleaved `[rel_id_0, role_tag_0, ...]` pre-check list.
  atom_checks : FixedArray[Int32]
  dedup_slot_widths : FixedArray[Int32]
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
  rules : FixedArray[CompiledRule]
  stratum_agg_slots : Array[Int32]
}

///|
fn CompiledExpr::for_each_const(
  self : CompiledExpr,
  f : (ValId) -> Unit,
) -> Unit {
  match self {
    Const(v) => f(v)
    Reg(_) | Builtin0(_) => ()
    Unary(_, e) | Builtin1(_, e) => e.for_each_const(f)
    Binary(_, l, r) | Builtin2(_, l, r) => {
      l.for_each_const(f)
      r.for_each_const(f)
    }
    Builtin3(_, a, b, c) => {
      a.for_each_const(f)
      b.for_each_const(f)
      c.for_each_const(f)
    }
    SetLit(xs) | CallCustom(_, xs) =>
      for i = 0; i < xs.length(); i = i + 1 {
        xs.unsafe_get(i).for_each_const(f)
      }
  }
}

///|
fn CompiledExpr::remap_valids(
  self : CompiledExpr,
  remap : (ValId) -> ValId,
) -> CompiledExpr {
  match self {
    Const(v) => Const(remap(v))
    Reg(_) | Builtin0(_) => self
    Unary(op, e) => Unary(op, e.remap_valids(remap))
    Binary(op, l, r) => Binary(op, l.remap_valids(remap), r.remap_valids(remap))
    Builtin1(op, a) => Builtin1(op, a.remap_valids(remap))
    Builtin2(op, a, b) =>
      Builtin2(op, a.remap_valids(remap), b.remap_valids(remap))
    Builtin3(op, a, b, c) =>
      Builtin3(
        op,
        a.remap_valids(remap),
        b.remap_valids(remap),
        c.remap_valids(remap),
      )
    SetLit(xs) =>
      SetLit(
        FixedArray::makei(xs.length(), i => xs.unsafe_get(i).remap_valids(remap)),
      )
    CallCustom(name, xs) =>
      CallCustom(
        name,
        FixedArray::makei(xs.length(), i => xs.unsafe_get(i).remap_valids(remap)),
      )
  }
}

///|
fn PlanOp::for_each_const(self : PlanOp, f : (ValId) -> Unit) -> Unit {
  match self {
    Filter(e) | EvalLet(expr=e, ..) | CheckLetEq(expr=e, ..) =>
      e.for_each_const(f)
    EmitHead(key_exprs~, lat_expr~, ..) => {
      for i = 0; i < key_exprs.length(); i = i + 1 {
        key_exprs.unsafe_get(i).for_each_const(f)
      }
      if lat_expr is Some(le) {
        le.for_each_const(f)
      }
    }
    _ => ()
  }
}

///|
fn PlanOp::remap_valids(self : PlanOp, remap : (ValId) -> ValId) -> PlanOp {
  match self {
    Filter(e) => Filter(e.remap_valids(remap))
    EvalLet(dst_reg~, expr~) =>
      EvalLet(dst_reg~, expr=expr.remap_valids(remap))
    CheckLetEq(dst_reg~, expr~) =>
      CheckLetEq(dst_reg~, expr=expr.remap_valids(remap))
    EmitHead(head_rel_id~, key_exprs~, lat_expr~) =>
      EmitHead(
        head_rel_id~,
        key_exprs=FixedArray::makei(key_exprs.length(), i => {
          key_exprs.unsafe_get(i).remap_valids(remap)
        }),
        lat_expr=match lat_expr {
          Some(le) => Some(le.remap_valids(remap))
          None => None
        },
      )
    _ => self
  }
}

///|
fn CompiledProgram::for_each_const(
  self : CompiledProgram,
  f : (ValId) -> Unit,
) -> Unit {
  for ri = 0; ri < self.rules.length(); ri = ri + 1 {
    let r = self.rules.unsafe_get(ri)
    for ci = 0; ci < r.const_vals.length(); ci = ci + 1 {
      f(r.const_vals.unsafe_get(ci))
    }
    for bi = 0; bi < r.branches.length(); bi = bi + 1 {
      let ops = r.branches.unsafe_get(bi).ops
      for oi = 0; oi < ops.length(); oi = oi + 1 {
        ops.unsafe_get(oi).for_each_const(f)
      }
    }
  }
}

///|
/// Deep-clones `self.rules` with remapped `const_vals` and `CompiledExpr::Const`
/// so sibling `Engine::fork()` instances sharing the prior `CompiledProgram` suffer zero aliasing.
fn CompiledProgram::remap_valids(
  self : CompiledProgram,
  remap : (ValId) -> ValId,
) -> CompiledProgram {
  let new_rules = FixedArray::makei(self.rules.length(), ri => {
    let r = self.rules.unsafe_get(ri)
    let new_consts = FixedArray::makei(r.const_vals.length(), ci => {
      remap(r.const_vals.unsafe_get(ci))
    })
    let new_branches = FixedArray::makei(r.branches.length(), bi => {
      let br = r.branches.unsafe_get(bi)
      let new_ops = FixedArray::makei(br.ops.length(), oi => {
        br.ops.unsafe_get(oi).remap_valids(remap)
      })
      { ..br, ops: new_ops }
    })
    { ..r, const_vals: new_consts, branches: new_branches }
  })
  { ..self, rules: new_rules }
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
    LitSet(_, _) => true
    Unary(Not, inner, _) => !plan_expr_is_guaranteed_bool(inner)
    Unary(Neg, _, _) => true
    Binary(Eq | Ne, l, r, _) => plan_expr_can_error(l) || plan_expr_can_error(r)
    Binary(And | Or, l, r, _) =>
      !(plan_expr_is_guaranteed_bool(l) && plan_expr_is_guaranteed_bool(r))
    Binary(_, _, _, _) => true
    Call(name, args, _) =>
      match lookup_builtin_op(name) {
        Some(IvEmpty | IvTop) if args.length() == 0 => false
        Some(IsTop | Flat | FlatUnwrap) if args.length() == 1 =>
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
    Call(name, args, _) if args.length() == 1 &&
      lookup_builtin_op(name) == Some(IsTop) => !plan_expr_can_error(args[0])
    Unary(Not, inner, _) => plan_expr_is_guaranteed_bool(inner)
    Binary(And | Or, l, r, _) =>
      plan_expr_is_guaranteed_bool(l) && plan_expr_is_guaranteed_bool(r)
    _ => false
  }
}

///|
/// True iff evaluating `expr` at runtime performs ZERO `ValTable` pool allocations
/// (all literals are pre-interned into `Const(ValId)` during `load_program` Phase 3).
/// Strictly excludes `flat_unwrap`, `iv_lo`, `iv_hi`, `parse_int`, and all allocating ops.
fn plan_expr_no_alloc_typed(expr : Expr) -> Bool {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_)
    | Var(_) => true
    LitSet(_) => false
    Unary(Not, inner, _) => plan_expr_no_alloc_typed(inner)
    Unary(Neg, _, _) => false
    Binary(op, l, r, _) =>
      match op {
        Eq | Ne | Lt | Le | Gt | Ge | And | Or | In | NotIn =>
          plan_expr_no_alloc_typed(l) && plan_expr_no_alloc_typed(r)
        _ => false
      }
    Call(name, args, _) =>
      match lookup_builtin_op(name) {
        Some(op) =>
          match op {
            IvEmpty | IvTop => args.length() == 0
            IsTop | Flat | IvIsEmpty | IvNotEmpty | IvIsBounded =>
              args.length() == 1 && plan_expr_no_alloc_typed(args[0])
            IsSubset
            | IvLoLe
            | IvHiGe
            | IvContains
            | StrContains
            | StrStartsWith
            | StrEndsWith =>
              args.length() == 2 &&
              plan_expr_no_alloc_typed(args[0]) &&
              plan_expr_no_alloc_typed(args[1])
            _ => false
          }
        None => false
      }
  }
}

///|
fn plan_item_can_error(item : BodyItem) -> Bool {
  match item {
    NegAtom(_) => false
    Filter(e) => !plan_expr_is_guaranteed_bool(e)
    LetBind(expr~, ..) => plan_expr_can_error(expr)
    AggBind(op~, ..) => op != Count && op != CountDistinct
    PosAtom(_) => false
  }
}

///|
fn plan_has_earlier_fallible(
  rest_items : Array[BodyItem],
  rest_done : Array[Bool],
  ri : Int32,
) -> Bool {
  for rj = 0; rj < ri; rj = rj + 1 {
    if !rest_done[rj] && plan_item_can_error(rest_items[rj]) {
      return true
    }
  }
  false
}

///|
fn plan_var_used_in_pending_pos(
  pos_atoms : Array[AtomPat],
  pos_done : Array[Bool],
  target : String,
) -> Bool {
  for i = 0; i < pos_atoms.length(); i = i + 1 {
    if pos_done[i] {
      continue
    }
    let a = pos_atoms[i]
    for kp in a.keys {
      if kp is Var(v, _) && v == target {
        return true
      }
    }
    if a.lat_val is Some(Var(v, _)) && v == target {
      return true
    }
  }
  false
}

///|
fn plan_all_expr_vars_bound(expr : Expr, bound : Map[String, Int32]) -> Bool {
  match expr {
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => true
    Var(name, _) => bound.contains(name)
    Unary(_, inner, _) => plan_all_expr_vars_bound(inner, bound)
    Binary(_, l, r, _) =>
      plan_all_expr_vars_bound(l, bound) && plan_all_expr_vars_bound(r, bound)
    LitSet(elems, _) | Call(_, elems, _) => {
      for e in elems {
        if !plan_all_expr_vars_bound(e, bound) {
          return false
        }
      }
      true
    }
  }
}

///|
fn plan_all_atom_vars_bound(atom : AtomPat, bound : Map[String, Int32]) -> Bool {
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
  bound : Map[String, Int32],
  pending_bind_targets : Map[String, Int32],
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
    Call(name, args, _) =>
      match lookup_builtin_op(name) {
        Some(op) if args.length() == 0 && builtin_op_arity(op) == 0 =>
          Builtin0(op)
        Some(op) if args.length() == 1 && builtin_op_arity(op) == 1 =>
          Builtin1(op, compile_expr(args[0], var_to_reg, vt))
        Some(op) if args.length() == 2 && builtin_op_arity(op) == 2 =>
          Builtin2(
            op,
            compile_expr(args[0], var_to_reg, vt),
            compile_expr(args[1], var_to_reg, vt),
          )
        Some(op) if args.length() == 3 && builtin_op_arity(op) == 3 =>
          Builtin3(
            op,
            compile_expr(args[0], var_to_reg, vt),
            compile_expr(args[1], var_to_reg, vt),
            compile_expr(args[2], var_to_reg, vt),
          )
        _ => {
          let arr = FixedArray::make(
            args.length(),
            CompiledExpr::Const(val_bottom),
          )
          for i = 0; i < args.length(); i = i + 1 {
            arr.unsafe_set(i, compile_expr(args[i], var_to_reg, vt))
          }
          CallCustom(name, arr)
        }
      }
  }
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
fn array_to_fixed_zpreds(xs : Array[ZonePred]) -> FixedArray[ZonePred] {
  if xs.length() == 0 {
    return []
  }
  FixedArray::makei(xs.length(), i => xs[i])
}

///|
fn val_id_expr_type(vid : ValId) -> ExprType {
  if vid == val_top {
    TopLit
  } else if vid == val_interval_empty || vid.tag() == TAG_INTERVAL {
    Scalar(Interval)
  } else if vid == val_true || vid == val_false {
    Scalar(Bool)
  } else {
    let t = vid.tag()
    if t == TAG_INLINE_INT || t == TAG_BIG_INT {
      Scalar(Int)
    } else if t == TAG_FLOAT {
      Scalar(Float)
    } else if t == TAG_STR {
      Scalar(Str)
    } else if t == TAG_SET {
      Scalar(Set)
    } else {
      Scalar(Any)
    }
  }
}

///|
fn schema_col_expr_type(sch : RelSchema, col : Int32) -> ExprType {
  let klen = sch.key_cols.length()
  if col < klen {
    Scalar(sch.key_cols[col].1)
  } else {
    match sch.lattice {
      Some((_, lk)) => lattice_expr_type(lk)
      None => Scalar(Any)
    }
  }
}

///|
fn narrow_proven_type(cur : ExprType, col_et : ExprType) -> ExprType {
  match (cur, col_et) {
    (Scalar(Any), _) => col_et
    (_, Scalar(Any)) => cur
    (Scalar(_), _) => cur
    (_, Scalar(_)) => col_et
    (Flat(Any), Flat(_)) => col_et
    _ => cur
  }
}

///|
fn compiled_expr_type(
  ce : CompiledExpr,
  reg_types : Array[ExprType],
  const_vals : Array[ValId],
  var_count : Int32,
) -> ExprType {
  match ce {
    Const(vid) => val_id_expr_type(vid)
    Reg(r) =>
      if r >= 0 && r < var_count {
        reg_types[r]
      } else if r >= var_count && r - var_count < const_vals.length() {
        val_id_expr_type(const_vals[r - var_count])
      } else {
        Scalar(Any)
      }
    SetLit(_) => Scalar(Set)
    Unary(Not, _) => Scalar(Bool)
    Unary(Neg, inner) =>
      compiled_expr_type(inner, reg_types, const_vals, var_count)
    Binary(Eq | Ne | Lt | Le | Gt | Ge | And | Or | In | NotIn, _, _) =>
      Scalar(Bool)
    Binary(Mod, _, _) => Scalar(Int)
    Binary(_, l, _) => compiled_expr_type(l, reg_types, const_vals, var_count)
    Builtin0(op) =>
      match builtin_op_fixed_ret(op) {
        Some(c) => Scalar(c)
        None => Scalar(Any)
      }
    Builtin1(op, a0) =>
      match builtin_op_fixed_ret(op) {
        Some(c) => Scalar(c)
        None =>
          match op {
            Flat =>
              match compiled_expr_type(a0, reg_types, const_vals, var_count) {
                Scalar(c) | Flat(c) => Flat(c)
                TopLit => Flat(Any)
                Custom(n) => Custom(n)
              }
            FlatUnwrap =>
              match compiled_expr_type(a0, reg_types, const_vals, var_count) {
                Flat(c) => Scalar(c)
                other => other
              }
            Abs => compiled_expr_type(a0, reg_types, const_vals, var_count)
            _ => Scalar(Any)
          }
      }
    Builtin2(op, a0, a1) =>
      match builtin_op_fixed_ret(op) {
        Some(c) => Scalar(c)
        None =>
          match op {
            MinVal | MaxVal =>
              match
                (
                  compiled_expr_type(a0, reg_types, const_vals, var_count),
                  compiled_expr_type(a1, reg_types, const_vals, var_count),
                ) {
                (Scalar(Int), Scalar(Int)) => Scalar(Int)
                (Scalar(Float), Scalar(Float)) => Scalar(Float)
                _ => Scalar(Any)
              }
            _ => Scalar(Any)
          }
      }
    Builtin3(op, _, _, _) =>
      match builtin_op_fixed_ret(op) {
        Some(c) => Scalar(c)
        None => Scalar(Any)
      }
    CallCustom(_, _) => Scalar(Any)
  }
}

///|
fn compiled_expr_can_error(
  ce : CompiledExpr,
  reg_types : Array[ExprType],
  const_vals : Array[ValId],
  var_count : Int32,
) -> Bool {
  match ce {
    Const(_) | Reg(_) => false
    SetLit(_) => true
    Unary(Not, inner) =>
      !compiled_expr_is_guaranteed_bool(inner, reg_types, const_vals, var_count)
    Unary(Neg, _) => true
    Binary(op, l, r) =>
      match op {
        Eq | Ne =>
          compiled_expr_can_error(l, reg_types, const_vals, var_count) ||
          compiled_expr_can_error(r, reg_types, const_vals, var_count)
        And | Or =>
          !(compiled_expr_is_guaranteed_bool(
            l, reg_types, const_vals, var_count,
          ) &&
          compiled_expr_is_guaranteed_bool(r, reg_types, const_vals, var_count))
        Lt | Le | Gt | Ge => {
          if compiled_expr_can_error(l, reg_types, const_vals, var_count) ||
            compiled_expr_can_error(r, reg_types, const_vals, var_count) {
            return true
          }
          match
            (
              compiled_expr_type(l, reg_types, const_vals, var_count),
              compiled_expr_type(r, reg_types, const_vals, var_count),
            ) {
            (Scalar(Int), Scalar(Int))
            | (Scalar(Float), Scalar(Float))
            | (Scalar(Str), Scalar(Str)) => false
            _ => true
          }
        }
        In | NotIn =>
          compiled_expr_can_error(l, reg_types, const_vals, var_count) ||
          compiled_expr_can_error(r, reg_types, const_vals, var_count) ||
          compiled_expr_type(r, reg_types, const_vals, var_count) != Scalar(Set)
        _ => true
      }
    Builtin0(IvEmpty | IvTop) => false
    Builtin0(_) => true
    Builtin1(op, a0) =>
      match op {
        IsTop | Flat =>
          compiled_expr_can_error(a0, reg_types, const_vals, var_count)
        IvIsEmpty | IvNotEmpty | IvIsBounded =>
          compiled_expr_can_error(a0, reg_types, const_vals, var_count) ||
          compiled_expr_type(a0, reg_types, const_vals, var_count) !=
          Scalar(Interval)
        _ => true
      }
    Builtin2(op, a0, a1) =>
      match op {
        IvLoLe | IvHiGe | IvContains =>
          compiled_expr_can_error(a0, reg_types, const_vals, var_count) ||
          compiled_expr_can_error(a1, reg_types, const_vals, var_count) ||
          compiled_expr_type(a0, reg_types, const_vals, var_count) !=
          Scalar(Interval) ||
          compiled_expr_type(a1, reg_types, const_vals, var_count) !=
          Scalar(Int)
        IsSubset =>
          compiled_expr_can_error(a0, reg_types, const_vals, var_count) ||
          compiled_expr_can_error(a1, reg_types, const_vals, var_count) ||
          compiled_expr_type(a0, reg_types, const_vals, var_count) !=
          Scalar(Set) ||
          compiled_expr_type(a1, reg_types, const_vals, var_count) !=
          Scalar(Set)
        StrContains | StrStartsWith | StrEndsWith =>
          compiled_expr_can_error(a0, reg_types, const_vals, var_count) ||
          compiled_expr_can_error(a1, reg_types, const_vals, var_count) ||
          compiled_expr_type(a0, reg_types, const_vals, var_count) !=
          Scalar(Str) ||
          compiled_expr_type(a1, reg_types, const_vals, var_count) !=
          Scalar(Str)
        _ => true
      }
    Builtin3(_, _, _, _) | CallCustom(_, _) => true
  }
}

///|
fn compiled_expr_is_guaranteed_bool(
  ce : CompiledExpr,
  reg_types : Array[ExprType],
  const_vals : Array[ValId],
  var_count : Int32,
) -> Bool {
  match ce {
    Const(vid) => vid == val_true || vid == val_false
    Reg(_) =>
      compiled_expr_type(ce, reg_types, const_vals, var_count) == Scalar(Bool)
    Unary(Not, inner) =>
      compiled_expr_is_guaranteed_bool(inner, reg_types, const_vals, var_count)
    Binary(And | Or, l, r) =>
      compiled_expr_is_guaranteed_bool(l, reg_types, const_vals, var_count) &&
      compiled_expr_is_guaranteed_bool(r, reg_types, const_vals, var_count)
    Binary(Eq | Ne | Lt | Le | Gt | Ge | In | NotIn, _, _) =>
      !compiled_expr_can_error(ce, reg_types, const_vals, var_count)
    Builtin1(IsTop | IvIsEmpty | IvNotEmpty | IvIsBounded, _)
    | Builtin2(
      IsSubset
      | IvLoLe
      | IvHiGe
      | IvContains
      | StrContains
      | StrStartsWith
      | StrEndsWith,
      _,
      _,
    ) => !compiled_expr_can_error(ce, reg_types, const_vals, var_count)
    _ => false
  }
}

///|
fn head_col_type_guaranteed(expected : ColType, actual : ExprType) -> Bool {
  if expected == Any {
    true
  } else {
    actual == Scalar(expected)
  }
}

///|
fn head_lat_type_guaranteed(kind : LatticeKind, actual : ExprType) -> Bool {
  match kind {
    MinInt | MaxInt => actual == Scalar(Int)
    MinFloat | MaxFloat => actual == Scalar(Float)
    BoolOr | BoolAnd => actual == Scalar(Bool)
    SetUnion => actual == Scalar(Set)
    Interval => actual == Scalar(Interval)
    Flat(Any) =>
      match actual {
        Custom(_) => false
        _ => true
      }
    Flat(inner) =>
      actual == TopLit || actual == Flat(inner) || actual == Scalar(inner)
    Custom(_) => false
  }
}

///|
fn collect_compiled_expr_regs(
  ce : CompiledExpr,
  var_count : Int32,
  out : Array[Bool],
) -> Unit {
  match ce {
    Const(_) | Builtin0(_) => ()
    Reg(r) => if r >= 0 && r < var_count { out[r] = true }
    SetLit(xs) =>
      for i = 0; i < xs.length(); i = i + 1 {
        collect_compiled_expr_regs(xs.unsafe_get(i), var_count, out)
      }
    Unary(_, inner) | Builtin1(_, inner) =>
      collect_compiled_expr_regs(inner, var_count, out)
    Binary(_, l, r) | Builtin2(_, l, r) => {
      collect_compiled_expr_regs(l, var_count, out)
      collect_compiled_expr_regs(r, var_count, out)
    }
    Builtin3(_, a0, a1, a2) => {
      collect_compiled_expr_regs(a0, var_count, out)
      collect_compiled_expr_regs(a1, var_count, out)
      collect_compiled_expr_regs(a2, var_count, out)
    }
    CallCustom(_, args) =>
      for i = 0; i < args.length(); i = i + 1 {
        collect_compiled_expr_regs(args.unsafe_get(i), var_count, out)
      }
  }
}

///|
/// Pure read-only access classifier used by Step 2 before `ProbeIntersectMin` pairing.
/// Returns `(is_probe_index, newly_bound_var_names)` without mutating `bound` or `index_reg`.
fn classify_pos_atom_access(
  atom : AtomPat,
  sch : RelSchema,
  bound : Map[String, Int32],
  atom_stratum : Int32,
  rule_stratum : Int32,
) -> (Bool, Array[String]) {
  let klen = sch.key_cols.length()
  let new_vars : Array[String] = []
  let seen_new : Map[String, Int32] = Map([])
  let mut bound_keys = 0
  for c = 0; c < klen; c = c + 1 {
    match atom.keys[c] {
      Wildcard(_) => ()
      Var(v, _) =>
        if bound.contains(v) {
          bound_keys += 1
        } else if !seen_new.contains(v) {
          seen_new[v] = 1
          new_vars.push(v)
        }
      _ => bound_keys += 1
    }
  }
  let mut val_bound = false
  if atom.lat_val is Some(vp) {
    match vp {
      Wildcard(_) => ()
      Var(v, _) =>
        if bound.contains(v) {
          val_bound = true
        } else if !seen_new.contains(v) {
          seen_new[v] = 1
          new_vars.push(v)
        }
      _ => val_bound = true
    }
  }
  if klen == 0 || bound_keys == klen {
    return (false, new_vars)
  }
  let allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)
  let is_probe_idx = bound_keys > 0 || (val_bound && allow_val_col)
  (is_probe_idx, new_vars)
}

///|
fn atom_all_keys_bound_with(
  atom : AtomPat,
  sch : RelSchema,
  bound : Map[String, Int32],
  extra : Array[String],
) -> Bool {
  let klen = sch.key_cols.length()
  for c = 0; c < klen; c = c + 1 {
    match atom.keys[c] {
      Wildcard(_) => return false
      Var(v, _) =>
        if !bound.contains(v) {
          let mut found = false
          for ev in extra {
            if ev == v {
              found = true
              break
            }
          }
          if !found {
            return false
          }
        }
      _ => ()
    }
  }
  true
}

///|
fn count_shared_strings(a : Array[String], b : Array[String]) -> Int32 {
  let mut cnt = 0
  for x in a {
    for y in b {
      if x == y {
        cnt += 1
        break
      }
    }
  }
  cnt
}

///|
fn flip_zone_op(op : ZoneOp) -> ZoneOp {
  match op {
    ZLt => ZGt
    ZLe => ZGe
    ZGt => ZLt
    ZGe => ZLe
  }
}

///|
fn binop_to_zone_op(op : BinOp) -> ZoneOp? {
  match op {
    Lt => Some(ZLt)
    Le => Some(ZLe)
    Gt => Some(ZGt)
    Ge => Some(ZGe)
    _ => None
  }
}

///|
fn advance_proven_types(
  op : PlanOp,
  schemas : Array[RelSchema],
  reg_types : Array[ExprType],
  const_vals : Array[ValId],
  var_count : Int32,
) -> Unit {
  let apply_pairs = fn(sch : RelSchema, pairs : FixedArray[Int32]) {
    for i = 0; i < pairs.length(); i = i + 2 {
      let col = pairs.unsafe_get(i)
      let reg = pairs.unsafe_get(i + 1)
      if reg >= 0 && reg < var_count {
        reg_types[reg] = narrow_proven_type(
          reg_types[reg],
          schema_col_expr_type(sch, col),
        )
      }
    }
  }
  let apply_keys = fn(sch : RelSchema, key_regs : FixedArray[Int32]) {
    for c = 0; c < key_regs.length(); c = c + 1 {
      let reg = key_regs.unsafe_get(c)
      if reg >= 0 && reg < var_count {
        reg_types[reg] = narrow_proven_type(
          reg_types[reg],
          schema_col_expr_type(sch, c),
        )
      }
    }
  }
  match op {
    ScanFull(rel_id~, eq_checks~, binds~, ..) => {
      let sch = schemas[rel_id]
      apply_pairs(sch, eq_checks)
      apply_pairs(sch, binds)
    }
    ProbePk(rel_id~, key_regs~, eq_checks~, binds~, ..) => {
      let sch = schemas[rel_id]
      apply_keys(sch, key_regs)
      apply_pairs(sch, eq_checks)
      apply_pairs(sch, binds)
    }
    ProbeIndex(rel_id~, eq_checks~, binds~, ..) => {
      let sch = schemas[rel_id]
      apply_pairs(sch, eq_checks)
      apply_pairs(sch, binds)
    }
    ProbeIntersectMin(side_a~, side_b~) => {
      let sch_a = schemas[side_a.rel_id]
      let sch_b = schemas[side_b.rel_id]
      apply_pairs(sch_a, side_a.eq_outer)
      apply_pairs(sch_a, side_a.binds_outer)
      apply_keys(sch_b, side_b.key_regs_inner)
      apply_pairs(sch_b, side_b.eq_inner)
      apply_pairs(sch_b, side_b.binds_inner)
    }
    EvalLet(dst_reg~, expr~) =>
      if dst_reg >= 0 && dst_reg < var_count {
        reg_types[dst_reg] = narrow_proven_type(
          reg_types[dst_reg],
          compiled_expr_type(expr, reg_types, const_vals, var_count),
        )
      }
    Agg(dst_reg~, static_ty~, ..) =>
      if dst_reg >= 0 && dst_reg < var_count {
        reg_types[dst_reg] = narrow_proven_type(
          reg_types[dst_reg],
          Scalar(static_ty),
        )
      }
    CheckLetEq(_) | Filter(_) | NegCheck(_) | DedupCut(_) | EmitHead(_) => ()
  }
}

///|
fn op_defs_and_uses(
  op : PlanOp,
  var_count : Int32,
  defs : Array[Bool],
  uses : Array[Bool],
) -> Unit {
  let mark = fn(arr : Array[Bool], r : Int32) {
    if r >= 0 && r < var_count {
      arr[r] = true
    }
  }
  let mark_regs = fn(arr : Array[Bool], regs : FixedArray[Int32]) {
    for i = 0; i < regs.length(); i = i + 1 {
      mark(arr, regs.unsafe_get(i))
    }
  }
  let mark_pair_regs = fn(arr : Array[Bool], pairs : FixedArray[Int32]) {
    for i = 0; i < pairs.length(); i = i + 2 {
      mark(arr, pairs.unsafe_get(i + 1))
    }
  }
  match op {
    ScanFull(eq_checks~, binds~, zone_preds~, ..) => {
      mark_pair_regs(defs, binds)
      mark_pair_regs(uses, eq_checks)
      for i = 0; i < zone_preds.length(); i = i + 1 {
        mark(uses, zone_preds.unsafe_get(i).bound_reg)
      }
    }
    ProbePk(key_regs~, eq_checks~, binds~, ..) => {
      mark_pair_regs(defs, binds)
      mark_regs(uses, key_regs)
      mark_pair_regs(uses, eq_checks)
    }
    ProbeIndex(probe_regs~, eq_checks~, binds~, ..) => {
      mark_pair_regs(defs, binds)
      mark_regs(uses, probe_regs)
      mark_pair_regs(uses, eq_checks)
    }
    ProbeIntersectMin(side_a~, side_b~) => {
      mark_pair_regs(defs, side_a.binds_outer)
      mark_pair_regs(defs, side_b.binds_inner)
      mark_regs(uses, side_a.probe_regs)
      mark_regs(uses, side_b.probe_regs)
      mark_regs(uses, side_a.key_regs_inner)
      mark_regs(uses, side_b.key_regs_inner)
      mark_pair_regs(uses, side_a.eq_outer)
      mark_pair_regs(uses, side_b.eq_outer)
      mark_pair_regs(uses, side_a.eq_inner)
      mark_pair_regs(uses, side_b.eq_inner)
    }
    DedupCut(live_regs~, precheck_regs~, ..) => {
      mark_regs(uses, live_regs)
      mark_regs(uses, precheck_regs)
    }
    NegCheck(mode~, eq_checks~, ..) => {
      match mode {
        NegPk(kregs) => mark_regs(uses, kregs)
        NegIndex(_, pregs) => mark_regs(uses, pregs)
        NegScan => ()
      }
      mark_pair_regs(uses, eq_checks)
    }
    Filter(ce) => collect_compiled_expr_regs(ce, var_count, uses)
    EvalLet(dst_reg~, expr~) => {
      mark(defs, dst_reg)
      collect_compiled_expr_regs(expr, var_count, uses)
    }
    CheckLetEq(dst_reg~, expr~) => {
      mark(uses, dst_reg)
      collect_compiled_expr_regs(expr, var_count, uses)
    }
    Agg(dst_reg~, agg_col_outer_reg~, group_regs~, eq_checks~, ..) => {
      mark(defs, dst_reg)
      mark(uses, agg_col_outer_reg)
      mark_regs(uses, group_regs)
      mark_pair_regs(uses, eq_checks)
    }
    EmitHead(key_exprs~, lat_expr~, ..) => {
      for i = 0; i < key_exprs.length(); i = i + 1 {
        collect_compiled_expr_regs(key_exprs.unsafe_get(i), var_count, uses)
      }
      if lat_expr is Some(le) {
        collect_compiled_expr_regs(le, var_count, uses)
      }
    }
  }
}

///|
/// Greedy static score for choosing the next `PosAtom` in a join order.
/// Strict preference: full-PK point lookup (`ProbePk`) > connected partial bound
/// (`ProbeIndex` / EDB / literal selectivity) > disconnected scan (never Cartesian
/// when any connected atom exists).
fn score_pos_atom(
  atom : AtomPat,
  sch : RelSchema,
  bound : Map[String, Int32],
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
/// Post-pass extracting Min/Max `ZonePred`s for each `ScanFull`, halting at the
/// first potentially data-erroring op so runtime errors are never suppressed.
fn attach_zone_preds(
  ops : Array[PlanOp],
  schemas : Array[RelSchema],
  var_count : Int32,
  const_list : Array[ValId],
  alloc_const : (ValId) -> Int32,
) -> Unit {
  let bound_before = Array::make(var_count, false)
  let proven_before : Array[ExprType] = Array::make(var_count, Scalar(Any))
  let tmp_defs = Array::make(var_count, false)
  let tmp_uses = Array::make(var_count, false)
  for scan_idx = 0; scan_idx < ops.length(); scan_idx = scan_idx + 1 {
    if ops[scan_idx]
      is ScanFull(rel_id~, pos_idx~, role~, eq_checks~, intra_eq~, binds~, ..) {
      let sch = schemas[rel_id]
      let scan_var_col = Array::make(var_count * 2, -1)
      let mut scan_var_cnt = 0
      for bi = 0; bi < binds.length(); bi = bi + 2 {
        let col = binds.unsafe_get(bi)
        let reg = binds.unsafe_get(bi + 1)
        let zk = schema_col_zone_kind(sch, col)
        if zk > 0 && reg >= 0 && reg < var_count {
          scan_var_col[reg * 2] = col
          scan_var_col[reg * 2 + 1] = zk
          scan_var_cnt += 1
        }
      }
      if scan_var_cnt > 0 {
        let zpreds : Array[ZonePred] = []
        let fwd_types = proven_before.copy()
        advance_proven_types(
          ops[scan_idx],
          schemas,
          fwd_types,
          const_list,
          var_count,
        )
        let resolve_bound_reg = fn(
          e : CompiledExpr,
          target_zk : Int32,
        ) -> Int32 {
          match e {
            Const(vid) => {
              let t = vid.tag()
              if (target_zk == 1 && (t == TAG_INLINE_INT || t == TAG_BIG_INT)) ||
                (target_zk == 2 && t == TAG_FLOAT) {
                alloc_const(vid)
              } else {
                -1
              }
            }
            Reg(r) =>
              if r >= 0 && r < var_count {
                if !bound_before[r] {
                  -1
                } else if (target_zk == 1 && proven_before[r] == Scalar(Int)) ||
                  (target_zk == 2 && proven_before[r] == Scalar(Float)) {
                  r
                } else {
                  -1
                }
              } else if r >= var_count && r - var_count < const_list.length() {
                let t = const_list[r - var_count].tag()
                if (target_zk == 1 && (t == TAG_INLINE_INT || t == TAG_BIG_INT)) ||
                  (target_zk == 2 && t == TAG_FLOAT) {
                  r
                } else {
                  -1
                }
              } else {
                -1
              }
            _ => -1
          }
        }
        let try_push_zone = fn(
          var_expr : CompiledExpr,
          bound_expr : CompiledExpr,
          op : ZoneOp,
        ) -> Bool {
          if var_expr is Reg(vr) && vr >= 0 && vr < var_count {
            let col = scan_var_col[vr * 2]
            if col >= 0 {
              let breg = resolve_bound_reg(bound_expr, scan_var_col[vr * 2 + 1])
              if breg >= 0 {
                zpreds.push({ col, op, bound_reg: breg, })
              }
              true
            } else {
              false
            }
          } else {
            false
          }
        }
        fn extract_zone_from_expr(e : CompiledExpr) -> Unit {
          match e {
            Binary(And, a, b) => {
              extract_zone_from_expr(a)
              extract_zone_from_expr(b)
            }
            Binary(op, l, r) =>
              if binop_to_zone_op(op) is Some(zop) {
                if !try_push_zone(l, r, zop) {
                  ignore(try_push_zone(r, l, flip_zone_op(zop)))
                }
              }
            _ => ()
          }
        }
        for k = scan_idx + 1; k < ops.length(); k = k + 1 {
          match ops[k] {
            Filter(ce) =>
              if compiled_expr_is_guaranteed_bool(
                  ce, fwd_types, const_list, var_count,
                ) {
                extract_zone_from_expr(ce)
              } else {
                break
              }
            EvalLet(expr~, ..) | CheckLetEq(expr~, ..) =>
              if compiled_expr_can_error(expr, fwd_types, const_list, var_count) {
                break
              }
            Agg(op~, ..) => if op != Count && op != CountDistinct { break }
            EmitHead(_) => break
            _ => ()
          }
          advance_proven_types(
            ops[k],
            schemas,
            fwd_types,
            const_list,
            var_count,
          )
        }
        if zpreds.length() > 0 {
          ops[scan_idx] = ScanFull(
            rel_id~,
            pos_idx~,
            role~,
            eq_checks~,
            intra_eq~,
            binds~,
            zone_preds=array_to_fixed_zpreds(zpreds),
          )
        }
      }
    }
    for r = 0; r < var_count; r = r + 1 {
      tmp_defs[r] = false
      tmp_uses[r] = false
    }
    op_defs_and_uses(ops[scan_idx], var_count, tmp_defs, tmp_uses)
    for r = 0; r < var_count; r = r + 1 {
      if tmp_defs[r] {
        bound_before[r] = true
      }
    }
    advance_proven_types(
      ops[scan_idx],
      schemas,
      proven_before,
      const_list,
      var_count,
    )
  }
}

///|
/// Backward-liveness `DedupCut` insertion enforcing all 3 soundness iron rules
/// and fusing immediate-next `ProbeIndex` semi-join pre-checks.
fn insert_dedup_cuts(
  ops : Array[PlanOp],
  schemas : Array[RelSchema],
  var_count : Int32,
  const_list : Array[ValId],
  head_key_types : FixedArray[ColType],
  head_lat_kind : LatticeKind?,
) -> (Array[PlanOp], Array[Int32]) {
  let dedup_widths : Array[Int32] = []
  if head_lat_kind is Some(Custom(_)) {
    return (ops, dedup_widths)
  }
  let n_ops = ops.length()
  let op_is_safe = fn(op : PlanOp, pt : Array[ExprType]) -> Bool {
    match op {
      Agg(_) => false
      Filter(ce) =>
        compiled_expr_is_guaranteed_bool(ce, pt, const_list, var_count)
      EvalLet(expr~, ..) | CheckLetEq(expr~, ..) =>
        !compiled_expr_can_error(expr, pt, const_list, var_count)
      EmitHead(key_exprs~, lat_expr~, ..) => {
        for ci = 0; ci < key_exprs.length(); ci = ci + 1 {
          let ke = key_exprs.unsafe_get(ci)
          if compiled_expr_can_error(ke, pt, const_list, var_count) {
            return false
          }
          let et = compiled_expr_type(ke, pt, const_list, var_count)
          if !head_col_type_guaranteed(head_key_types.unsafe_get(ci), et) {
            return false
          }
        }
        match (lat_expr, head_lat_kind) {
          (Some(le), Some(lk)) => {
            if compiled_expr_can_error(le, pt, const_list, var_count) {
              return false
            }
            let et = compiled_expr_type(le, pt, const_list, var_count)
            head_lat_type_guaranteed(lk, et)
          }
          _ => true
        }
      }
      _ => true
    }
  }
  let op_safe = Array::make(n_ops, true)
  let cur_types : Array[ExprType] = Array::make(var_count, Scalar(Any))
  let total_cells = n_ops * var_count
  let op_defs = Array::make(total_cells, false)
  let op_uses = Array::make(total_cells, false)
  let tmp_d = Array::make(var_count, false)
  let tmp_u = Array::make(var_count, false)
  for i = 0; i < n_ops; i = i + 1 {
    let op = ops[i]
    op_safe[i] = op_is_safe(op, cur_types)
    advance_proven_types(op, schemas, cur_types, const_list, var_count)
    for r = 0; r < var_count; r = r + 1 {
      tmp_d[r] = false
      tmp_u[r] = false
    }
    op_defs_and_uses(op, var_count, tmp_d, tmp_u)
    let base = i * var_count
    for r = 0; r < var_count; r = r + 1 {
      op_defs[base + r] = tmp_d[r]
      op_uses[base + r] = tmp_u[r]
    }
  }
  let live_after = Array::make(total_cells, false)
  for i = n_ops - 2; i >= 0; i = i - 1 {
    let cur_base = i * var_count
    let next_base = (i + 1) * var_count
    for r = 0; r < var_count; r = r + 1 {
      live_after[cur_base + r] = (
          live_after[next_base + r] || op_uses[next_base + r]
        ) &&
        !op_defs[next_base + r]
    }
  }
  let suffix_safe = Array::make(n_ops, true)
  let suffix_has_work = Array::make(n_ops, false)
  let op_is_work = fn(k : Int32) -> Bool {
    match ops[k] {
      ScanFull(_)
      | ProbePk(_)
      | ProbeIndex(_)
      | ProbeIntersectMin(_)
      | NegCheck(_) => true
      _ => false
    }
  }
  for i = n_ops - 2; i >= 0; i = i - 1 {
    suffix_safe[i] = suffix_safe[i + 1] && op_safe[i + 1]
    suffix_has_work[i] = suffix_has_work[i + 1] || op_is_work(i + 1)
  }
  let out : Array[PlanOp] = Array(capacity=n_ops + 2)
  let active_vars = Array::make(var_count, false)
  let mut saw_join_since_cut = false
  for i = 0; i < n_ops; i = i + 1 {
    out.push(ops[i])
    let base = i * var_count
    for r = 0; r < var_count; r = r + 1 {
      if op_defs[base + r] {
        active_vars[r] = true
      }
    }
    match ops[i] {
      ScanFull(_) | ProbePk(_) | ProbeIndex(_) | ProbeIntersectMin(_) =>
        saw_join_since_cut = true
      _ => ()
    }
    if i + 1 < n_ops &&
      saw_join_since_cut &&
      suffix_safe[i] &&
      suffix_has_work[i] {
      let at_end_of_run = match ops[i + 1] {
        Filter(_) | CheckLetEq(_) | EvalLet(_) => false
        _ =>
          match ops[i] {
            ScanFull(_)
            | ProbePk(_)
            | ProbeIndex(_)
            | ProbeIntersectMin(_)
            | Filter(_)
            | CheckLetEq(_)
            | EvalLet(_) => true
            _ => false
          }
      }
      if at_end_of_run {
        let mut dead_here = 0
        for r = 0; r < var_count; r = r + 1 {
          if active_vars[r] && !live_after[base + r] {
            dead_here += 1
          }
        }
        if dead_here > 0 {
          let live_arr : Array[Int32] = []
          for r = 0; r < var_count; r = r + 1 {
            if live_after[base + r] {
              live_arr.push(r)
            }
          }
          let (pc_rel, pc_idx, pc_regs) : (Int32, Int32, FixedArray[Int32]) = match
            ops[i + 1] {
            ProbeIndex(rel_id=pr, idx_id=pi, probe_regs=pregs, ..) =>
              (pr, pi, pregs)
            _ => (-1, -1, [])
          }
          let slot = dedup_widths.length()
          dedup_widths.push(live_arr.length())
          out.push(
            DedupCut(
              slot~,
              live_regs=array_to_fixed_i32(live_arr),
              precheck_rel_id=pc_rel,
              precheck_idx_id=pc_idx,
              precheck_regs=pc_regs,
            ),
          )
          for r = 0; r < var_count; r = r + 1 {
            active_vars[r] = live_after[base + r]
          }
          saw_join_since_cut = false
        }
      }
    }
  }
  (out, dedup_widths)
}

///|
priv enum KeyProbeMode {
  PkProbe(FixedArray[Int32], Array[Int32])
  IdxProbe(Int32, FixedArray[Int32])
  ScanProbe
}

///|
fn resolve_key_probe_mode(
  index_reg : IndexRegistry,
  sch : RelSchema,
  klen : Int32,
  total_cols : Int32,
  bound_col_reg : Array[Int32],
  all_eq : Array[Int32],
  allow_val_col : Bool,
  track_counts~ : Bool = false,
) -> KeyProbeMode {
  let mut all_keys_bound = true
  for c = 0; c < klen; c = c + 1 {
    if bound_col_reg[c] < 0 {
      all_keys_bound = false
      break
    }
  }
  if all_keys_bound {
    let key_regs = FixedArray::makei(klen, c => bound_col_reg[c])
    let extra_eq : Array[Int32] = []
    for i = 0; i < all_eq.length(); i = i + 2 {
      if all_eq[i] >= klen {
        extra_eq.push(all_eq[i])
        extra_eq.push(all_eq[i + 1])
      }
    }
    return PkProbe(key_regs, extra_eq)
  }
  let cand_cols : Array[Int32] = []
  for c = 0; c < total_cols; c = c + 1 {
    if bound_col_reg[c] >= 0 {
      cand_cols.push(c)
    }
  }
  let idx_id = index_reg.register(sch, cand_cols, allow_val_col, track_counts~)
  if idx_id >= 0 {
    let spec = index_reg.per_rel[sch.id][idx_id]
    let probe_regs = FixedArray::makei(spec.cols.length(), i => {
      bound_col_reg[spec.cols.unsafe_get(i)]
    })
    return IdxProbe(idx_id, probe_regs)
  }
  ScanProbe
}

///|
fn build_group_by_set(group_by_names : Array[String]) -> Map[String, Int32] {
  let set : Map[String, Int32] = Map([])
  for g in group_by_names {
    set[g] = 1
  }
  set
}

///|
fn extract_group_regs(
  atom : AtomPat,
  klen : Int32,
  group_by_names : Array[String],
  var_to_reg : Map[String, Int32],
) -> FixedArray[Int32] {
  let group_by_set = build_group_by_set(group_by_names)
  let gregs : Array[Int32] = []
  let seen_g : Map[String, Int32] = Map([])
  let record = fn(pat : Pattern) {
    if pat is Var(v, _) && group_by_set.contains(v) && !seen_g.contains(v) {
      seen_g[v] = 1
      gregs.push(var_to_reg[v])
    }
  }
  for c = 0; c < klen; c = c + 1 {
    record(atom.keys[c])
  }
  if atom.lat_val is Some(vp) {
    record(vp)
  }
  array_to_fixed_i32(gregs)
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
  let compiled_rules : FixedArray[CompiledRule] = if checked.rules.length() == 0 {
    []
  } else {
    FixedArray::make(checked.rules.length(), {
      rule_id: -1,
      rule_name: "",
      head_rel_id: -1,
      pos_count: 0,
      pos_rel_ids: [],
      agg_count: 0,
      neg_specs: [],
      agg_specs: [],
      var_count: 0,
      const_vals: [],
      branches: [],
      head_key_types: [],
      head_lat_kind: None,
    })
  }

  for r_idx = 0; r_idx < checked.rules.length(); r_idx = r_idx + 1 {
    let rule = checked.rules[r_idx]
    let head_id = checked.name_to_id[rule.head.rel]
    let head_sch = checked.schemas[head_id]
    let rule_stratum = checked.rel_stratum[head_id]

    // Collect positive atoms vs non-positive items preserving original indices
    let pos_atoms : Array[AtomPat] = []
    let pos_schemas : Array[RelSchema] = []
    let rest_bidx : Array[Int32] = []
    let rest_items : Array[BodyItem] = []
    let pos_vars : Map[String, Int32] = Map([])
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
              pos_vars[v] = 1
              ignore(alloc_var(v))
            }
          }
          if atom.lat_val is Some(Var(v, _)) {
            pos_vars[v] = 1
            ignore(alloc_var(v))
          }
        }
        item => {
          match item {
            LetBind(target~, ..) | AggBind(target~, ..) =>
              ignore(alloc_var(target))
            _ => ()
          }
          rest_bidx.push(b_idx)
          rest_items.push(item)
        }
      }
    }

    let var_count = next_var_reg
    let const_list : Array[ValId] = []
    let alloc_const = fn(vid : ValId) -> Int32 {
      for i = 0; i < const_list.length(); i = i + 1 {
        if const_list[i] == vid {
          return var_count + i
        }
      }
      let r = var_count + const_list.length()
      const_list.push(vid)
      r
    }

    // Pre-allocate exclusive LazyGroupCache slot per `AggBind` and count `NegAtom`s in this rule
    let agg_cache_slots = Array::make(rule.body.length() * 2, -1) // body_idx*2 -> cache_slot, +1 -> local_agg_idx
    let mut local_agg_count = 0
    let mut local_neg_count = 0
    for ri = 0; ri < rest_items.length(); ri = ri + 1 {
      match rest_items[ri] {
        AggBind(_) => {
          let b_idx = rest_bidx[ri]
          let slot = stratum_agg_slots[rule_stratum]
          stratum_agg_slots[rule_stratum] = slot + 1
          agg_cache_slots[b_idx * 2] = slot
          agg_cache_slots[b_idx * 2 + 1] = local_agg_count
          local_agg_count += 1
        }
        NegAtom(_) => local_neg_count += 1
        _ => ()
      }
    }

    let pending_bind_targets : Map[String, Int32] = Map([])
    for item in rest_items {
      match item {
        LetBind(target~, ..) =>
          if !pos_vars.contains(target) {
            pending_bind_targets[target] = 1
          }
        AggBind(target~, ..) => pending_bind_targets[target] = 1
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
    let neg_specs : FixedArray[CompiledNegSpec] = if local_neg_count == 0 {
      []
    } else {
      FixedArray::make(local_neg_count, {
        rel_id: -1,
        stratum: 0,
        key_pat_regs: [],
        all_keys_bound: false,
        val_pat_reg: -1,
        is_lat: false,
      })
    }
    let agg_specs : FixedArray[CompiledAggSpec] = if local_agg_count == 0 {
      []
    } else {
      FixedArray::make(local_agg_count, {
        agg_idx: 0,
        op: Count,
        rel_id: -1,
        dst_reg: -1,
        group_regs: [],
      })
    }
    let mut neg_pos = 0
    let mut agg_pos = 0
    for ri = 0; ri < rest_items.length(); ri = ri + 1 {
      let b_idx = rest_bidx[ri]
      match rest_items[ri] {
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
          neg_specs.unsafe_set(neg_pos, {
            rel_id: rid,
            stratum: checked.rel_stratum[rid],
            key_pat_regs,
            all_keys_bound: all_bound,
            val_pat_reg,
            is_lat: sch.lattice is Some(_),
          })
          neg_pos += 1
        }
        AggBind(target~, op~, atom~, ..) => {
          let rid = checked.name_to_id[atom.rel]
          let sch = checked.schemas[rid]
          let agg_idx = agg_cache_slots[b_idx * 2 + 1]
          let (_, group_by_names) = checked.get_agg_meta(r_idx, b_idx)
          agg_specs.unsafe_set(agg_pos, {
            agg_idx,
            op,
            rel_id: rid,
            dst_reg: var_to_reg[target],
            group_regs: extract_group_regs(
              atom,
              sch.key_cols.length(),
              group_by_names,
              var_to_reg,
            ),
          })
          agg_pos += 1
        }
        _ => ()
      }
    }
    let r_src = checked.rule_sources[r_idx]
    let rsp = rule.span
    let rule_name = match rule.name {
      Some(id) => id
      None =>
        if rsp.offset >= 0 &&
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
    }

    // Helper: compile a single `PosAtom` step given currently bound vars
    let compile_pos_atom_op = fn(
      atom : AtomPat,
      sch : RelSchema,
      pos_idx : Int32,
      role : WindowRole,
      bound : Map[String, Int32],
      track_counts : Bool,
    ) -> PlanOp raise DatalogError {
      let klen = sch.key_cols.length()
      let total_cols = match sch.lattice {
        None => klen
        Some(_) => klen + 1
      }
      let bound_col_reg : Array[Int32] = Array::make(total_cols, -1)
      let all_eq : Array[Int32] = []
      let intra_eq : Array[Int32] = []
      let binds : Array[Int32] = []
      let new_var_first_col : Map[String, Int32] = Map([])

      let handle_pat = fn(c : Int32, pat : Pattern) -> Unit raise DatalogError {
        match pat {
          Wildcard(_) => ()
          Var(v, _) =>
            if bound.contains(v) {
              let reg = var_to_reg[v]
              bound_col_reg[c] = reg
              all_eq.push(c)
              all_eq.push(reg)
            } else {
              match new_var_first_col.get(v) {
                Some(first_c) => {
                  intra_eq.push(first_c)
                  intra_eq.push(c)
                }
                None => {
                  new_var_first_col[v] = c
                  binds.push(c)
                  binds.push(var_to_reg[v])
                }
              }
            }
          _ => {
            let vid = intern_pattern_literal(pat, vt).unwrap()
            let creg = alloc_const(vid)
            bound_col_reg[c] = creg
            all_eq.push(c)
            all_eq.push(creg)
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
      new_var_first_col.each((v, _) => bound[v] = 1)

      // Resolve full-PK (`ProbePk`) -> secondary index (`ProbeIndex`) -> `ScanFull`
      // (val col index strictly forbidden in same stratum!)
      let atom_stratum = checked.rel_stratum[sch.id]
      let allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)
      match
        resolve_key_probe_mode(
          index_reg,
          sch,
          klen,
          total_cols,
          bound_col_reg,
          all_eq,
          allow_val_col,
          track_counts~,
        ) {
        PkProbe(key_regs, extra_eq) =>
          ProbePk(
            rel_id=sch.id,
            pos_idx~,
            role~,
            key_regs~,
            eq_checks=array_to_fixed_i32(extra_eq),
            intra_eq=array_to_fixed_i32(intra_eq),
            binds=array_to_fixed_i32(binds),
          )
        IdxProbe(idx_id, probe_regs) =>
          ProbeIndex(
            rel_id=sch.id,
            pos_idx~,
            role~,
            idx_id~,
            probe_regs~,
            eq_checks=array_to_fixed_i32(all_eq),
            intra_eq=array_to_fixed_i32(intra_eq),
            binds=array_to_fixed_i32(binds),
          )
        ScanProbe =>
          ScanFull(
            rel_id=sch.id,
            pos_idx~,
            role~,
            eq_checks=array_to_fixed_i32(all_eq),
            intra_eq=array_to_fixed_i32(intra_eq),
            binds=array_to_fixed_i32(binds),
            zone_preds=[],
          )
      }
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
      let all_eq : Array[Int32] = []

      let handle_neg_pat = fn(
        c : Int32,
        pat : Pattern,
      ) -> Unit raise DatalogError {
        match pat {
          Wildcard(_) => ()
          Var(v, _) => {
            let reg = var_to_reg[v]
            bound_col_reg[c] = reg
            all_eq.push(c)
            all_eq.push(reg)
          }
          _ => {
            let vid = intern_pattern_literal(pat, vt).unwrap()
            let creg = alloc_const(vid)
            bound_col_reg[c] = creg
            all_eq.push(c)
            all_eq.push(creg)
          }
        }
      }
      for c = 0; c < klen; c = c + 1 {
        handle_neg_pat(c, atom.keys[c])
      }
      if atom.lat_val is Some(vp) {
        handle_neg_pat(klen, vp)
      }
      // NegAtom always reads strictly lower (frozen) stratum -> val col index legal
      let (mode, eq_final) : (NegMode, Array[Int32]) = match
        resolve_key_probe_mode(
          index_reg,
          sch,
          klen,
          total_cols,
          bound_col_reg,
          all_eq,
          sch.lattice is Some(_),
        ) {
        PkProbe(key_regs, extra_eq) => (NegPk(key_regs), extra_eq)
        IdxProbe(idx_id, probe_regs) => (NegIndex(idx_id, probe_regs), all_eq)
        ScanProbe => (NegScan, all_eq)
      }
      NegCheck(rel_id=rid, mode~, eq_checks=array_to_fixed_i32(eq_final))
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
      let (static_ty, group_by_names) = checked.get_agg_meta(r_idx, b_idx)
      let group_by_set = build_group_by_set(group_by_names)
      let cache_slot = agg_cache_slots[b_idx * 2]
      let agg_idx = agg_cache_slots[b_idx * 2 + 1]

      let group_cols : Array[Int32] = []
      let group_regs : Array[Int32] = []
      let eq_checks : Array[Int32] = []
      let intra_eq : Array[Int32] = []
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
              Some(first_c) => {
                intra_eq.push(first_c)
                intra_eq.push(c)
              }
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
            eq_checks.push(c)
            eq_checks.push(alloc_const(vid))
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
        eq_checks=array_to_fixed_i32(eq_checks),
        intra_eq=array_to_fixed_i32(intra_eq),
      )
    }

    // Build branches: 1 branch for 0-PosAtom rule, or `pos_atoms.length()` branches (one per driving atom)
    let n_pos = pos_atoms.length()
    let branch_count = if n_pos == 0 { 1 } else { n_pos }
    let branches : FixedArray[CompiledBranch] = FixedArray::make(branch_count, {
      drive_in_stratum: false,
      atom_checks: [],
      dedup_slot_widths: [],
      ops: [],
    })

    for br = 0; br < branch_count; br = br + 1 {
      let ops : Array[PlanOp] = []
      let bound : Map[String, Int32] = Map([])
      let var_types : Array[ExprType] = Array::make(var_count, Scalar(Any))
      let pos_done = Array::make(n_pos, false)
      let rest_done = Array::make(rest_items.length(), false)
      let atom_checks_arr : Array[Int32] = []

      // Safe pushdown helper: ONLY pushes statically proven error-free, non-Skip,
      // zero-alloc items respecting the no-earlier-fallible-item barrier.
      let drain_safe_pushdowns = fn() -> Unit raise DatalogError {
        let mut progress = true
        while progress {
          progress = false
          for ri = 0; ri < rest_items.length(); ri = ri + 1 {
            if rest_done[ri] {
              continue
            }
            match rest_items[ri] {
              NegAtom(na, _) =>
                if plan_all_atom_vars_bound(na, bound) {
                  rest_done[ri] = true
                  ops.push(compile_neg_op(na))
                  progress = true
                }
              Filter(fe) =>
                if !plan_has_earlier_fallible(rest_items, rest_done, ri) &&
                  !expr_can_skip(fe) &&
                  plan_expr_no_alloc_typed(fe) &&
                  plan_all_expr_vars_bound(fe, bound) {
                  let ce = compile_expr(fe, var_to_reg, vt)
                  if compiled_expr_is_guaranteed_bool(
                      ce, var_types, const_list, var_count,
                    ) {
                    rest_done[ri] = true
                    ops.push(Filter(ce))
                    progress = true
                  }
                }
              LetBind(target~, expr~, ..) => {
                let is_bound = bound.contains(target)
                if (
                    is_bound ||
                    plan_var_used_in_pending_pos(pos_atoms, pos_done, target)
                  ) &&
                  !plan_has_earlier_fallible(rest_items, rest_done, ri) &&
                  !expr_can_skip(expr) &&
                  plan_expr_no_alloc_typed(expr) &&
                  plan_all_expr_vars_bound(expr, bound) {
                  let ce = compile_expr(expr, var_to_reg, vt)
                  if !compiled_expr_can_error(
                      ce, var_types, const_list, var_count,
                    ) {
                    rest_done[ri] = true
                    if is_bound {
                      ops.push(CheckLetEq(dst_reg=var_to_reg[target], expr=ce))
                    } else {
                      bound[target] = 1
                      let let_op = PlanOp::EvalLet(
                        dst_reg=var_to_reg[target],
                        expr=ce,
                      )
                      ops.push(let_op)
                      advance_proven_types(
                        let_op,
                        checked.schemas,
                        var_types,
                        const_list,
                        var_count,
                      )
                    }
                    progress = true
                  }
                }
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
          atom_checks_arr.push(pos_schemas[i].id)
          atom_checks_arr.push(roles[i].to_tag())
        }
        // Step 1: Driving atom `br` ALWAYS goes first
        pos_done[br] = true
        let drive_op = compile_pos_atom_op(
          pos_atoms[br],
          pos_schemas[br],
          br,
          Delta,
          bound,
          false,
        )
        ops.push(drive_op)
        advance_proven_types(
          drive_op,
          checked.schemas,
          var_types,
          const_list,
          var_count,
        )
        drain_safe_pushdowns()

        // Step 2: Greedy static Delta-First ordering with 2-way `ProbeIntersectMin` pairing
        let mut rem_pos = n_pos - 1
        while rem_pos > 0 {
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

          // Try symmetric 2-way `ProbeIntersectMin` pairing when no `ProbePk` is available
          let mut partner_j = -1
          if best_score < 9_000 && rem_pos >= 2 {
            let (a_is_idx, a_new_vars) = classify_pos_atom_access(
              pos_atoms[best_i],
              pos_schemas[best_i],
              bound,
              checked.rel_stratum[pos_schemas[best_i].id],
              rule_stratum,
            )
            if a_is_idx && a_new_vars.length() > 0 {
              let mut best_j_score = -1
              for j = 0; j < n_pos; j = j + 1 {
                if pos_done[j] || j == best_i {
                  continue
                }
                let (b_is_idx, b_new_vars) = classify_pos_atom_access(
                  pos_atoms[j],
                  pos_schemas[j],
                  bound,
                  checked.rel_stratum[pos_schemas[j].id],
                  rule_stratum,
                )
                if b_is_idx &&
                  count_shared_strings(a_new_vars, b_new_vars) == 1 &&
                  atom_all_keys_bound_with(
                    pos_atoms[j],
                    pos_schemas[j],
                    bound,
                    a_new_vars,
                  ) &&
                  atom_all_keys_bound_with(
                    pos_atoms[best_i],
                    pos_schemas[best_i],
                    bound,
                    b_new_vars,
                  ) {
                  let sc_j = score_pos_atom(
                    pos_atoms[j],
                    pos_schemas[j],
                    bound,
                    checked.rel_stratum[pos_schemas[j].id],
                    rule_stratum,
                  )
                  if sc_j > best_j_score {
                    best_j_score = sc_j
                    partner_j = j
                  }
                }
              }
            }
          }

          if partner_j >= 0 {
            let a = best_i
            let b = partner_j
            let bound_ab : Map[String, Int32] = Map([])
            bound.each((k, v) => bound_ab[k] = v)
            let op_a1 = compile_pos_atom_op(
              pos_atoms[a],
              pos_schemas[a],
              a,
              roles[a],
              bound_ab,
              true,
            )
            let op_b2 = compile_pos_atom_op(
              pos_atoms[b],
              pos_schemas[b],
              b,
              roles[b],
              bound_ab,
              false,
            )
            let bound_ba : Map[String, Int32] = Map([])
            bound.each((k, v) => bound_ba[k] = v)
            let op_b1 = compile_pos_atom_op(
              pos_atoms[b],
              pos_schemas[b],
              b,
              roles[b],
              bound_ba,
              true,
            )
            let op_a2 = compile_pos_atom_op(
              pos_atoms[a],
              pos_schemas[a],
              a,
              roles[a],
              bound_ba,
              false,
            )
            bound_ab.each((k, v) => bound[k] = v)
            match (op_a1, op_b2, op_b1, op_a2) {
              (
                ProbeIndex(
                  rel_id=rid_a,
                  pos_idx=pidx_a,
                  role=role_a,
                  idx_id=idx_a,
                  probe_regs=pregs_a,
                  eq_checks=eq_a1,
                  intra_eq=intra_a1,
                  binds=binds_a1,
                ),
                ProbePk(
                  key_regs=kregs_b2,
                  eq_checks=eq_b2,
                  intra_eq=intra_b2,
                  binds=binds_b2,
                  ..
                ),
                ProbeIndex(
                  rel_id=rid_b,
                  pos_idx=pidx_b,
                  role=role_b,
                  idx_id=idx_b,
                  probe_regs=pregs_b,
                  eq_checks=eq_b1,
                  intra_eq=intra_b1,
                  binds=binds_b1,
                ),
                ProbePk(
                  key_regs=kregs_a2,
                  eq_checks=eq_a2,
                  intra_eq=intra_a2,
                  binds=binds_a2,
                  ..
                ),
              ) => {
                let side_a : IntersectSide = {
                  rel_id: rid_a,
                  pos_idx: pidx_a,
                  role: role_a,
                  idx_id: idx_a,
                  probe_regs: pregs_a,
                  eq_outer: eq_a1,
                  intra_outer: intra_a1,
                  binds_outer: binds_a1,
                  key_regs_inner: kregs_a2,
                  eq_inner: eq_a2,
                  intra_inner: intra_a2,
                  binds_inner: binds_a2,
                }
                let side_b : IntersectSide = {
                  rel_id: rid_b,
                  pos_idx: pidx_b,
                  role: role_b,
                  idx_id: idx_b,
                  probe_regs: pregs_b,
                  eq_outer: eq_b1,
                  intra_outer: intra_b1,
                  binds_outer: binds_b1,
                  key_regs_inner: kregs_b2,
                  eq_inner: eq_b2,
                  intra_inner: intra_b2,
                  binds_inner: binds_b2,
                }
                let isect_op = PlanOp::ProbeIntersectMin(side_a~, side_b~)
                ops.push(isect_op)
                pos_done[a] = true
                pos_done[b] = true
                rem_pos -= 2
                advance_proven_types(
                  isect_op,
                  checked.schemas,
                  var_types,
                  const_list,
                  var_count,
                )
                drain_safe_pushdowns()
              }
              _ =>
                abort(
                  "internal invariant violated: ProbeIntersectMin pair did not compile to ProbeIndex + ProbePk",
                )
            }
          } else {
            pos_done[best_i] = true
            rem_pos -= 1
            let step_op = compile_pos_atom_op(
              pos_atoms[best_i],
              pos_schemas[best_i],
              best_i,
              roles[best_i],
              bound,
              false,
            )
            ops.push(step_op)
            advance_proven_types(
              step_op,
              checked.schemas,
              var_types,
              const_list,
              var_count,
            )
            drain_safe_pushdowns()
          }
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
            !plan_item_can_error(rest_items[ri]) &&
            plan_item_is_ready(rest_items[ri], bound, pending_bind_targets) {
            picked = ri
            break
          }
        }
        // Tier 1: first ready remaining item in source order
        if picked < 0 {
          for ri = 0; ri < rest_items.length(); ri = ri + 1 {
            if !rest_done[ri] &&
              plan_item_is_ready(rest_items[ri], bound, pending_bind_targets) {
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
        let b_idx = rest_bidx[picked]
        let item = rest_items[picked]
        match item {
          NegAtom(na, _) => ops.push(compile_neg_op(na))
          Filter(fe) => ops.push(Filter(compile_expr(fe, var_to_reg, vt)))
          LetBind(target~, expr~, ..) => {
            let ce = compile_expr(expr, var_to_reg, vt)
            let dst = var_to_reg[target]
            if bound.contains(target) {
              ops.push(CheckLetEq(dst_reg=dst, expr=ce))
            } else {
              bound[target] = 1
              ops.push(EvalLet(dst_reg=dst, expr=ce))
            }
          }
          AggBind(target~, op~, col~, atom~, ..) => {
            ops.push(compile_agg_op(b_idx, target, op, col, atom))
            bound[target] = 1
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

      // Step 5: Post-pass Min/Max ZonePred extraction for `ScanFull`
      if n_pos > 0 {
        attach_zone_preds(
          ops,
          checked.schemas,
          var_count,
          const_list,
          alloc_const,
        )
      }

      // Step 6: Backward liveness + `DedupCut` insertion with semi-join pre-check fusion
      let (final_ops, dedup_widths) = if n_pos >= 1 {
        insert_dedup_cuts(
          ops,
          checked.schemas,
          var_count,
          const_list,
          head_key_types,
          head_lat_kind,
        )
      } else {
        (ops, [])
      }

      let ops_fixed = FixedArray::make(
        final_ops.length(),
        EmitHead(
          head_rel_id=head_id,
          key_exprs=head_key_exprs,
          lat_expr=head_lat_expr,
        ),
      )
      for oi = 0; oi < final_ops.length(); oi = oi + 1 {
        ops_fixed.unsafe_set(oi, final_ops[oi])
      }
      let drive_in_stratum = if n_pos > 0 {
        checked.rel_stratum[pos_schemas[br].id] == rule_stratum
      } else {
        false
      }
      branches.unsafe_set(br, {
        drive_in_stratum,
        atom_checks: array_to_fixed_i32(atom_checks_arr),
        dedup_slot_widths: array_to_fixed_i32(dedup_widths),
        ops: ops_fixed,
      })
    }

    let const_vals = FixedArray::make(const_list.length(), val_bottom)
    for ci = 0; ci < const_list.length(); ci = ci + 1 {
      const_vals.unsafe_set(ci, const_list[ci])
    }
    compiled_rules.unsafe_set(r_idx, {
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
      branches,
      head_key_types,
      head_lat_kind,
    })
  }

  { checked, index_reg, rules: compiled_rules, stratum_agg_slots, }
}
