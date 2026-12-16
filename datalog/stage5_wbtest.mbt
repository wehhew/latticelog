///|
/// Stage 5 Whitebox Verification Suite:
/// - Stage 4 follow-up #1: `ValTable::interval_is_subset` zero-allocation & algebraic matrix
/// - Stage 4 follow-up #3: `EdbStore` / `StagedTable` / `LazyGroupCache` `MAX_SLOT_CAP` guards
/// - 100U VbC Provenance Dual-Path Parity (`enable_provenance=false` vs `true`) + DAG acyclicity
/// - `enable_provenance=true` 20-round zero-drift leak gate (proof_nodes/index/facts/arena/strings)
/// - PM3 & P0 #1 Reserve-Before-Read on-demand compaction before multi-node allocation
/// - Aborted `clear_derived()` pure-EDB proof retention + zero dangling `ValId`

///|
fn build_engine_for_vbc_prov(
  p : VbcProgram,
  enable_provenance : Bool,
  widen_delay~ : Int32 = 3,
) -> Engine raise DatalogError {
  let eng = Engine::new(
    config=EngineConfig::new(widen_delay~, enable_provenance~),
  )
  if p.uses_custom_lattice {
    eng.register_lattice("ThreshIv", make_engine_thresh_ops())
  }
  if p.uses_custom_fn {
    eng.register_fn("custom_inc", 1, args => {
      match args[0] {
        Int(x) => Int(checked_add_i64(x, 1L))
        _ => raise DatalogError::type_mismatch("custom_inc expects Int")
      }
    })
    eng.register_fn("thresh_iv", 2, args => {
      match (args[0], args[1]) {
        (Int(lo), Int(hi)) =>
          if lo > hi {
            IntervalEmpty
          } else {
            Interval(lo=Some(lo), hi=Some(hi))
          }
        _ => raise DatalogError::type_mismatch("thresh_iv expects (Int, Int)")
      }
    })
    eng.register_fn("thresh_add", 2, is_monotone=true, args => {
      match args[1] {
        Int(d) =>
          oracle_iv_arith("iv_add", args[0], Interval(lo=Some(d), hi=Some(d)))
        _ =>
          raise DatalogError::type_mismatch(
            "thresh_add expects (Interval, Int)",
          )
      }
    })
  }
  eng
}

///|
fn wb_json_int_id(j : Json) -> Int32 raise {
  guard j is Number(d, ..) else { fail("expected numeric node ID in DAG") }
  d.to_int()
}

///|
fn wb_assert_valid_proof_dag(dag : Json) -> Unit raise {
  guard dag is Object(top) else { fail("DAG must be JSON object") }
  assert_eq(top.get("version"), Some(Json::number(1.0)))
  let root_id = wb_json_int_id(top["root"])
  guard top["nodes"] is Object(nodes) else {
    fail("DAG `nodes` must be object")
  }
  assert_true(nodes.contains(root_id.to_string()))
  let n = nodes.length()
  assert_true(root_id >= 0 && root_id < n)
  for id = 0; id < n; id = id + 1 {
    let key_s = id.to_string()
    assert_true(nodes.contains(key_s))
    guard nodes[key_s] is Object(nobj) else { fail("node must be object") }
    guard nobj["type"] is String(ty) else { fail("node missing type") }
    match ty {
      "EdbFact" | "NegatedAbsence" => ()
      "RuleDerivation" => {
        guard nobj["premises"] is Array(ps) else { fail("missing premises") }
        for p in ps {
          let ch = wb_json_int_id(p)
          assert_true(ch >= 0 && ch < id)
        }
        guard nobj["negations"] is Array(ns) else { fail("missing negations") }
        for ng in ns {
          let ch = wb_json_int_id(ng)
          assert_true(ch >= 0 && ch < id)
        }
      }
      "LatticeJoin" => {
        let jrel = nobj["rel"]
        let jkey = nobj["key"]
        guard nobj["inputs"] is Array(ins) else { fail("missing inputs") }
        assert_true(ins.length() >= 2)
        for inp in ins {
          let ch = wb_json_int_id(inp)
          assert_true(ch >= 0 && ch < id)
          // Must be flattened: no direct child is a same-(rel, key) LatticeJoin
          guard nodes[ch.to_string()] is Object(cobj) else {
            fail("missing child node")
          }
          if cobj["type"] == Json::string("LatticeJoin") {
            assert_false(cobj["rel"] == jrel && cobj["key"] == jkey)
          }
        }
      }
      "Widened" => {
        let prev_id = wb_json_int_id(nobj["prev_node"])
        let trig_id = wb_json_int_id(nobj["trigger_node"])
        assert_true(prev_id >= 0 && prev_id < id)
        assert_true(trig_id >= 0 && trig_id < id)
        assert_true(nobj.contains("trigger_value"))
        assert_true(nobj.contains("joined_value"))
        assert_true(nobj.contains("widened_value"))
      }
      _ => fail("unknown proof node type: \{ty}")
    }
  }
}

