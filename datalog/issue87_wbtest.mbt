///|
/// Whitebox tests for Issue #87:
/// - Type-aware `ExprType` `Filter` pushdown + `narrow_proven_type` tightening +
///   `!expr_can_skip` + no-earlier-fallible-item barrier + zero premature `ValTable` interning
/// - Provenance-safe `DedupCut` under `enable_provenance: true` with bit-identical `explain()` DAG
/// - L1 infallible zero-alloc `EvalLet` alias pushdown + `insert_dedup_cuts` dual-branch handling
///   + L2 fallible/allocating `EvalLet` rejection

///|
fn issue87_first_op_idx(ops : FixedArray[PlanOp], kind : String) -> Int32 {
  for i = 0; i < ops.length(); i = i + 1 {
    let matched = match (ops[i], kind) {
      (ScanFull(_), "ScanFull")
      | (ProbePk(_), "ProbePk")
      | (ProbeIndex(_), "ProbeIndex")
      | (ProbeIntersectMin(_), "ProbeIntersectMin")
      | (DedupCut(_), "DedupCut")
      | (NegCheck(_), "NegCheck")
      | (Filter(_), "Filter")
      | (EvalLet(_), "EvalLet")
      | (CheckLetEq(_), "CheckLetEq")
      | (Agg(_), "Agg")
      | (EmitHead(_), "EmitHead") => true
      _ => false
    }
    if matched {
      return i
    }
  }
  -1
}

///|
fn issue87_strip_dedup_cuts(eng : Engine) -> Unit {
  let cp = eng.compiled.unwrap()
  for ri = 0; ri < cp.rules.length(); ri = ri + 1 {
    let rule = cp.rules[ri]
    let new_branches = FixedArray::makei(rule.branches.length(), bi => {
      let br = rule.branches[bi]
      let kept : Array[PlanOp] = []
      for oi = 0; oi < br.ops.length(); oi = oi + 1 {
        if !(br.ops[oi] is DedupCut(_)) {
          kept.push(br.ops[oi])
        }
      }
      {
        ops: FixedArray::makei(kept.length(), i => kept[i]),
        drive_in_stratum: br.drive_in_stratum,
        atom_checks: br.atom_checks,
        dedup_slot_widths: [],
      }
    })
    cp.rules[ri] = { ..rule, branches: new_branches }
  }
}

