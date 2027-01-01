///|
/// Whitebox Stage 8 (`v0.2.0`) lightweight query optimizer & `S1b` shrink hysteresis tests:
/// - `PlanOp::DedupCut`: backward liveness, semi-join pre-check fusion, `width == 0`,
///   `gen` wrap, saturation/circuit-breaker, all 3 soundness iron rules (negative tests),
///   and `enable_provenance=true` bypass / parity
/// - `PlanOp::ProbeIntersectMin`: 2-way symmetric pairing, exact-1-shared-var guard,
///   in-place `IndexRegistry::register` `track_counts` upgrade, `2x` `IndexBudget`
///   charging, staggered lazy `ensure_ready`, dual `EpochWindow` checks, and dual
///   `matched_tids` provenance writes
/// - Paged SoA Min/Max Zone Map: multi-page pruning, `INT64_MIN`/`MAX`, `-0.0`,
///   `overwrite_lat_val` dirtying, `remove_tid` swap/downshift/`tid==last` invalidation,
///   `clear_release`, fallible-op error barrier, `Any`/`Flat<Int>`/`Pair(x, x)` guards
/// - `S1b` `pk_slots` 25% shrink hysteresis (`len <= cap / 4`, `0 -> 0`) + zero-drift
/// - `Engine::fork()` physical zero-aliasing on `bucket_counts` and `zone_maps`

///|
fn count_plan_op_kind(cp : CompiledProgram, kind : String) -> Int32 {
  let mut cnt = 0
  for rule in cp.rules {
    for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
      let ops = rule.branches.unsafe_get(bi).ops
      for oi = 0; oi < ops.length(); oi = oi + 1 {
        let hit = match (kind, ops.unsafe_get(oi)) {
          ("DedupCut", DedupCut(_)) => true
          ("DedupCutPrecheck", DedupCut(precheck_rel_id~, ..)) =>
            precheck_rel_id >= 0
          ("DedupCutZero", DedupCut(live_regs~, ..)) => live_regs.length() == 0
          ("ProbeIntersectMin", ProbeIntersectMin(_)) => true
          ("ZonePred", ScanFull(zone_preds~, ..)) => zone_preds.length() > 0
          _ => false
        }
        if hit {
          cnt += 1
        }
      }
    }
  }
  cnt
}

///|
fn build_andersen_small_program(n_objs : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel AddrOf(v: Int, o: Int).\n")
  buf.write_string("rel Copy(dst: Int, src: Int).\n")
  buf.write_string("rel Store(ptr: Int, src: Int).\n")
  buf.write_string("rel Load(dst: Int, ptr: Int).\n")
  buf.write_string("rel Pts(v: Int, o: Int).\n")
  for o = 1; o <= n_objs; o = o + 1 {
    buf.write_string("AddrOf(0, \{o}).\n")
  }
  buf.write_string("AddrOf(1, 9001).\n")
  buf.write_string("AddrOf(2, 9002).\n")
  for k = 3; k < 10; k = k + 1 {
    buf.write_string("Copy(\{k}, 0).\n")
  }
  buf.write_string("Store(0, 1).\n")
  buf.write_string("Store(2, 1).\n")
  for k = 10; k < 17; k = k + 1 {
    buf.write_string("Load(\{k}, 0).\n")
  }
  buf.write_string("Pts(v, o) :- AddrOf(v, o).\n")
  buf.write_string("Pts(dst, o) :- Copy(dst, src), Pts(src, o).\n")
  buf.write_string("Pts(o1, o2) :- Store(p, q), Pts(p, o1), Pts(q, o2).\n")
  buf.write_string("Pts(dst, o2) :- Load(dst, p), Pts(p, o1), Pts(o1, o2).\n")
  buf.to_string()
}

///|
test "stage8: DedupCut triggers on Andersen hub with precheck and matches RefOracle & provenance" {
  let src = build_andersen_small_program(30)
  let eng = Engine::new()
  eng.load_program(src)
  let cp = eng.compiled.unwrap()
  assert_true(count_plan_op_kind(cp, "DedupCut") >= 6)
  assert_true(count_plan_op_kind(cp, "DedupCutPrecheck") >= 6)
  ignore(eng.run())

  // Compare against provenance-enabled engine (DedupCut bypassed)
  let eng_p = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng_p.load_program(src)
  ignore(eng_p.run())
  assert_eq(eng.query("Pts"), eng_p.query("Pts"))

  // Compare against clean-room RefOracle
  let oracle = new_ref_oracle()
  oracle.load_program(src)
  ignore(oracle.run())
  assert_eq(eng.query("Pts"), oracle.query("Pts"))

  // Provenance explain on Load-derived fact succeeds cleanly
  let dag = eng_p.explain("Pts", [Int(10L), Int(9001L)]).unwrap().stringify()
  assert_true(dag.contains("\"RuleDerivation\""))
}