///|
fn wb_verify_all_rows_explainable(
  eng : Engine,
  rels : Array[String],
) -> Unit raise {
  for r in rels {
    let rid = eng.name_to_id[r]
    let klen = eng.tables[rid].key_arity
    let rows = eng.query(r)
    for row in rows {
      let key = Array::makei(klen, i => row[i])
      match eng.explain(r, key) {
        Some(dag) => wb_assert_valid_proof_dag(dag)
        None => fail("live row in `\{r}` returned None from explain()")
      }
    }
  }
}

///|
/// Stage 4 Follow-up #1: `ValTable::interval_is_subset` is algebraically exact
/// and performs ZERO `ValTable` pool allocations on incomparable intervals.
test "Stage 5 Follow-up 1: ValTable::interval_is_subset zero-alloc & full matrix" {
  let vt = new_val_table()
  let samples : Array[(Int64?, Int64?)] = [
    (None, None),
    (Some(0L), None),
    (Some(-10L), None),
    (None, Some(0L)),
    (None, Some(10L)),
    (Some(1L), Some(3L)),
    (Some(2L), Some(5L)),
    (Some(1L), Some(5L)),
    (Some(-5L), Some(5L)),
    (Some(@int64.MIN_VALUE), Some(@int64.MAX_VALUE)),
    (Some(@int64.MIN_VALUE), Some(0L)),
    (Some(0L), Some(@int64.MAX_VALUE)),
  ]
  let vids : Array[ValId] = [val_interval_empty]
  let lats : Array[@lattice.Interval] = [@lattice.Interval::empty()]
  for s in samples {
    vids.push(vt.intern_interval(s.0, s.1))
    lats.push(@lattice.Interval::range(lo=s.0, hi=s.1))
  }
  let cells_before = vt.total_arena_cells()
  for i = 0; i < vids.length(); i = i + 1 {
    for j = 0; j < vids.length(); j = j + 1 {
      let actual = vt.interval_is_subset(vids[i], vids[j])
      let expected = @lattice.Lattice::leq(lats[i], lats[j])
      assert_eq(actual, expected)
    }
  }
  // Stress incomparable calls (`[1, 3]` vs `[2, 5]`): MUST allocate 0 cells!
  let a = vt.intern_interval(Some(1L), Some(3L))
  let b = vt.intern_interval(Some(2L), Some(5L))
  let after_intern = vt.total_arena_cells()
  for _k = 0; _k < 200; _k = _k + 1 {
    assert_false(vt.interval_is_subset(a, b))
    assert_false(vt.interval_is_subset(b, a))
  }
  assert_eq(vt.total_arena_cells(), cells_before)
  assert_eq(vt.total_arena_cells(), after_intern)
}

///|
/// Stage 4 Follow-up #3: atomic `MAX_SLOT_CAP` resource guards on `EdbStore` & `StagedTable`.
test "Stage 5 Follow-up 3: EdbStore and StagedTable MAX_SLOT_CAP guards" {
  let vt = new_val_table()
  let edb = new_edb_store(2)
  let max_fit = MAX_SLOT_CAP - (MAX_SLOT_CAP >> 2) - 1
  // At max_fit: ok; max_fit + 1: raises ResourceLimitExceeded
  edb.check_can_insert(max_fit, vt)
  let err1 = try {
    edb.check_can_insert(max_fit + 1, vt)
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err1, Some(ResourceLimitExceeded))

  // StagedTable check_can_insert on small normal table succeeds
  let tbl = new_table(0, "T", 1, None, false, false, true)
  let st = new_staged_table(tbl)
  st.check_can_insert(100)
  st.insert_new(FixedArray::make(1, pack_inline_int(1L)), -1, false, 100)
  assert_eq(st.rows.length(), 1)
}