///|
test "issue87: type-aware Filter pushdown pushes Int/Str/Set/Interval filters and narrows Flat<T> safely" {
  // 1. Selective Int filter pushes before ProbeIndex(B)
  let p_int =
    #|rel A(id: Int, s: Int).
    #|rel B(id: Int, y: Int).
    #|rel C(y: Int, z: Int).
    #|rel Out(id: Int, z: Int).
    #|A(1, 50). A(2, 9995).
    #|B(1, 10). B(2, 20).
    #|C(10, 100). C(20, 200).
    #|Out(id, z) :- A(id, s), B(id, y), C(y, z), s >= 9990.
  let e_int = Engine::new()
  e_int.load_program(p_int)
  let ops_int = e_int.compiled.unwrap().rules[0].branches[0].ops
  let f_int = issue87_first_op_idx(ops_int, "Filter")
  let p_int_b = issue87_first_op_idx(ops_int, "ProbeIndex")
  assert_true(f_int >= 0 && p_int_b >= 0 && f_int < p_int_b)
  ignore(e_int.run())
  let o_int = new_ref_oracle()
  o_int.load_program(p_int)
  ignore(o_int.run())
  assert_eq(e_int.query("Out"), o_int.query("Out"))
  assert_eq(e_int.query("Out"), [[Int(2L), Int(200L)]])

  // 2. Selective Str filter (`str_starts_with`) pushes before ProbeIndex(B)
  let p_str =
    #|rel A(id: Int, tag: Str).
    #|rel B(id: Int, y: Int).
    #|rel Out(id: Int, y: Int).
    #|A(1, "norm_1"). A(2, "crit_2").
    #|B(1, 10). B(2, 20).
    #|Out(id, y) :- A(id, tag), B(id, y), str_starts_with(tag, "crit_").
  let e_str = Engine::new()
  e_str.load_program(p_str)
  let ops_str = e_str.compiled.unwrap().rules[0].branches[0].ops
  let f_str = issue87_first_op_idx(ops_str, "Filter")
  let p_str_b = issue87_first_op_idx(ops_str, "ProbeIndex")
  assert_true(f_str >= 0 && p_str_b >= 0 && f_str < p_str_b)
  ignore(e_str.run())
  assert_eq(e_str.query("Out"), [[Int(2L), Int(20L)]])

  // 3. Selective Set membership filter (`tag in ws`) pushes before ProbeIndex(B)
  let p_set =
    #|rel Watch(ws: Set).
    #|rel A(id: Int, tag: Str).
    #|rel B(id: Int, y: Int).
    #|rel Out(id: Int, y: Int).
    #|Watch(set["hot"]).
    #|A(1, "cold"). A(2, "hot").
    #|B(1, 10). B(2, 20).
    #|Out(id, y) :- Watch(ws), A(id, tag), B(id, y), tag in ws.
  let e_set = Engine::new()
  e_set.load_program(p_set)
  let ops_set = e_set.compiled.unwrap().rules[0].branches[0].ops
  let f_set = issue87_first_op_idx(ops_set, "Filter")
  let p_set_b = issue87_first_op_idx(ops_set, "ProbeIndex")
  assert_true(f_set >= 0 && p_set_b >= 0 && f_set < p_set_b)
  ignore(e_set.run())
  assert_eq(e_set.query("Out"), [[Int(2L), Int(20L)]])

  // 4. Interval predicate (`iv_contains`) pushes before ProbeIndex(B)
  let p_iv =
    #|lat R(id: Int; r: Interval).
    #|rel B(id: Int, y: Int).
    #|rel Out(id: Int, y: Int).
    #|R(1; iv(0, 5)). R(2; iv(10, 20)).
    #|B(1, 100). B(2, 200).
    #|Out(id, y) :- R(id; r), B(id, y), iv_contains(r, 15).
  let e_iv = Engine::new()
  e_iv.load_program(p_iv)
  let ops_iv = e_iv.compiled.unwrap().rules[0].branches[0].ops
  let f_iv = issue87_first_op_idx(ops_iv, "Filter")
  let p_iv_b = issue87_first_op_idx(ops_iv, "ProbeIndex")
  assert_true(f_iv >= 0 && p_iv_b >= 0 && f_iv < p_iv_b)
  ignore(e_iv.run())
  assert_eq(e_iv.query("Out"), [[Int(2L), Int(200L)]])

  // 5. narrow_proven_type never downgrades Scalar(Int) to Flat(Int), and narrows Flat(Int) -> Scalar(Int)
  assert_true(narrow_proven_type(Scalar(Int), Flat(Int)) == Scalar(Int))
  assert_true(narrow_proven_type(Flat(Int), Scalar(Int)) == Scalar(Int))
  assert_true(narrow_proven_type(Scalar(Any), Flat(Int)) == Flat(Int))
  assert_true(narrow_proven_type(Flat(Any), Flat(Int)) == Flat(Int))

  let p_nar =
    #|rel Wrap(k: Int, x: Any).
    #|rel A(k: Int, x: Int).
    #|rel B(x: Int, y: Int).
    #|rel Out(x: Int, y: Int).
    #|Wrap(1, 5). Wrap(2, 20). Wrap(3, "str").
    #|A(1, 5). A(2, 20).
    #|B(5, 50). B(20, 200).
    #|Out(x, y) :- Wrap(k, x), A(k, x), B(x, y), x >= 10.
  let e_nar = Engine::new()
  e_nar.load_program(p_nar)
  let ops_nar = e_nar.compiled.unwrap().rules[0].branches[0].ops
  let f_nar = issue87_first_op_idx(ops_nar, "Filter")
  let p_nar_b = issue87_first_op_idx(ops_nar, "ProbeIndex")
  assert_true(f_nar >= 0 && p_nar_b >= 0 && f_nar < p_nar_b)
  ignore(e_nar.run())
  let o_nar = new_ref_oracle()
  o_nar.load_program(p_nar)
  ignore(o_nar.run())
  assert_eq(e_nar.query("Out"), o_nar.query("Out"))
  assert_eq(e_nar.query("Out"), [[Int(20L), Int(200L)]])
}