///|
test "stage8: DedupSet width=0, gen wrap, soft-cap saturation, and 0%-hit circuit breaker" {
  // 1. Width-0 fast path & generation wrap at 0x7FFF_FFFF
  let ds0 = new_dedup_set(0, 1024)
  ds0.reset_generation()
  let regs : FixedArray[ValId] = [pack_inline_int(1L), pack_inline_int(2L)]
  let empty_lr : FixedArray[Int32] = []
  assert_eq(ds0.seen_or_insert(regs, empty_lr), false)
  assert_eq(ds0.seen_or_insert(regs, empty_lr), true)
  ds0.gen = 0x7FFF_FFFF
  ds0.reset_generation()
  assert_eq(ds0.gen, 1)
  assert_eq(ds0.seen_or_insert(regs, empty_lr), false)
  assert_eq(ds0.seen_or_insert(regs, empty_lr), true)

  // 2. Width-1 wrap & rehash active-gen-only
  let ds1 = new_dedup_set(1, 200)
  let lr1 : FixedArray[Int32] = [0]
  ds1.reset_generation()
  // Soft cap with max_index_entries=200 => max_cap=64 (fits 47 entries before saturating)
  for i = 0; i < 60; i = i + 1 {
    regs.unsafe_set(0, pack_inline_int(i.to_int64()))
    ignore(ds1.seen_or_insert(regs, lr1))
  }
  assert_true(ds1.saturated)
  // Once saturated, returns false gracefully without erroring
  regs.unsafe_set(0, pack_inline_int(0L))
  assert_eq(ds1.seen_or_insert(regs, lr1), false)
  // Generation wrap resets saturation & clears both gens and pc_gens cleanly
  ds1.ensure_pc_tables()
  ds1.pc_gens.unsafe_set(0, 0x7FFF_FFFF)
  ds1.pc_vals.push(pack_inline_int(7L))
  ds1.gen = 0x7FFF_FFFF
  ds1.reset_generation()
  assert_eq(ds1.gen, 1)
  assert_eq(ds1.saturated, false)
  assert_eq(ds1.pc_gens.unsafe_get(0), 0)
  assert_eq(ds1.pc_vals.length(), 0)
  assert_eq(ds1.seen_or_insert(regs, lr1), false)
  assert_eq(ds1.seen_or_insert(regs, lr1), true)

  // 3. Adaptive 0%-hit circuit breaker at cap >= 16_384
  let ds_cb = new_dedup_set(1, 4_000_000)
  ds_cb.reset_generation()
  for i = 0; i < 13_000; i = i + 1 {
    regs.unsafe_set(0, pack_inline_int(i.to_int64()))
    assert_eq(ds_cb.seen_or_insert(regs, lr1), false)
  }
  assert_true(ds_cb.saturated)
  assert_eq(ds_cb.cap, 16_384)

  // 4. End-to-end width=0 DedupCut in a 0-arity rule
  let src0 =
    #|rel A(x: Int).
    #|rel B(y: Int).
    #|rel Ok().
    #|A(1). A(2). A(3). B(10). B(20).
    #|Ok() :- A(x), B(y).
  let eng = Engine::new()
  eng.load_program(src0)
  assert_true(count_plan_op_kind(eng.compiled.unwrap(), "DedupCutZero") >= 1)
  ignore(eng.run())
  assert_eq(eng.query("Ok"), [[]])

  // 5. Standalone `ScanFull -> DedupCut(precheck_rel_id >= 0) -> ProbeIndex` on cold unbuilt index
  let src_sa =
    #|rel A(x: Int, y: Int).
    #|rel B(y: Int, z: Int).
    #|rel Out(z: Int).
    #|A(1, 10). A(2, 10). A(3, 99). B(10, 100). B(10, 200).
    #|Out(z) :- A(x, y), B(y, z).
  let eng_sa = Engine::new()
  eng_sa.load_program(src_sa)
  // Branch 0 drives `A(x, y)` (ScanFull), `x` dies immediately -> standalone DedupCut with cold precheck on `B[y]`!
  let sa_br0 = eng_sa.compiled.unwrap().rules[0].branches[0].ops
  assert_true(sa_br0[0] is ScanFull(_))
  assert_true(sa_br0[1] is DedupCut(precheck_rel_id=1, ..))
  assert_true(sa_br0[2] is ProbeIndex(_))
  ignore(eng_sa.run())
  assert_eq(eng_sa.query("Out"), [[Int(100L)], [Int(200L)]])
}