///|
/// Stage 5 Exit Gate Dim 2: 100U VbC Dual-Path Parity (`enable_provenance=false` vs `true`)
/// + full state-machine lifecycle + exhaustive live-row `explain()` DAG acyclicity verification.
test "Stage 5 Exit Gate: 100U VbC Provenance Dual-Path Parity & DAG Acyclicity" {
  let rng = @splitmix.RandomState(seed=0x5EED_5050_CAFE_BABEUL)
  let total = 100
  let mut multi_round = 0
  let mut widened = 0

  for i = 0; i < total; i = i + 1 {
    let p = gen_vbc_program(i, rng)
    let src = render_vbc(p)
    let off = build_engine_for_vbc_prov(p, false)
    let on = build_engine_for_vbc_prov(p, true)

    off.load_program(src)
    on.load_program(src)
    let s_off = off.run()
    let s_on = on.run()

    assert_eq(s_off.proof_nodes(), 0)
    assert_true(s_on.proof_nodes() > 0)
    assert_eq(s_on.total_facts(), s_off.total_facts())
    assert_eq(s_on.iterations(), s_off.iterations())
    assert_eq(s_on.widening_applied(), s_off.widening_applied())
    assert_eq(s_on.strata_evaluated(), s_off.strata_evaluated())
    for r in p.query_rels {
      assert_eq(on.query(r), off.query(r))
    }
    wb_verify_all_rows_explainable(on, p.query_rels)

    if s_on.iterations() >= 2 {
      multi_round += 1
    }
    if s_on.widening_applied() > 0 {
      widened += 1
    }

    // Lifecycle: add_fact -> run -> retract -> run -> clear_derived -> run
    if p.retract_probe is Some((rel_name, probe_tup)) {
      assert_eq(
        on.add_fact(rel_name, probe_tup),
        off.add_fact(rel_name, probe_tup),
      )
      let s2_off = off.run()
      let s2_on = on.run()
      assert_eq(s2_off.proof_nodes(), 0)
      assert_eq(s2_on.total_facts(), s2_off.total_facts())
      for r in p.query_rels {
        assert_eq(on.query(r), off.query(r))
      }
      wb_verify_all_rows_explainable(on, p.query_rels)

      assert_eq(
        on.retract(rel_name, probe_tup),
        off.retract(rel_name, probe_tup),
      )
      let s3_off = off.run()
      let s3_on = on.run()
      assert_eq(s3_off.proof_nodes(), 0)
      assert_eq(s3_on.total_facts(), s3_off.total_facts())
      for r in p.query_rels {
        assert_eq(on.query(r), off.query(r))
      }
      wb_verify_all_rows_explainable(on, p.query_rels)
    }

    off.clear_derived()
    on.clear_derived()
    let s4_off = off.run()
    let s4_on = on.run()
    assert_eq(s4_off.proof_nodes(), 0)
    assert_eq(s4_on.total_facts(), s4_off.total_facts())
    for r in p.query_rels {
      assert_eq(on.query(r), off.query(r))
    }
    wb_verify_all_rows_explainable(on, p.query_rels)
  }

  assert_true(multi_round >= 40)
  assert_true(widened >= 15)
}

///|
/// Stage 5 Exit Gate Dim 4: `enable_provenance=true` 20-Round Zero-Drift Leak Gate.
test "Stage 5 Exit Gate: enable_provenance=true 20-round zero-drift leak gate" {
  let prog =
    #|rel Edge(u: Int, v: Int, w: Int).
    #|rel Block(v: Int).
    #|lat Dist(u: Int, v: Int; c: Min<Int>).
    #|lat Tags(u: Int; s: SetUnion).
    #|lat Const(u: Int; c: Flat<Int>).
    #|rel Safe(u: Int, d: Int).
    #|Edge(1, 2, 10). Edge(2, 3, 10). Edge(1, 3, 50).
    #|Block(99).
    #|Tags(1; set["a"]).
    #|Const(1; 7).
    #|Dist(u, v; w) :- Edge(u, v, w).
    #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
    #|Tags(v; s) :- Tags(u; s), Edge(u, v, _).
    #|Safe(v, d) :- Dist(1, v; d), not Block(v).
  let fresh = Engine::new(config=EngineConfig::new(enable_provenance=true))
  fresh.load_program(prog)
  ignore(fresh.run())
  let base = fresh.stats()

  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(prog)
  ignore(eng.run())

  let mut r1_arena_cells = 0
  let mut r1_string_bytes = 0
  for r = 0; r < 20; r = r + 1 {
    let shortcut : Array[Value] = [Int(1L), Int(3L), Int(1L)]
    let extra_tag : Array[Value] = [Int(1L), Set([Str("tmp")])]
    let conflict : Array[Value] = [Int(1L), Int(9L)]
    assert_true(eng.add_fact("Edge", shortcut))
    assert_true(eng.add_fact("Tags", extra_tag))
    assert_true(eng.add_fact("Const", conflict))
    ignore(eng.run())
    assert_true(eng.retract("Edge", shortcut))
    assert_true(eng.retract("Tags", extra_tag))
    assert_true(eng.retract("Const", conflict))
    let st_r = eng.run()
    if r == 0 {
      r1_arena_cells = st_r.arena_cells()
      r1_string_bytes = st_r.string_bytes()
    }
  }
  eng.clear_derived()
  let after = eng.run()

  // Zero drift vs fresh on proof_nodes, index_entries, total_facts;
  // zero drift across rounds 1..20 on monotonic ValTable arena_cells & string_bytes!
  assert_eq(after.proof_nodes(), base.proof_nodes())
  assert_eq(after.index_entries(), base.index_entries())
  assert_eq(after.total_facts(), base.total_facts())
  assert_eq(after.arena_cells(), r1_arena_cells)
  assert_eq(after.string_bytes(), r1_string_bytes)
  wb_verify_all_rows_explainable(eng, ["Edge", "Dist", "Tags", "Const", "Safe"])
}