///|
test "issue87: Filter pushdown negative barriers (fallible item, Flat Top, Any, Skip builtins, zero premature intern)" {
  // (a) No-earlier-fallible-item barrier: Filter MUST NOT jump over `let q = 10 / d`
  let p_bar =
    #|rel Data(d: Int, x: Int).
    #|rel B(x: Int, y: Int).
    #|rel Out(q: Int, y: Int).
    #|Data(0, 5000).
    #|B(5000, 1).
    #|Out(q, y) :- Data(d, x), B(x, y), let q = 10 / d, x < 10.
  let e_bar = Engine::new()
  e_bar.load_program(p_bar)
  let ops_bar = e_bar.compiled.unwrap().rules[0].branches[0].ops
  let f_bar = issue87_first_op_idx(ops_bar, "Filter")
  let l_bar = issue87_first_op_idx(ops_bar, "EvalLet")
  assert_true(l_bar >= 0 && f_bar > l_bar)
  let err_bar = try {
    ignore(e_bar.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_bar, Some(DivisionByZero))

  // (b0) Direct ExprType predicate checks: Flat(_), Scalar(Any), TopLit, Custom(_) strictly excluded!
  let vt_u = new_val_table()
  let c10 = vt_u.intern_int(10L)
  let cx = vt_u.intern_str("x")
  let ce_ge = CompiledExpr::Binary(Ge, Reg(0), Const(c10))
  let ce_sw = CompiledExpr::Builtin2(StrStartsWith, Reg(0), Const(cx))
  let ce_in = CompiledExpr::Binary(In, Reg(0), Reg(1))
  let empty_consts : Array[ValId] = []
  for bad_ty in [
    ExprType::Flat(Int),
    Flat(Str),
    Flat(Set),
    Flat(Any),
    Scalar(Any),
    TopLit,
    Custom("MyLat"),
  ] {
    assert_false(compiled_expr_is_guaranteed_bool(ce_ge, [bad_ty], empty_consts, 1))
    assert_false(compiled_expr_is_guaranteed_bool(ce_sw, [bad_ty], empty_consts, 1))
    assert_false(
      compiled_expr_is_guaranteed_bool(ce_in, [Scalar(Str), bad_ty], empty_consts, 2),
    )
  }
  assert_true(
    compiled_expr_is_guaranteed_bool(ce_ge, [Scalar(Int)], empty_consts, 1),
  )
  assert_true(
    compiled_expr_is_guaranteed_bool(ce_sw, [Scalar(Str)], empty_consts, 1),
  )
  assert_true(
    compiled_expr_is_guaranteed_bool(
      ce_in,
      [Scalar(Str), Scalar(Set)],
      empty_consts,
      2,
    ),
  )
  let sp : Span = { offset: 0, length: 1, line: 1, column: 1 }
  assert_false(
    plan_expr_no_alloc_typed(Call("flat_unwrap", [Var("v", sp)], sp)),
  )
  assert_true(
    compiled_expr_can_error(
      Builtin1(FlatUnwrap, Reg(0)),
      [Flat(Int)],
      empty_consts,
      1,
    ),
  )

  // (b1) Flat<Int> holding Top routed via Any MUST NOT be pushed into `v >= 10` ahead of empty B
  let p_flat_i =
    #|lat F(k: Int; v: Flat<Int>).
    #|rel Wrap(k: Int, v: Any).
    #|rel B(k: Int, y: Int).
    #|rel Out(k: Int).
    #|F(1; 10). F(1; 20).
    #|Wrap(k, v) :- F(k; v).
    #|Out(k) :- Wrap(k, v), B(k, _), v >= 10.
  let e_fi = Engine::new()
  e_fi.load_program(p_flat_i)
  let ops_fi = e_fi.compiled.unwrap().rules[1].branches[0].ops
  assert_true(
    issue87_first_op_idx(ops_fi, "Filter") >
    issue87_first_op_idx(ops_fi, "ProbeIndex"),
  )
  ignore(e_fi.run())
  assert_eq(e_fi.query("Out"), [])

  // (b2) Flat<Str> holding Top routed via Any MUST NOT be pushed into `str_starts_with` ahead of empty B
  let p_flat_s =
    #|lat S(k: Int; v: Flat<Str>).
    #|rel Wrap(k: Int, v: Any).
    #|rel B(k: Int, y: Int).
    #|rel Out(k: Int).
    #|S(1; "a"). S(1; "b").
    #|Wrap(k, v) :- S(k; v).
    #|Out(k) :- Wrap(k, v), B(k, _), str_starts_with(v, "x").
  let e_fs = Engine::new()
  e_fs.load_program(p_flat_s)
  let ops_fs = e_fs.compiled.unwrap().rules[1].branches[0].ops
  assert_true(
    issue87_first_op_idx(ops_fs, "Filter") >
    issue87_first_op_idx(ops_fs, "ProbeIndex"),
  )
  ignore(e_fs.run())
  assert_eq(e_fs.query("Out"), [])

  // (b3) Scalar(Any) MUST NOT be pushed into `v >= 10` ahead of empty B
  let p_any =
    #|rel A(k: Int, v: Any).
    #|rel B(k: Int, y: Int).
    #|rel Out(k: Int).
    #|A(1, "not_an_int").
    #|Out(k) :- A(k, v), B(k, _), v >= 10.
  let e_any = Engine::new()
  e_any.load_program(p_any)
  let ops_any = e_any.compiled.unwrap().rules[0].branches[0].ops
  assert_true(
    issue87_first_op_idx(ops_any, "Filter") >
    issue87_first_op_idx(ops_any, "ProbeIndex"),
  )
  ignore(e_any.run())
  assert_eq(e_any.query("Out"), [])

  // (c) Skip-producing filters (`flat_unwrap`, `iv_lo`, `iv_hi`, `parse_int`) NOT pushed across joins/barriers
  let skip_cases : Array[(String, Bool)] = [
    (
      (
        #|lat F(k: Int; v: Flat<Int>).
        #|rel B(k: Int, d: Int).
        #|rel Out(k: Int, q: Int).
        #|F(1; 1). F(1; 2). B(1, 0).
        #|Out(k, q) :- F(k; v), B(k, d), let q = 10 / d, flat_unwrap(v) >= 1.
      ),
      true,
    ),
    (
      (
        #|lat F(k: Int; v: Flat<Int>).
        #|rel B(k: Int, y: Int).
        #|rel Out(k: Int).
        #|F(1; 1). F(1; 2). B(1, 10).
        #|Out(k) :- F(k; v), B(k, _), flat_unwrap(v) == 1.
      ),
      false,
    ),
    (
      (
        #|lat R(k: Int; r: Interval).
        #|rel B(k: Int, d: Int).
        #|rel Out(k: Int, q: Int).
        #|R(1; iv_empty()). B(1, 0).
        #|Out(k, q) :- R(k; r), B(k, d), let q = 10 / d, iv_lo(r) >= 0.
      ),
      true,
    ),
    (
      (
        #|lat R(k: Int; r: Interval).
        #|rel B(k: Int, d: Int).
        #|rel Out(k: Int, q: Int).
        #|R(1; iv_ge(0)). B(1, 0).
        #|Out(k, q) :- R(k; r), B(k, d), let q = 10 / d, iv_hi(r) >= 0.
      ),
      true,
    ),
    (
      (
        #|rel S(k: Int, s: Str).
        #|rel B(k: Int, d: Int).
        #|rel Out(k: Int, q: Int).
        #|S(1, "nan"). B(1, 0).
        #|Out(k, q) :- S(k, s), B(k, d), let q = 10 / d, parse_int(s) >= 0.
      ),
      true,
    ),
  ]
  for pair in skip_cases {
    let (dsl, expect_div0) = pair
    let eng = Engine::new()
    eng.load_program(dsl)
    let ops = eng.compiled.unwrap().rules[0].branches[0].ops
    let f_idx = issue87_first_op_idx(ops, "Filter")
    let b_idx = issue87_first_op_idx(ops, "ProbeIndex")
    assert_true(f_idx > b_idx)
    if expect_div0 {
      let ek = try {
        ignore(eng.run())
        None
      } catch {
        e => Some(e.kind())
      }
      assert_eq(ek, Some(DivisionByZero))
    } else {
      ignore(eng.run())
      assert_eq(eng.query("Out"), [])
    }
  }

  // (d) Zero premature ValTable interning for allocating filters (`str_lower`)
  let e_alloc = Engine::new()
  e_alloc.load_program(
    (
      #|rel A(k: Int, s: Str).
      #|rel B(k: Int, y: Int).
      #|rel Out(k: Int).
      #|Out(k) :- A(k, s), B(k, _), str_lower(s) == "needle".
    ),
  )
  for i = 0; i < 40; i = i + 1 {
    ignore(e_alloc.add_fact("A", [Int(i.to_int64()), Str("UPPER_ROW_\{i}")]))
  }
  let ops_alloc = e_alloc.compiled.unwrap().rules[0].branches[0].ops
  assert_true(
    issue87_first_op_idx(ops_alloc, "Filter") >
    issue87_first_op_idx(ops_alloc, "ProbeIndex"),
  )
  let strings_before = e_alloc.vt.strings.length()
  ignore(e_alloc.run())
  assert_eq(e_alloc.query("Out"), [])
  assert_eq(e_alloc.vt.strings.length(), strings_before)
}

///|
test "issue87: provenance-safe DedupCut active under enable_provenance=true with bit-identical explain() DAG" {
  // 1. Hub-fanout Min<Int> (fused ProbeIndex + DedupCut)
  let p_hub =
    #|rel A(x: Int, m: Int).
    #|rel B(m: Int, y: Int).
    #|rel C(y: Int, z: Int, w: Int).
    #|lat Best(x: Int, z: Int; w: Min<Int>).
    #|Best(x, z; w) :- A(x, m), B(m, y), C(y, z, w).
  let build_hub = fn() -> Engine raise DatalogError {
    let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
    eng.load_program(p_hub)
    for x = 0; x < 4; x = x + 1 {
      for m = 0; m < 15; m = m + 1 {
        ignore(eng.add_fact("A", [Int(x.to_int64()), Int(m.to_int64())]))
      }
    }
    for m = 0; m < 15; m = m + 1 {
      for y = 0; y < 5; y = y + 1 {
        ignore(eng.add_fact("B", [Int(m.to_int64()), Int(y.to_int64())]))
      }
    }
    for y = 0; y < 5; y = y + 1 {
      for z = 0; z < 4; z = z + 1 {
        ignore(
          eng.add_fact("C", [
            Int(y.to_int64()),
            Int(z.to_int64()),
            Int(((y * 7 + z * 3) % 11).to_int64()),
          ]),
        )
      }
    }
    eng
  }
  let e_on = build_hub()
  let e_off = build_hub()
  assert_true(count_plan_op_kind(e_on.compiled.unwrap(), "DedupCut") > 0)
  issue87_strip_dedup_cuts(e_off)
  assert_eq(count_plan_op_kind(e_off.compiled.unwrap(), "DedupCut"), 0)

  ignore(e_on.run())
  ignore(e_off.run())
  let rows_on = e_on.query("Best")
  let rows_off = e_off.query("Best")
  assert_eq(rows_on, rows_off)
  assert_true(rows_on.length() == 16)
  for row in rows_on {
    let key = [row[0], row[1]]
    let j_on = e_on.explain("Best", key).unwrap().stringify()
    let j_off = e_off.explain("Best", key).unwrap().stringify()
    assert_eq(j_on, j_off)
  }

  // 2. Recursive pure rel + SetUnion lattice hub (covers multi-round & standalone/fused DedupCut)
  let p_rec =
    #|rel A(x: Int, m: Int).
    #|rel B(m: Int, y: Int).
    #|rel C(y: Int, z: Int).
    #|rel Reach(x: Int, z: Int).
    #|lat Tags(x: Int, z: Int; s: SetUnion).
    #|A(1, 10). A(1, 11). A(1, 12). A(2, 10). A(2, 11).
    #|B(10, 100). B(11, 100). B(12, 100). B(10, 101). B(12, 101).
    #|C(100, 2). C(100, 3). C(101, 4).
    #|Reach(x, z) :- A(x, m), B(m, y), C(y, z).
    #|Reach(x, w) :- Reach(x, z), Reach(z, w).
    #|Tags(x, z; set[y]) :- A(x, m), B(m, y), C(y, z).
  let er_on = Engine::new(config=EngineConfig::new(enable_provenance=true))
  er_on.load_program(p_rec)
  let er_off = Engine::new(config=EngineConfig::new(enable_provenance=true))
  er_off.load_program(p_rec)
  assert_true(count_plan_op_kind(er_on.compiled.unwrap(), "DedupCut") > 0)
  issue87_strip_dedup_cuts(er_off)
  ignore(er_on.run())
  ignore(er_off.run())
  assert_eq(er_on.query("Reach"), er_off.query("Reach"))
  for row in er_on.query("Reach") {
    assert_eq(
      er_on.explain("Reach", row).unwrap().stringify(),
      er_off.explain("Reach", row).unwrap().stringify(),
    )
  }
  assert_eq(er_on.query("Tags"), er_off.query("Tags"))
  for row in er_on.query("Tags") {
    let key = [row[0], row[1]]
    assert_eq(
      er_on.explain("Tags", key).unwrap().stringify(),
      er_off.explain("Tags", key).unwrap().stringify(),
    )
  }

  // 3. Verify DedupCut actually prevents redundant proof-node allocations under prov=true
  // (With DedupCut active on a hub rule whose dead var `m` fans out into a pure rel,
  //  proof arena should stay strictly bounded even on repeated runs; and with DedupCut on,
  //  `rule_dedups` must be populated rather than empty.)
  let p_standalone =
    #|rel A(x: Int, m: Int).
    #|rel B(m: Int, y: Int).
    #|rel C(y: Int, z: Int).
    #|rel Out(x: Int, z: Int).
    #|A(1, 1). A(1, 2). A(1, 3). A(1, 4).
    #|B(1, 10). B(2, 10). B(3, 10). B(4, 10).
    #|C(10, 99).
    #|Out(x, z) :- A(x, m), B(m, y), y >= 0, C(y, z).
  let es_on = Engine::new(config=EngineConfig::new(enable_provenance=true))
  es_on.load_program(p_standalone)
  let es_off = Engine::new(config=EngineConfig::new(enable_provenance=true))
  es_off.load_program(p_standalone)
  assert_true(count_plan_op_kind(es_on.compiled.unwrap(), "DedupCut") > 0)
  issue87_strip_dedup_cuts(es_off)
  ignore(es_on.run())
  ignore(es_off.run())
  assert_eq(es_on.query("Out"), es_off.query("Out"))
  assert_eq(
    es_on.explain("Out", [Int(1L), Int(99L)]).unwrap().stringify(),
    es_off.explain("Out", [Int(1L), Int(99L)]).unwrap().stringify(),
  )

  // 4. Direct whitebox proof that BOTH fused (`ProbeIndex + DedupCut`) and standalone (`DedupCut`)
  //    actually populate `DedupSet` when `ctx.enable_provenance == true`!
  let check_dedup_executes_under_prov = fn(
    eng : Engine,
    expected_unique : Int32,
    expect_pc_cache : Bool,
  ) -> Unit raise {
    let cp = eng.compiled.unwrap()
    let rule = cp.rules[0]
    let br = rule.branches[0]
    assert_true(br.dedup_slot_widths.length() > 0)
    let dsets = Array::makei(br.dedup_slot_widths.length(), si => {
      let d = new_dedup_set(
        br.dedup_slot_widths[si],
        eng.config.max_index_entries,
      )
      d.reset_generation()
      d
    })
    let full_win : EpochWindow = {
      lo_excl: 0,
      hi_incl: eng.global_epoch,
      use_delta_tids: false,
    }
    let windows : BranchWindows = {
      old_win: full_win,
      delta_win: full_win,
      total_win: full_win,
    }
    let regs = FixedArray::make(
      rule.var_count + rule.const_vals.length(),
      val_bottom,
    )
    for ci = 0; ci < rule.const_vals.length(); ci = ci + 1 {
      regs.unsafe_set(rule.var_count + ci, rule.const_vals[ci])
    }
    let staged_by_rel : Array[StagedTable?] = Array::make(
      eng.tables.length(),
      None,
    )
    let st = new_staged_table(eng.tables[rule.head_rel_id])
    staged_by_rel[rule.head_rel_id] = Some(st)
    let ctx = eng.setup_eval_ctx(
      windows,
      rule,
      [],
      staged_by_rel,
      [st],
      dsets,
      false,
      0,
    )
    assert_true(ctx.enable_provenance)
    eng.exec_ops(br.ops, 0, regs, ctx)
    assert_eq(dsets[0].count, expected_unique)
    assert_true(dsets[0].hits > 0)
    if expect_pc_cache {
      assert_true(dsets[0].pc_tids.length() > 0)
      assert_eq(dsets[0].pc_tids.length(), dsets[0].pc_vals.length())
    }
  }
  // Fused ProbeIndex + DedupCut: 4 x * 5 y = 20 unique (x, y) pairs + pc_tids cache active
  check_dedup_executes_under_prov(e_on, 20, true)
  // Standalone DedupCut (after Filter `y >= 0`): 1 unique (x=1, y=10) pair
  check_dedup_executes_under_prov(es_on, 1, false)

  // 5. Verify in-place dominated staged derivation reuse keeps ProofArena tight AND
  //    mid-round `compact_proof_arena(extra_staged)` still preserves live staged roots (kills M09).
  let e_inplace = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_proof_nodes=12),
  )
  e_inplace.load_program(
    (
      #|rel Src(k: Int, v: Int).
      #|lat Best(k: Int; c: Min<Int>).
      #|Src(1, 50). Src(1, 40). Src(1, 30). Src(1, 20). Src(1, 10).
      #|Best(k; v) :- Src(k, v).
    ),
  )
  let s_in = e_inplace.run()
  // 5 EdbFacts + 1 reused RuleDerivation slot (0 dead slots allocated!)
  assert_eq(s_in.proof_nodes(), 6)
  assert_eq(e_inplace.query("Best"), [[Int(1L), Int(10L)]])
  assert_true(e_inplace.explain("Best", [Int(1L)]) is Some(_))

  let e_gc = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_proof_nodes=14),
  )
  e_gc.load_program(
    (
      #|rel Src(k: Int, v: Int).
      #|rel Ban(k: Int).
      #|lat Best(k: Int; c: Min<Int>).
      #|lat Bag(k: Int; s: SetUnion).
      #|Src(1, 50). Src(1, 40). Src(1, 30). Src(1, 20).
      #|Best(k; v) :- Src(k, v), not Ban(k).
      #|Bag(k; set[v]) :- Src(k, v).
    ),
  )
  let s_gc = e_gc.run()
  assert_eq(s_gc.proof_nodes(), 13)
  assert_eq(e_gc.query("Best"), [[Int(1L), Int(20L)]])
  assert_eq(
    e_gc.query("Bag"),
    [[Int(1L), Set([Int(20L), Int(30L), Int(40L), Int(50L)])]],
  )
  assert_true(e_gc.explain("Best", [Int(1L)]) is Some(_))
  assert_true(e_gc.explain("Bag", [Int(1L)]) is Some(_))
}