///|
/// Negative soundness tests for all 3 `DedupCut` Iron Rules (kills S8-M1, S8-M2, S8-M3).
test "stage8: DedupCut iron rules forbid Custom head, Agg suffix, and fallible suffixes" {
  // Iron Rule 1 (kills S8-M1): Custom lattice head MUST NOT emit DedupCut
  let eng_c = Engine::new()
  eng_c.register_lattice(
    "BitOr",
    LatticeOps::new(join=(a, b) => {
      match (a, b) {
        (Int(x), Int(y)) => Int(x | y)
        _ => raise DatalogError::type_mismatch("expected Int")
      }
    }),
  )
  eng_c.register_fn("mk_bit", 1, is_monotone=false, args => args[0])
  eng_c.load_program(
    (
      #|rel A(x: Int, y: Int).
      #|rel B(y: Int, z: Int).
      #|lat Out(x: Int; mask: BitOr).
      #|A(1, 10). A(1, 20). B(10, 4). B(20, 4).
      #|Out(x; mk_bit(z)) :- A(x, y), B(y, z).
    ),
  )
  assert_eq(count_plan_op_kind(eng_c.compiled.unwrap(), "DedupCut"), 0)
  // Even without custom_fn in EmitHead (pure Var of Custom type), Custom head forbids DedupCut!
  let eng_c2 = Engine::new()
  eng_c2.register_lattice(
    "BitOr",
    LatticeOps::new(join=(a, b) => {
      match (a, b) {
        (Int(x), Int(y)) => Int(x | y)
        _ => raise DatalogError::type_mismatch("expected Int")
      }
    }),
  )
  eng_c2.load_program(
    (
      #|rel A(x: Int, y: Int).
      #|rel B(y: Int, k: Int).
      #|lat Src(k: Int; m: BitOr).
      #|lat Out(x: Int; m: BitOr).
      #|A(1, 10). A(1, 20). B(10, 5). B(20, 5).
      #|Out(x; m) :- A(x, y), B(y, k), Src(k; m).
    ),
  )
  ignore(eng_c2.add_fact("Src", [Int(5L), Int(3L)]))
  assert_eq(count_plan_op_kind(eng_c2.compiled.unwrap(), "DedupCut"), 0)
  ignore(eng_c2.run())
  assert_eq(eng_c2.query("Out"), [[Int(1L), Int(3L)]])

  // Iron Rule 2 (kills S8-M2): Agg in suffix MUST NOT emit DedupCut
  let eng_agg = Engine::new()
  eng_agg.load_program(
    (
      #|rel A(x: Int, y: Int).
      #|rel B(y: Int, z: Int).
      #|rel C(z: Int, w: Int).
      #|rel D(z: Int, v: Int).
      #|rel Out(x: Int, w: Int, cnt: Int).
      #|A(1, 10). A(1, 20). B(10, 5). B(20, 5). C(5, 99). D(5, 1). D(5, 2).
      #|Out(x, w, n) :- A(x, y), B(y, z), C(z, w), let n = agg count() over D(z, _).
    ),
  )
  assert_eq(count_plan_op_kind(eng_agg.compiled.unwrap(), "DedupCut"), 0)
  ignore(eng_agg.run())
  assert_eq(eng_agg.query("Out"), [[Int(1L), Int(99L), Int(2L)]])

  // Iron Rule 3a (kills S8-M3): Filter(Var(Any)) MUST NOT emit DedupCut and MUST raise TypeMismatch
  let eng_anyf = Engine::new()
  eng_anyf.load_program(
    (
      #|rel A(x: Int, y: Int).
      #|rel B(y: Int, f: Any).
      #|rel C(x: Int).
      #|rel Out(x: Int).
      #|A(1, 10). A(1, 20). B(10, true). B(20, "not-a-bool"). C(1).
      #|Out(x) :- A(x, y), B(y, f), C(x), f.
    ),
  )
  assert_eq(count_plan_op_kind(eng_anyf.compiled.unwrap(), "DedupCut"), 0)
  let err_anyf = try {
    ignore(eng_anyf.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_anyf, Some(TypeMismatch))

  // Iron Rule 3b (kills S8-M3): Division in suffix MUST NOT emit DedupCut and MUST raise DivisionByZero
  let eng_div = Engine::new()
  eng_div.load_program(
    (
      #|rel A(x: Int, y: Int).
      #|rel B(y: Int, z: Int).
      #|rel C(z: Int, d: Int).
      #|rel Out(x: Int, q: Int).
      #|A(1, 10). A(1, 20). B(10, 5). B(20, 5). C(5, 0).
      #|Out(x, q) :- A(x, y), B(y, z), C(z, d), let q = 10 / d.
    ),
  )
  assert_eq(count_plan_op_kind(eng_div.compiled.unwrap(), "DedupCut"), 0)
  let err_div = try {
    ignore(eng_div.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_div, Some(DivisionByZero))

  // Iron Rule 3c (kills S8-M3): Any -> Int head coercion MUST NOT emit DedupCut and MUST raise TypeMismatch
  let eng_head = Engine::new()
  eng_head.load_program(
    (
      #|rel A(x: Any, y: Int).
      #|rel B(y: Int, z: Int).
      #|rel C(z: Int).
      #|rel Out(x: Int).
      #|A("oops", 10). A("oops", 20). B(10, 5). B(20, 5). C(5).
      #|Out(x) :- A(x, y), B(y, z), C(z).
    ),
  )
  assert_eq(count_plan_op_kind(eng_head.compiled.unwrap(), "DedupCut"), 0)
  let err_head = try {
    ignore(eng_head.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_head, Some(TypeMismatch))

  // Iron Rule 3d: Custom fn in suffix MUST NOT emit DedupCut
  let eng_cfn = Engine::new()
  eng_cfn.register_fn("id_int", 1, is_monotone=false, args => args[0])
  eng_cfn.load_program(
    (
      #|rel A(x: Int, y: Int).
      #|rel B(y: Int, z: Int).
      #|rel C(z: Int).
      #|rel Out(x: Int).
      #|A(1, 10). A(1, 20). B(10, 5). B(20, 5). C(5).
      #|Out(id_int(x)) :- A(x, y), B(y, z), C(z).
    ),
  )
  assert_eq(count_plan_op_kind(eng_cfn.compiled.unwrap(), "DedupCut"), 0)
}

///|
test "stage8: ProbeIntersectMin pairing, track_counts in-place upgrade, 2x budget, and provenance" {
  // Rule 0 registers `E[u]` with track_counts=false; Rule 1 uses `E[u]` in triangle ProbeIntersectMin ->
  // IndexRegistry::register MUST upgrade `E[u]` in place to `track_counts=true`!
  let src =
    #|rel Seed(x: Int).
    #|rel E(u: Int, v: Int).
    #|rel Out1(x: Int, v: Int).
    #|rel Tri(x: Int, y: Int, z: Int).
    #|Seed(0).
    #|E(0, 1). E(0, 2). E(0, 3). E(0, 4). E(0, 5).
    #|E(1, 2). E(2, 3). E(1, 3). E(4, 5). E(5, 1).
    #|Out1(x, v) :- Seed(x), E(x, v).
    #|Tri(x, y, z) :- E(x, y), E(y, z), E(x, z).
  let eng = Engine::new()
  eng.load_program(src)
  let cp = eng.compiled.unwrap()
  assert_true(count_plan_op_kind(cp, "ProbeIntersectMin") >= 1)
  let e_id = eng.name_to_id["E"]
  // Single deduplicated index on E[u] upgraded to track_counts=true
  let mut found_tracked = false
  for idx in eng.tables[e_id].indexes {
    if idx.track_counts {
      found_tracked = true
    }
  }
  assert_true(found_tracked)

  let st = eng.run()
  // Verify bucket_counts allocated and accurately charged in IndexBudget
  let mut total_charged = 0
  for tbl in eng.tables {
    total_charged += tbl.pk_slots.length()
    for idx in tbl.indexes {
      if idx.track_counts && idx.buckets.length() > 0 {
        assert_eq(idx.bucket_counts.length(), idx.buckets.length())
      }
      total_charged += idx.charged_entries()
    }
  }
  assert_eq(st.index_entries(), total_charged)

  // Parity with RefOracle
  let oracle = new_ref_oracle()
  oracle.load_program(src)
  ignore(oracle.run())
  assert_eq(eng.query("Tri"), oracle.query("Tri"))
  assert_eq(eng.query("Tri").length(), 6)

  // Provenance parity & BOTH matched_tids written across BOTH directions (skewed hub A vs B!)
  let skew_src = StringBuilder()
  skew_src.write_string("rel E(u: Int, v: Int).\n")
  skew_src.write_string("rel Tri(x: Int, y: Int, z: Int).\n")
  // Node 0 has degree 30; Node 1 has degree 2; both share neighbor 2 -> tests A<B and B<A!
  for k = 1; k <= 30; k = k + 1 {
    skew_src.write_string("E(0, \{k}).\n")
  }
  skew_src.write_string("E(1, 2).\nE(1, 3).\nE(2, 0).\n")
  // Also reverse skew: Node 2 has degree 2, Node 0 has degree 30
  skew_src.write_string("Tri(x, y, z) :- E(x, y), E(y, z), E(x, z).\n")
  let eng_sp = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng_sp.load_program(skew_src.to_string())
  ignore(eng_sp.run())
  let eng_sf = Engine::new()
  eng_sf.load_program(skew_src.to_string())
  ignore(eng_sf.run())
  assert_eq(eng_sf.query("Tri"), eng_sp.query("Tri"))
  for row in eng_sp.query("Tri") {
    let dag = eng_sp.explain("Tri", row).unwrap().stringify()
    assert_true(dag.contains("\"RuleDerivation\""))
    assert_true(dag.contains("\"EdbFact\""))
  }

  // Exact-1-shared-unbound-var guard (User Lock 4):
  // On branch 0 (driving `Seed(x, y)`), `A(x, z, w)` and `B(y, z, w)` share 2 unbound vars `{z, w}` ->
  // branch 0 MUST NOT emit `ProbeIntersectMin`!
  let two_shared =
    #|rel Seed(x: Int, y: Int).
    #|rel A(x: Int, z: Int, w: Int).
    #|rel B(y: Int, z: Int, w: Int).
    #|rel Out(x: Int, y: Int, z: Int, w: Int).
    #|Seed(1, 2). A(1, 10, 20). B(2, 10, 20).
    #|Out(x, y, z, w) :- Seed(x, y), A(x, z, w), B(y, z, w).
  let eng_2s = Engine::new()
  eng_2s.load_program(two_shared)
  let br0_ops = eng_2s.compiled.unwrap().rules[0].branches[0].ops
  let mut br0_pim = 0
  for oi = 0; oi < br0_ops.length(); oi = oi + 1 {
    if br0_ops.unsafe_get(oi) is ProbeIntersectMin(_) {
      br0_pim += 1
    }
  }
  assert_eq(br0_pim, 0)
  ignore(eng_2s.run())
  assert_eq(eng_2s.query("Out"), [[Int(1L), Int(2L), Int(10L), Int(20L)]])
}

///|
/// Directly tests `ProbeIntersectMin` `EpochWindow` filtering on BOTH outer & inner
/// sides in both A-first and B-first directions (kills S8-M4 deterministically!).
test "stage8: ProbeIntersectMin enforces EpochWindow on BOTH sides in recursive SCC (kills S8-M4)" {
  let src =
    #|rel Seed(x: Int, y: Int).
    #|rel A(x: Int, z: Int).
    #|rel B(y: Int, z: Int).
    #|rel Out(x: Int, y: Int, z: Int).
    #|Out(x, y, z) :- A(x, z), Seed(x, y), B(y, z).
  let eng = Engine::new()
  eng.load_program(src)
  let cp = eng.compiled.unwrap()
  // Branch 1 drives Seed(x, y) (Delta): A(x, z) is pos_idx 0 (Old), B(y, z) is pos_idx 2 (Total)!
  let br1 = cp.rules[0].branches[1]
  let mut has_pim = false
  for i = 0; i < br1.ops.length(); i = i + 1 {
    if br1.ops[i] is ProbeIntersectMin(_) {
      has_pim = true
    }
  }
  assert_true(has_pim)

  // Seed tables with explicit epochs:
  // Seed(1, 2) @ ep=2; A(1, 10) @ ep=2 (NOT in Old=(0,1]!); B(2, 10) @ ep=1 (in Total=(0,2])
  // Case 1: len(A)=1 <= len(B)=20 -> A is outer (Old), B is inner (Total)
  let seed_id = eng.name_to_id["Seed"]
  let a_id = eng.name_to_id["A"]
  let b_id = eng.name_to_id["B"]
  let out_id = eng.name_to_id["Out"]
  let v1 = pack_inline_int(1L)
  let v2 = pack_inline_int(2L)
  let v10 = pack_inline_int(10L)
  ignore(
    eng.tables[seed_id].insert_new_row([v1, v2], 2, -1, eng.vt, eng.idx_budget),
  )
  ignore(
    eng.tables[a_id].insert_new_row([v1, v10], 2, -1, eng.vt, eng.idx_budget),
  )
  for k = 10; k < 30; k = k + 1 {
    ignore(
      eng.tables[b_id].insert_new_row(
        [v2, pack_inline_int(k.to_int64())],
        1,
        -1,
        eng.vt,
        eng.idx_budget,
      ),
    )
  }
  let staged_out = new_staged_table(eng.tables[out_id])
  let staged_by_rel : Array[StagedTable?] = Array::make(
    eng.tables.length(),
    None,
  )
  staged_by_rel[out_id] = Some(staged_out)
  let rule = cp.rules[0]
  let regs = FixedArray::make(
    rule.var_count + rule.const_vals.length(),
    val_bottom,
  )
  let ctx : EvalCtx = {
    windows: {
      old_win: { lo_excl: 0, hi_incl: 1, use_delta_tids: false, },
      delta_win: { lo_excl: 1, hi_incl: 2, use_delta_tids: false, },
      total_win: { lo_excl: 0, hi_incl: 2, use_delta_tids: false, },
    },
    rule,
    agg_caches: [],
    staged_by_rel,
    staged_list: [staged_out],
    matched_tids: FixedArray::make(rule.pos_count, -1),
    agg_counts: [],
    row_buf: FixedArray::make(3, val_bottom),
    enable_provenance: false,
    isolated_rhs: false,
    dedup_sets: [],
    dedup_base: 0,
    staged_novel: 0,
  }
  eng.exec_ops(br1.ops, 0, regs, ctx)
  // A(1, 10) has ep=2 > old_win.hi_incl(1) -> MUST match 0 rows (tests outer win_out)!
  assert_eq(staged_out.row_count, 0)

  // Case 2: Swap bucket sizes so B is outer (Total, ep=1, len=1) and A is inner (Old, ep=2, len=20)!
  // Now A(1, 10) @ ep=2 is tested as `inner` -> MUST STILL match 0 rows (tests inner win_in)!
  ignore(eng.tables[a_id].clear_release(eng.vt, eng.idx_budget))
  ignore(eng.tables[b_id].clear_release(eng.vt, eng.idx_budget))
  ignore(
    eng.tables[b_id].insert_new_row([v2, v10], 1, -1, eng.vt, eng.idx_budget),
  )
  for k = 10; k < 30; k = k + 1 {
    ignore(
      eng.tables[a_id].insert_new_row(
        [v1, pack_inline_int(k.to_int64())],
        2,
        -1,
        eng.vt,
        eng.idx_budget,
      ),
    )
  }
  eng.exec_ops(br1.ops, 0, regs, ctx)
  assert_eq(staged_out.row_count, 0)
}

///|
test "stage8: ProbeIntersectMin staggered lazy ensure_ready avoids building large side index" {
  // Small(x, z) has 1 row; Big(y, z) has 1,000 rows.
  // Tight max_index_entries holds Big.pk_slots(2048) + Seed.pk_slots(16) + Small.pk_slots(16) +
  // Out.pk_slots(16) + Small[x](16*2 + 16 = 48) = 2144, but NOT Big[y] (2048*2 + 1024 = 5120)!
  let eng = Engine::new(config=EngineConfig::new(max_index_entries=3000))
  eng.load_program(
    (
      #|rel Seed(x: Int, y: Int).
      #|rel Small(x: Int, z: Int).
      #|rel Big(y: Int, z: Int).
      #|rel Out(x: Int, y: Int, z: Int).
      #|Out(x, y, z) :- Seed(x, y), Small(x, z), Big(y, z).
    ),
  )
  assert_true(
    count_plan_op_kind(eng.compiled.unwrap(), "ProbeIntersectMin") >= 1,
  )
  ignore(eng.add_fact("Seed", [Int(1L), Int(2L)]))
  ignore(eng.add_fact("Small", [Int(1L), Int(500L)]))
  for z = 0; z < 1000; z = z + 1 {
    ignore(eng.add_fact("Big", [Int(2L), Int(z.to_int64())]))
  }
  ignore(eng.run())
  assert_eq(eng.query("Out"), [[Int(1L), Int(2L), Int(500L)]])
  // Verify Big's secondary index was NEVER built!
  let big_id = eng.name_to_id["Big"]
  for idx in eng.tables[big_id].indexes {
    assert_eq(idx.buckets.length(), 0)
  }
}

///|
test "stage8: ZoneMap multi-page pruning, overwrite_lat_val dirtying, remove_tid, clear_release, and error barrier" {
  // 1. Multi-page Int & Float range filters + INT64_MIN/MAX + -0.0
  let eng = Engine::new()
  eng.load_program(
    (
      #|rel Items(id: Int, score: Float).
      #|rel Bound(lo: Int, hi: Int).
      #|rel InRange(id: Int).
      #|rel LowFloat(id: Int).
      #|InRange(id) :- Bound(lo, hi), Items(id, _), id >= lo && id <= hi.
      #|LowFloat(id) :- Items(id, s), s < 0.0.
    ),
  )
  assert_true(count_plan_op_kind(eng.compiled.unwrap(), "ZonePred") >= 2)
  ignore(eng.add_fact("Bound", [Int(2500L), Int(2505L)]))
  // 4 pages (3,500 rows): Page 0 [0..1023], Page 1 [1024..2047], Page 2 [2048..3071], Page 3 [3072..3499]
  for i = 0; i < 3500; i = i + 1 {
    let f = if i == 2502 {
      -1.5
    } else if i == 100 {
      -0.0
    } else {
      i.to_double()
    }
    ignore(eng.add_fact("Items", [Int(i.to_int64()), Float(f)]))
  }
  // Also test INT64_MIN and INT64_MAX on Page 3
  ignore(eng.add_fact("Items", [Int(-9223372036854775808L), Float(5.0)]))
  ignore(eng.add_fact("Items", [Int(9223372036854775807L), Float(5.0)]))
  ignore(eng.run())
  assert_eq(eng.query("InRange").length(), 6)
  // `-0.0` canonicalizes to `+0.0`, so NOT `< 0.0`; only id=2502 (`-1.5`) matches!
  assert_eq(eng.query("LowFloat"), [[Int(2502L)]])

  // Verify Pages 0, 1 are excluded by `id >= 2500 && id <= 2505` directly!
  let items_tbl = eng.tables[eng.name_to_id["Items"]]
  let zpreds : FixedArray[ZonePred] = [
    { col: 0, op: ZGe, bound_reg: 0, },
    { col: 0, op: ZLe, bound_reg: 1, },
  ]
  let test_regs : FixedArray[ValId] = [
    pack_inline_int(2500L),
    pack_inline_int(2505L),
  ]
  assert_true(items_tbl.zone_page_excluded(0, zpreds, test_regs, eng.vt))
  assert_true(items_tbl.zone_page_excluded(1, zpreds, test_regs, eng.vt))
  assert_false(items_tbl.zone_page_excluded(2, zpreds, test_regs, eng.vt))

  // 2. remove_tid invalidation (swap tail into Page 0 + tid==last + downshift 1024->256)
  let eng_rm = Engine::new()
  eng_rm.load_program(
    (
      #|rel R(k: Int, v: Int).
      #|rel Small(k: Int, v: Int).
      #|Small(k, v) :- R(k, v), v < 100.
    ),
  )
  // Page 0: k=0..1023 with v=1000..2023; Page 1: k=1024..1099 with v=10..85
  for i = 0; i < 1024; i = i + 1 {
    ignore(
      eng_rm.add_fact("R", [Int(i.to_int64()), Int((1000 + i).to_int64())]),
    )
  }
  for i = 0; i < 76; i = i + 1 {
    ignore(
      eng_rm.add_fact("R", [
        Int((1024 + i).to_int64()),
        Int((10 + i).to_int64()),
      ]),
    )
  }
  ignore(eng_rm.run())
  assert_eq(eng_rm.query("Small").length(), 76)
  // Retract row on Page 0 -> swaps tail row (k=1099, v=85) into Page 0!
  assert_true(eng_rm.retract("R", [Int(5L), Int(1005L)]))
  ignore(eng_rm.run())
  assert_eq(eng_rm.query("Small").length(), 76)
  assert_true(eng_rm.query("Small").contains([Int(1099L), Int(85L)]))
  // Retract rows down to 200 (shrinks Page 1 away & downshifts Page 0 1024->256)
  for i = 200; i < 1024; i = i + 1 {
    ignore(eng_rm.retract("R", [Int(i.to_int64()), Int((1000 + i).to_int64())]))
  }
  for i = 0; i < 75; i = i + 1 {
    ignore(
      eng_rm.retract("R", [Int((1024 + i).to_int64()), Int((10 + i).to_int64())]),
    )
  }
  let r_tbl = eng_rm.tables[eng_rm.name_to_id["R"]]
  match r_tbl.zone_maps[1] {
    Some(IntZone(mins, maxs, valid)) => {
      assert_eq(mins.length(), 1)
      assert_eq(maxs.length(), 1)
      assert_eq(valid.length(), 1)
    }
    _ => abort("expected IntZone on col 1")
  }
  ignore(eng_rm.run())
  assert_eq(eng_rm.query("Small"), [[Int(1099L), Int(85L)]])
  // Now retract the sole remaining small row (which is at tid==5 or swap) & clear_derived
  assert_true(eng_rm.retract("R", [Int(1099L), Int(85L)]))
  ignore(eng_rm.run())
  assert_eq(eng_rm.query("Small").length(), 0)

  // 3. overwrite_lat_val dirtying (kills S8-M5 deterministically!)
  let eng_lat = Engine::new()
  eng_lat.load_program(
    (
      #|lat Score(k: Int; v: Min<Int>).
      #|rel Low(k: Int, v: Int).
      #|Low(k, v) :- Score(k; v), v < 50.
    ),
  )
  assert_true(count_plan_op_kind(eng_lat.compiled.unwrap(), "ZonePred") >= 1)
  // Fill 2 pages with v=100 (Page 0) and v=200 (Page 1)
  for i = 0; i < 1024; i = i + 1 {
    ignore(eng_lat.add_fact("Score", [Int(i.to_int64()), Int(100L)]))
  }
  for i = 1024; i < 1200; i = i + 1 {
    ignore(eng_lat.add_fact("Score", [Int(i.to_int64()), Int(200L)]))
  }
  ignore(eng_lat.run())
  assert_eq(eng_lat.query("Low").length(), 0)
  // Overwrite Score(7; 5) in place on Page 0! Must dirty Page 0's ZoneMap!
  ignore(eng_lat.add_fact("Score", [Int(7L), Int(5L)]))
  ignore(eng_lat.run())
  assert_eq(eng_lat.query("Low"), [[Int(7L), Int(5L)]])
  // clear_derived() clears derived tables' zone maps cleanly
  eng_lat.clear_derived()
  let sc_tbl = eng_lat.tables[eng_lat.name_to_id["Score"]]
  match sc_tbl.zone_maps[1] {
    Some(IntZone(mins, maxs, valid)) => {
      assert_eq(mins.length(), 0)
      assert_eq(maxs.length(), 0)
      assert_eq(valid.length(), 0)
    }
    _ => abort("expected IntZone on Score val col")
  }

  // 4. Error-barrier negative test (kills S8-M6 deterministically!)
  let eng_err = Engine::new()
  eng_err.load_program(
    (
      #|rel Data(d: Int, x: Int).
      #|rel Out(q: Int).
      #|Data(0, 5000).
      #|Out(q) :- Data(d, x), let q = 10 / d, x < 10.
    ),
  )
  // `let q = 10 / d` is fallible and appears before `x < 10` -> MUST NOT attach ZonePred!
  assert_eq(count_plan_op_kind(eng_err.compiled.unwrap(), "ZonePred"), 0)
  let err_div = try {
    ignore(eng_err.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_div, Some(DivisionByZero))

  // 5. Any / Flat<Int> / Pair(x, x) on (Any, Int) safety
  let eng_any = Engine::new()
  eng_any.load_program(
    (
      #|rel Pair(a: Any, b: Int).
      #|lat Flt(k: Int; v: Flat<Int>).
      #|rel Out(x: Int).
      #|Pair(5, 5). Pair("hi", 5). Pair(20, 20).
      #|Out(x) :- Pair(x, x), x < 10.
    ),
  )
  assert_true(eng_any.tables[eng_any.name_to_id["Pair"]].zone_maps[0] is None)
  assert_true(eng_any.tables[eng_any.name_to_id["Flt"]].zone_maps[1] is None)
  ignore(eng_any.run())
  assert_eq(eng_any.query("Out"), [[Int(5L)]])
}

///|
/// Verifies `S1b` `pk_slots` 25% shrink hysteresis + zero-drift gate (kills S8-M7!).
test "stage8: S1b pk_slots 25% shrink hysteresis eliminates 75% boundary thrash (kills S8-M7)" {
  let eng = Engine::new()
  eng.load_program("rel E(k: Int, v: Int).")
  let tbl = eng.tables[eng.name_to_id["E"]]
  for i = 0; i < 1536; i = i + 1 {
    ignore(eng.add_fact("E", [Int(i.to_int64()), Int(1L)]))
  }
  assert_eq(tbl.len, 1536)
  assert_eq(tbl.pk_slots.length(), 4096)

  // Retract 1 row (1536 -> 1535): MUST STAY 4096 (no shrink until <= 1024)!
  assert_true(eng.retract("E", [Int(1535L), Int(1L)]))
  assert_eq(tbl.len, 1535)
  assert_eq(tbl.pk_slots.length(), 4096)

  // Oscillate 1535 <-> 1536 for 200 cycles: zero rehashes, steady-state index_entries == 4096!
  let base_idx = eng.stats().index_entries()
  assert_eq(base_idx, 4096)
  for _c = 0; _c < 200; _c = _c + 1 {
    assert_true(eng.add_fact("E", [Int(1535L), Int(1L)]))
    assert_eq(tbl.pk_slots.length(), 4096)
    assert_true(eng.retract("E", [Int(1535L), Int(1L)]))
    assert_eq(tbl.pk_slots.length(), 4096)
  }
  assert_eq(eng.stats().index_entries(), base_idx)

  // Retract down to 1025 (> 4096/4): still 4096
  for i = 1025; i < 1535; i = i + 1 {
    assert_true(eng.retract("E", [Int(i.to_int64()), Int(1L)]))
  }
  assert_eq(tbl.len, 1025)
  assert_eq(tbl.pk_slots.length(), 4096)

  // Retract 1 more to 1024 (== 4096/4): halves to 2048 and refunds 2048!
  assert_true(eng.retract("E", [Int(1024L), Int(1L)]))
  assert_eq(tbl.len, 1024)
  assert_eq(tbl.pk_slots.length(), 2048)
  assert_eq(eng.stats().index_entries(), 2048)

  // Retract down to 3 (big wave <= 25%): shrinks all the way to canonical 16!
  for i = 3; i < 1024; i = i + 1 {
    assert_true(eng.retract("E", [Int(i.to_int64()), Int(1L)]))
  }
  assert_eq(tbl.len, 3)
  assert_eq(tbl.pk_slots.length(), 16)
  assert_eq(eng.stats().index_entries(), 16)

  // Retract remaining 3 rows -> 0: clears pk_slots & refunds all!
  for i = 0; i < 3; i = i + 1 {
    assert_true(eng.retract("E", [Int(i.to_int64()), Int(1L)]))
  }
  assert_eq(tbl.len, 0)
  assert_eq(tbl.pk_slots.length(), 0)
  assert_eq(eng.stats().index_entries(), 0)
  assert_eq(eng.vt.ext_arena_cells, 0)
}

///|
test "stage8: Engine::fork deep-clones bucket_counts and zone_maps with zero aliasing" {
  let eng = Engine::new()
  eng.load_program(
    (
      #|rel E(u: Int, v: Int).
      #|rel Tri(x: Int, y: Int, z: Int).
      #|lat Score(k: Int; v: Min<Int>).
      #|rel Low(k: Int, v: Int).
      #|Tri(x, y, z) :- E(x, y), E(y, z), E(x, z).
      #|Low(k, v) :- Score(k; v), v < 50.
    ),
  )
  ignore(eng.add_fact("E", [Int(0L), Int(1L)]))
  ignore(eng.add_fact("E", [Int(1L), Int(2L)]))
  ignore(eng.add_fact("E", [Int(0L), Int(2L)]))
  for i = 0; i < 1050; i = i + 1 {
    ignore(eng.add_fact("Score", [Int(i.to_int64()), Int(100L)]))
  }
  ignore(eng.run())
  let e_id = eng.name_to_id["E"]
  let sc_id = eng.name_to_id["Score"]
  let parent_bc_snap = eng.tables[e_id].indexes[0].bucket_counts.copy()
  let parent_stats = eng.stats()
  assert_true(parent_bc_snap.length() > 0)

  let child = eng.fork()
  // Mutate child heavily: add triangle edges, overwrite Score on Page 0, retract, clear_derived
  for i = 10; i < 40; i = i + 1 {
    ignore(child.add_fact("E", [Int(0L), Int(i.to_int64())]))
  }
  ignore(child.add_fact("Score", [Int(3L), Int(10L)]))
  ignore(child.run())
  assert_eq(child.query("Low"), [[Int(3L), Int(10L)]])
  child.clear_derived()

  // Parent bucket_counts, zone_maps, stats, and queries MUST remain 100% untouched!
  assert_eq(eng.tables[e_id].indexes[0].bucket_counts, parent_bc_snap)
  match eng.tables[sc_id].zone_maps[1] {
    Some(IntZone(mins, maxs, valid)) => {
      assert_eq(valid.length(), 2)
      assert_true(valid[0])
      assert_eq(mins[0], 100L)
      assert_eq(maxs[0], 100L)
    }
    _ => abort("expected IntZone on parent Score")
  }
  assert_eq(eng.stats().total_facts(), parent_stats.total_facts())
  assert_eq(eng.stats().index_entries(), parent_stats.index_entries())
  assert_eq(eng.stats().arena_cells(), parent_stats.arena_cells())
  assert_eq(eng.stats().proof_nodes(), parent_stats.proof_nodes())
  assert_eq(eng.query("Low").length(), 0)
  assert_eq(eng.query("Tri"), [[Int(0L), Int(1L), Int(2L)]])
}

///|
test "stage8: 20-round zero-drift gate (big wave exact equality + 75% boundary hysteresis steady-state)" {
  // Part A: Big wave (3 -> 1,203 -> 3) with enable_provenance=true: strict equality across 20 rounds
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel E(u: Int, v: Int).
      #|rel Tri(x: Int, y: Int, z: Int).
      #|E(0, 1). E(1, 2). E(0, 2).
      #|Tri(x, y, z) :- E(x, y), E(y, z), E(x, z).
    ),
  )
  ignore(eng.run())
  let base_idx = eng.stats().index_entries()
  let base_arena = eng.stats().arena_cells()
  let base_proof = eng.stats().proof_nodes()
  for _r = 0; _r < 20; _r = _r + 1 {
    for k = 100; k < 1300; k = k + 1 {
      ignore(eng.add_fact("E", [Int(k.to_int64()), Int((k + 1).to_int64())]))
    }
    ignore(eng.run())
    for k = 100; k < 1300; k = k + 1 {
      ignore(eng.retract("E", [Int(k.to_int64()), Int((k + 1).to_int64())]))
    }
    ignore(eng.run())
    assert_eq(eng.stats().index_entries(), base_idx)
    assert_eq(eng.stats().arena_cells(), base_arena)
    assert_eq(eng.stats().proof_nodes(), base_proof)
  }

  // Part B: 75% boundary oscillation (1,535 <-> 1,536) across 20 rounds: <= 2x hysteresis & 0 drift!
  let eng_h = Engine::new()
  eng_h.load_program("rel E(k: Int, v: Int).")
  for i = 0; i < 1535; i = i + 1 {
    ignore(eng_h.add_fact("E", [Int(i.to_int64()), Int(1L)]))
  }
  let pre_idx = eng_h.stats().index_entries() // 2048
  assert_eq(pre_idx, 2048)
  let mut steady_idx = 0
  for r = 0; r < 20; r = r + 1 {
    assert_true(eng_h.add_fact("E", [Int(1535L), Int(1L)]))
    assert_true(eng_h.retract("E", [Int(1535L), Int(1L)]))
    let cur_idx = eng_h.stats().index_entries()
    assert_true(cur_idx <= pre_idx * 2)
    if r == 0 {
      steady_idx = cur_idx
    } else {
      assert_eq(cur_idx, steady_idx)
    }
  }
}