///|
/// PM3 & P0 #1 Regression: Reserve-before-read on-demand compaction triggered right
/// BEFORE allocating `NegatedAbsence` + `RuleDerivation` and BEFORE allocating
/// `LatticeJoin` under tight `max_proof_nodes` (zero dangling `ProofNodeId`s).
test "Stage 5 PM3 & P0 #1: on-demand compaction before NegatedAbsence and LatticeJoin" {
  // Case A: Repeated retract -> run + tight `max_proof_nodes` forces compaction inside
  // `stage_merge` BEFORE allocating `NegatedAbsence` + `RuleDerivation` AND inside
  // `commit_staged_round` BEFORE allocating `LatticeJoin`.
  let eng = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_proof_nodes=17),
  )
  eng.load_program(
    (
      #|rel Src(k: Int, v: Int).
      #|rel Ban(k: Int).
      #|lat Best(k: Int; c: Min<Int>).
      #|lat Bag(k: Int; s: SetUnion).
      #|rel Out(k: Int, c: Int).
      #|Src(1, 50). Src(1, 40). Src(1, 30). Src(1, 20). Src(1, 10).
      #|Best(k; v) :- Src(k, v).
      #|Bag(k; set[v]) :- Src(k, v).
      #|Out(k, c) :- Best(k; c), not Ban(k).
    ),
  )
  // Without on-demand compaction: 5 EdbFacts + 5 Best derivs (4 dead!) + 5 Bag derivs
  // + 4 LatticeJoins + 1 NegatedAbsence + 1 Out deriv = 21 > 17 would fail!
  // With reserve-before-read compaction, exact live set = 17 <= 17 succeeds cleanly!
  let s1 = eng.run()
  assert_eq(s1.proof_nodes(), 17)
  assert_eq(eng.query("Best"), [[Int(1L), Int(10L)]])
  assert_eq(eng.query("Out"), [[Int(1L), Int(10L)]])
  wb_verify_all_rows_explainable(eng, ["Src", "Best", "Bag", "Out"])

  // Case B: `load_program` Phase 4 compaction after clearing rule-headed tables
  let eng2 = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_proof_nodes=5),
  )
  eng2.load_program(
    (
      #|rel A(x: Int).
      #|rel B(x: Int).
      #|A(1). A(2).
      #|B(x) :- A(x), x <= 2.
    ),
  )
  ignore(eng2.run())
  // Currently 4 proofs (A(1), A(2), B(1), B(2)). Retract A(2), then add 3 new facts + rule on B.
  // Without Phase 4 compaction: 4 + 3 = 7 > 5 would fail!
  // With Phase 4 compaction: clearing B + dead A(2) leaves 1 surviving (A(1)), + 3 = 4 <= 5!
  assert_true(eng2.retract("A", [Int(2L)]))
  eng2.load_program(
    (
      #|A(10). A(20). A(30).
      #|B(x) :- A(x), x > 100.
    ),
  )
  assert_eq(eng2.stats().proof_nodes(), 4)
  // Next run() re-derives only B(1) -> exact 5 / 5 live proofs!
  let s2 = eng2.run()
  assert_eq(s2.proof_nodes(), 5)
  assert_eq(eng2.query("B"), [[Int(1L)]])
  wb_verify_all_rows_explainable(eng2, ["A", "B"])
}