///|
test "issue87: L1 EvalLet alias pushdown enables ProbeIndex and DedupCut while rejecting L2 fallible/allocating EvalLet" {
  // 1. Positive: `let y = x` pushed before B(y, z) turning B from ScanFull into ProbeIndex
  let p_l1 =
    #|rel A(x: Int).
    #|rel B(y: Int, z: Int).
    #|rel Out(x: Int, z: Int).
    #|A(1). A(2).
    #|B(1, 10). B(2, 20). B(3, 30).
    #|Out(x, z) :- A(x), let y = x, B(y, z).
  let e_l1 = Engine::new()
  e_l1.load_program(p_l1)
  let ops_l1 = e_l1.compiled.unwrap().rules[0].branches[0].ops
  let let_idx = issue87_first_op_idx(ops_l1, "EvalLet")
  let probe_idx = issue87_first_op_idx(ops_l1, "ProbeIndex")
  assert_true(let_idx >= 0 && probe_idx > let_idx)
  ignore(e_l1.run())
  let o_l1 = new_ref_oracle()
  o_l1.load_program(p_l1)
  ignore(o_l1.run())
  assert_eq(e_l1.query("Out"), o_l1.query("Out"))

  // 2. Positive + DedupCut dual-branch integration: alias `let k = m` before `B(k, y), C(y, z)`
  let p_l1_dedup =
    #|rel A(x: Int, m: Int).
    #|rel B(k: Int, y: Int).
    #|rel C(y: Int, z: Int).
    #|rel Out(x: Int, z: Int).
    #|A(1, 10). A(1, 11).
    #|B(10, 100). B(11, 100).
    #|C(100, 999).
    #|Out(x, z) :- A(x, m), let k = m, B(k, y), C(y, z).
  let ed_on = Engine::new(config=EngineConfig::new(enable_provenance=true))
  ed_on.load_program(p_l1_dedup)
  let ed_off = Engine::new(config=EngineConfig::new(enable_provenance=true))
  ed_off.load_program(p_l1_dedup)
  let ops_ed = ed_on.compiled.unwrap().rules[0].branches[0].ops
  assert_true(issue87_first_op_idx(ops_ed, "EvalLet") < issue87_first_op_idx(ops_ed, "ProbeIndex"))
  assert_true(count_plan_op_kind(ed_on.compiled.unwrap(), "DedupCut") > 0)
  issue87_strip_dedup_cuts(ed_off)
  ignore(ed_on.run())
  ignore(ed_off.run())
  assert_eq(ed_on.query("Out"), [[Int(1L), Int(999L)]])
  assert_eq(
    ed_on.explain("Out", [Int(1L), Int(999L)]).unwrap().stringify(),
    ed_off.explain("Out", [Int(1L), Int(999L)]).unwrap().stringify(),
  )

  // 3. Negative L2 allocating: `let t = str_concat(s, "_suf")` MUST NOT push before empty B
  let e_l2_alloc = Engine::new()
  e_l2_alloc.load_program(
    (
      #|rel A(x: Int, s: Str).
      #|rel B(t: Str).
      #|rel Out(x: Int).
      #|Out(x) :- A(x, s), let t = str_concat(s, "_suf"), B(t).
    ),
  )
  for i = 0; i < 20; i = i + 1 {
    ignore(e_l2_alloc.add_fact("A", [Int(i.to_int64()), Str("item_\{i}")]))
  }
  let ops_l2a = e_l2_alloc.compiled.unwrap().rules[0].branches[0].ops
  // B must remain ScanFull (EvalLet NOT pushed before B)
  assert_eq(issue87_first_op_idx(ops_l2a, "ProbePk"), -1)
  assert_eq(issue87_first_op_idx(ops_l2a, "ProbeIndex"), -1)
  let strs_before = e_l2_alloc.vt.strings.length()
  ignore(e_l2_alloc.run())
  assert_eq(e_l2_alloc.query("Out"), [])
  assert_eq(e_l2_alloc.vt.strings.length(), strs_before)

  // 4. Negative L2 fallible: `let y = x + 1` MUST NOT push before empty B (no premature IntegerOverflow)
  let e_l2_err = Engine::new()
  e_l2_err.load_program(
    (
      #|rel A(x: Int).
      #|rel B(x: Int, y: Int).
      #|rel Out(y: Int).
      #|Out(y) :- A(x), let y = x + 1, B(x, y).
    ),
  )
  ignore(e_l2_err.add_fact("A", [Int(9223372036854775807L)]))
  ignore(e_l2_err.run())
  assert_eq(e_l2_err.query("Out"), [])

  // 5a. Negative Skip EvalLet (`flat_unwrap`): MUST NOT push ahead of B(u, w) (keeps RefOracle parity)
  let p_l2_flat =
    #|lat F(k: Int; v: Flat<Int>).
    #|rel D(k: Int, d: Int).
    #|rel B(u: Int, w: Int).
    #|rel Out(k: Int, q: Int, w: Int).
    #|F(1; 1). F(1; 2). D(1, 0). B(1, 10).
    #|Out(k, q, w) :- F(k; v), D(k, d), let q = 10 / d, let u = flat_unwrap(v), B(u, w).
  let e_l2_flat = Engine::new()
  e_l2_flat.load_program(p_l2_flat)
  let ops_l2f = e_l2_flat.compiled.unwrap().rules[0].branches[0].ops
  // `let u = flat_unwrap(v)` must NOT push as EvalLet before B(u, w) -> becomes CheckLetEq after B
  assert_true(issue87_first_op_idx(ops_l2f, "CheckLetEq") >= 0)
  ignore(e_l2_flat.run())
  let o_l2_flat = new_ref_oracle()
  o_l2_flat.load_program(p_l2_flat)
  ignore(o_l2_flat.run())
  assert_eq(e_l2_flat.query("Out"), o_l2_flat.query("Out"))

  // 5b. Negative Skip EvalLet (`parse_int`): MUST NOT push ahead of fallible `let q = 10 / d`
  let p_l2_parse =
    #|rel S(k: Int, s: Str).
    #|rel D(k: Int, d: Int).
    #|rel B(u: Int, w: Int).
    #|rel Out(k: Int, q: Int, w: Int).
    #|S(1, "nan"). D(1, 0). B(1, 10).
    #|Out(k, q, w) :- S(k, s), D(k, d), let q = 10 / d, let u = parse_int(s), B(u, w).
  let e_l2_parse = Engine::new()
  e_l2_parse.load_program(p_l2_parse)
  let ops_l2p = e_l2_parse.compiled.unwrap().rules[0].branches[0].ops
  assert_true(issue87_first_op_idx(ops_l2p, "CheckLetEq") >= 0)
  let err_s = try {
    ignore(e_l2_parse.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_s, Some(DivisionByZero))
}