///|
/// Aborted `clear_derived()` retains pure-EDB `EdbFact` proofs with ZERO dangling `ValId`s,
/// while purging derived post-`pre_run_snap` proof nodes before rolling back `ValTable`.
test "Stage 5 Aborted clear_derived retains pure-EDB proofs with zero dangling ValIds" {
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Keep(s: Str).
      #|rel Num(x: Int).
      #|rel Boom(s: Str, q: Int).
      #|Keep("anchor").
      #|Num(0).
      #|Boom(str_concat(s, "_derived_tmp"), 10 / x) :- Keep(s), Num(x).
    ),
  )
  let cells_before = eng.stats().arena_cells()
  let bytes_before = eng.stats().string_bytes()
  assert_eq(eng.stats().proof_nodes(), 2) // Keep("anchor") + Num(0)

  let err = try {
    ignore(eng.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err, Some(DivisionByZero))
  assert_true(eng.is_aborted())

  // `explain()` blocked while aborted
  let ex_err = try {
    ignore(eng.explain("Keep", [Str("anchor")]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(ex_err, Some(EngineAborted))

  // Retract Num(0) while aborted, then `clear_derived()`!
  assert_true(eng.retract("Num", [Int(0L)]))
  eng.clear_derived()
  assert_false(eng.is_aborted())
  // Only Keep("anchor") survives compaction, and post-run str_concat rolled back!
  assert_eq(eng.stats().proof_nodes(), 1)
  assert_eq(eng.stats().string_bytes(), bytes_before)
  assert_true(eng.stats().arena_cells() <= cells_before)

  match eng.explain("Keep", [Str("anchor")]) {
    Some(dag) => {
      wb_assert_valid_proof_dag(dag)
      assert_true(dag.stringify().contains("anchor"))
      assert_true(dag.stringify().contains("EdbFact"))
    }
    None => fail("Keep(\"anchor\") pure-EDB proof lost after clear_derived()")
  }

  // Re-run cleanly after retracting bad Num(0)
  assert_true(eng.add_fact("Num", [Int(2L)]))
  ignore(eng.run())
  assert_eq(eng.query("Boom"), [[Str("anchor_derived_tmp"), Int(5L)]])
  wb_verify_all_rows_explainable(eng, ["Keep", "Num", "Boom"])
}

///|
/// Stage 7A regression (#25): cross-page 20-round zero-drift (`3 -> 1,203 -> 3`)
/// with `enable_provenance=true`, verifying `proofs` SoA pages shrink in lockstep
/// with `cols`/`epochs` and `ProofArena` compacts to exact fresh counts.
test "Stage 7A: cross-page 20-round zero-drift with enable_provenance=true" {
  let prog =
    #|rel Edge(u: Int, v: Int, w: Int).
    #|lat Dist(u: Int, v: Int; c: Min<Int>).
    #|Edge(1, 2, 5). Edge(2, 3, 4). Edge(1, 3, 20).
    #|Dist(u, v; w) :- Edge(u, v, w), u < 10.
    #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
  let fresh = Engine::new(config=EngineConfig::new(enable_provenance=true))
  fresh.load_program(prog)
  let base = fresh.run()

  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(prog)
  ignore(eng.run())

  for _round = 0; _round < 20; _round = _round + 1 {
    for i = 100; i < 1300; i = i + 1 {
      assert_true(
        eng.add_fact("Edge", [
          Int(i.to_int64()),
          Int((i + 1).to_int64()),
          Int(1L),
        ]),
      )
    }
    assert_eq(eng.tables[0].row_cap, 2048)
    assert_eq(eng.tables[0].proofs.pages.length(), 2)
    ignore(eng.run())
    for i = 100; i < 1300; i = i + 1 {
      assert_true(
        eng.retract("Edge", [
          Int(i.to_int64()),
          Int((i + 1).to_int64()),
          Int(1L),
        ]),
      )
    }
    assert_eq(eng.tables[0].row_cap, 16)
    assert_eq(eng.tables[0].proofs.pages.length(), 1)
    let st = eng.run()
    assert_eq(st.arena_cells(), base.arena_cells())
    assert_eq(st.index_entries(), base.index_entries())
    assert_eq(st.total_facts(), base.total_facts())
    assert_eq(st.proof_nodes(), base.proof_nodes())
  }
  wb_verify_all_rows_explainable(eng, ["Edge", "Dist"])
}
