///|
/// Stage 4 Whitebox Verification Suite:
/// - 100U VbC `Engine` vs clean-room `RefOracle` differential + full state-machine sequence
/// - 10% Adversarial `ErrorKind` parity & `aborted -> retract -> clear_derived -> run` recovery
/// - 8 explicit Red-Team Counterexamples + M1-M14 mutation killers
/// - All 6 Wasm32 hard resource budgets + 20-round zero-drift index/fact leak gate
/// - 3 O(N^2)-guard smoke tests (2,000-row skewed Hub, incremental locality, index dedup)

///|
fn make_engine_thresh_ops() -> LatticeOps {
  LatticeOps::new(
    join=(a, b) => {
      let ia = oracle_to_lattice_interval(a)
      let ib = oracle_to_lattice_interval(b)
      oracle_from_lattice_interval(@lattice.Lattice::join(ia, ib))
    },
    widen=(old, joined) => {
      match joined {
        Interval(lo=Some(l), hi=Some(h)) if h - l > 12L =>
          Interval(lo=None, hi=None)
        _ => {
          let ia = oracle_to_lattice_interval(old)
          let ib = oracle_to_lattice_interval(joined)
          oracle_from_lattice_interval(@lattice.WideningLattice::widen(ia, ib))
        }
      }
    },
  )
}

///|
fn build_engine_for_vbc(
  p : VbcProgram,
  widen_delay~ : Int32 = 3,
) -> Engine raise DatalogError {
  let eng = Engine::new(config=EngineConfig::new(widen_delay~))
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
fn assert_engine_matches_oracle(
  eng : Engine,
  o : RefOracle,
  rels : Array[String],
) -> Unit raise {
  for r in rels {
    assert_eq(eng.query(r), o.query(r))
  }
}

///|
/// Exit Gate Dim 2 (90% Safe Convergent Corpus, count=100U):
/// Full differential Engine vs clean-room RefOracle across all 12 VbC families
/// + complete state-machine lifecycle (`load -> run -> add_fact -> run -> retract -> run
/// -> invalid_load -> load_extra_rule -> run -> retract_key -> clear_derived -> run`).
test "Stage 4 Exit Gate Dim 2: 100U VbC Engine vs RefOracle differential & state-machine" {
  let rng = @splitmix.RandomState(seed=0x5EED_4040_CAFE_BABEUL)
  let total = 100
  let mut abort_count = 0
  let mut multi_round_count = 0
  let mut widening_count = 0

  for i = 0; i < total; i = i + 1 {
    let p = gen_vbc_program(i, rng)
    let src = render_vbc(p)
    let eng = build_engine_for_vbc(p)
    let o = build_oracle_for_vbc(p)

    let o_stats = try {
      o.load_program(src)
      o.run()
    } catch {
      _ => {
        abort_count += 1
        continue
      }
    }
    let e_stats = try {
      eng.load_program(src)
      eng.run()
    } catch {
      _ => {
        abort_count += 1
        continue
      }
    }

    assert_false(eng.is_aborted())
    assert_eq(e_stats.total_facts(), o_stats.total_facts)
    assert_true(e_stats.total_facts() > 0)
    assert_engine_matches_oracle(eng, o, p.query_rels)

    if o_stats.max_stratum_rounds >= 2 {
      multi_round_count += 1
    }
    if e_stats.widening_applied() > 0 {
      widening_count += 1
    }

    // State-machine step 1 & 2: add_fact -> run -> retract -> run
    if p.retract_probe is Some((rel_name, probe_tup)) {
      let added_o = o.add_fact(rel_name, probe_tup)
      let added_e = eng.add_fact(rel_name, probe_tup)
      assert_eq(added_e, added_o)
      ignore(o.run())
      ignore(eng.run())
      assert_engine_matches_oracle(eng, o, p.query_rels)

      let ret_o = o.retract(rel_name, probe_tup)
      let ret_e = eng.retract(rel_name, probe_tup)
      assert_eq(ret_e, ret_o)
      ignore(o.run())
      ignore(eng.run())
      assert_engine_matches_oracle(eng, o, p.query_rels)
    }

    // State-machine step 3: invalid load_program MUST roll back cleanly without setting aborted
    let bad_err = try {
      eng.load_program("rel __BadTmp(x: Int). __BadTmp(1 / 0).")
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(bad_err, Some(DivisionByZero))
    assert_false(eng.is_aborted())

    // State-machine step 4: incremental load_program adding new relation/rule (SCC merge on family 0)
    if i % 12 == 0 {
      let extra_src = "rel __Mirror(u: Int, v: Int). __Mirror(u, v) :- Edge(u, v, _)."
      o.load_program(extra_src)
      eng.load_program(extra_src)
      ignore(o.run())
      ignore(eng.run())
      assert_engine_matches_oracle(eng, o, p.query_rels)
      assert_eq(eng.query("__Mirror"), o.query("__Mirror"))
      // State-machine step 5: retract_key on live edge key + run
      let rk_o = o.retract_key("Edge", [Int(0L), Int(1L), Int(1L)])
      let rk_e = eng.retract_key("Edge", [Int(0L), Int(1L), Int(1L)])
      assert_eq(rk_e, rk_o)
      ignore(o.run())
      ignore(eng.run())
      assert_engine_matches_oracle(eng, o, p.query_rels)
    }

    // State-machine step 6: clear_derived -> run MUST match fresh RefOracle
    eng.clear_derived()
    ignore(eng.run())
    assert_engine_matches_oracle(eng, o, p.query_rels)
  }

  // Hard non-negotiable telemetry gates
  assert_eq(abort_count, 0)
  assert_true(multi_round_count >= 40)
  assert_true(widening_count >= 15)
}

///|
fn expect_engine_err(src : String) -> ErrorKind? {
  try {
    let eng = Engine::new()
    eng.load_program(src)
    ignore(eng.run())
    None
  } catch {
    e => Some(e.kind())
  }
}

///|
/// Exit Gate Dim 2 (10% Adversarial Corpus): 100% ErrorKind parity with RefOracle,
/// `aborted` lock enforcement, `retract -> clear_derived -> run` recovery, and `NaN` rollback.
test "Stage 4 Exit Gate Dim 2: adversarial ErrorKind parity & aborted recovery" {
  let cases : Array[(String, ErrorKind)] = [
    ("rel A(x: Int). rel B(y: Int). A(0). B(10 / x) :- A(x).", DivisionByZero),
    ("rel A(x: Int). rel B(y: Int). A(0). B(10 % x) :- A(x).", DivisionByZero),
    (
      "rel A(x: Int). rel B(y: Int). A(-9223372036854775808). B(x / -1) :- A(x).",
      IntegerOverflow,
    ),
    (
      "rel A(x: Int). rel B(y: Int). A(-9223372036854775808). B(x % -1) :- A(x).",
      IntegerOverflow,
    ),
    (
      "rel A(x: Int). rel B(y: Int). A(9223372036854775807). B(x + 1) :- A(x).",
      IntegerOverflow,
    ),
    (
      "rel A(x: Int). rel B(y: Int). A(-9223372036854775808). B(abs(x)) :- A(x).",
      IntegerOverflow,
    ),
    (
      "rel A(x: Float). rel B(y: Float). A(1.0e308). B(x + x) :- A(x).",
      FloatNonFinite,
    ),
    (
      "rel A(x: Float). rel B(y: Int). A(9223372036854775808.0). B(to_int(x)) :- A(x).",
      IntegerOverflow,
    ),
    (
      "rel R(k: Int, v: Any). rel S(s: Any). R(1, 10). R(2, \"oops\"). S(s) :- let s = agg sum(v) over R(_, v).",
      TypeMismatch,
    ),
    (
      "rel R(v: Any). lat F(k: Str; c: Flat<Any>). R(\"oops\"). F(\"a\"; flat_mul(v, 0)) :- R(v).",
      TypeMismatch,
    ),
  ]
  for c in cases {
    let (src, expected) = c
    assert_eq(expect_engine_err(src), Some(expected))
    assert_eq(expect_oracle_err(src), Some(expected))
  }

  // Non-extensive custom widen raises InvalidLatticeResult on both Engine & RefOracle
  let eng_bw = Engine::new(config=EngineConfig::new(widen_delay=0))
  eng_bw.register_lattice(
    "BrokenW",
    LatticeOps::new(
      join=(a, b) => {
        match (a, b) {
          (Int(x), Int(y)) => Int(if x > y { x } else { y })
          _ => raise DatalogError::type_mismatch("int")
        }
      },
      widen=(_, _) => Int(0L),
    ),
  )
  eng_bw.register_fn("bw_mk", 1, args => args[0])
  eng_bw.register_fn("bw_inc", 1, is_monotone=true, args => {
    match args[0] {
      Int(x) => Int(x + 1L)
      _ => raise DatalogError::type_mismatch("int")
    }
  })
  eng_bw.load_program(
    "lat B(k: Str; v: BrokenW). B(\"a\"; bw_mk(1)). B(\"a\"; bw_inc(v)) :- B(\"a\"; v).",
  )
  let bw_err = try {
    ignore(eng_bw.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(bw_err, Some(InvalidLatticeResult))
  assert_true(eng_bw.is_aborted())

  // Full aborted lock -> retract bad fact -> clear_derived -> run recovery (kills M8 & M14!)
  let eng = Engine::new()
  eng.load_program(
    (
      #|rel Num(k: Str, d: Int).
      #|rel Out(k: Str, q: Int, tag: Str).
      #|Num("good", 2).
      #|Num("bad", 0).
      #|Out(k, 10 / d, str_concat("tag_", k)) :- Num(k, d).
    ),
  )
  let run_err = try {
    ignore(eng.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(run_err, Some(DivisionByZero))
  assert_true(eng.is_aborted())
  // Aborted lock blocks query, query_rows, add_fact, load_program, run
  let q_err = try {
    ignore(eng.query("Out"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(q_err, Some(EngineAborted))
  let add_err = try {
    ignore(eng.add_fact("Num", [Str("z"), Int(5L)]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(add_err, Some(EngineAborted))
  // Retract IS allowed while aborted; removes bad fact, clear_derived unlocks & rolls back temp ValTable strings!
  assert_true(eng.retract("Num", [Str("bad"), Int(0L)]))
  eng.clear_derived()
  assert_false(eng.is_aborted())
  // Re-interning strings that were rolled back in ValTable works cleanly (kills M14!)
  assert_true(eng.add_fact("Num", [Str("tag_good"), Int(5L)]))
  ignore(eng.run())
  assert_eq(eng.query("Out"), [
    [Str("good"), Int(5L), Str("tag_good")],
    [Str("tag_good"), Int(2L), Str("tag_tag_good")],
  ])

  // add_fact with NaN rolls back ValTable cleanly without leaking string_bytes or setting aborted
  let eng_nan = Engine::new()
  eng_nan.load_program("rel F(k: Str, x: Float).")
  let before_cells = eng_nan.stats().arena_cells()
  let before_bytes = eng_nan.stats().string_bytes()
  let nan_add = try {
    ignore(eng_nan.add_fact("F", [Str("never_leak_me"), Float(0.0 / 0.0)]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(nan_add, Some(FloatNonFinite))
  assert_false(eng_nan.is_aborted())
  assert_eq(eng_nan.stats().arena_cells(), before_cells)
  assert_eq(eng_nan.stats().string_bytes(), before_bytes)
  // retract with NaN MUST still raise FloatNonFinite even when earlier col is absent
  let nan_ret = try {
    ignore(eng_nan.retract("F", [Str("absent_key"), Float(0.0 / 0.0)]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(nan_ret, Some(FloatNonFinite))
}

///|
/// Exit Gate Dim 3: Explicit independent regression tests for all 8 Red-Team Counterexamples.
test "Stage 4 Exit Gate Dim 3: 8 Red-Team counterexamples (RT1-RT8)" {
  // RT-1: Threshold-widening Custom lattice receives `widen(old, joined)` (NOT `widen(old, pending)`)
  let eng1 = Engine::new(config=EngineConfig::new(widen_delay=1))
  let o1 = new_ref_oracle(widen_delay=1)
  let t_ops_e = LatticeOps::new(
    join=(a, b) => {
      oracle_from_lattice_interval(
        @lattice.Lattice::join(
          oracle_to_lattice_interval(a),
          oracle_to_lattice_interval(b),
        ),
      )
    },
    widen=(old, joined) => {
      match joined {
        Interval(lo=Some(l), hi=Some(h)) if h - l > 10L =>
          Interval(lo=None, hi=None)
        _ =>
          oracle_from_lattice_interval(
            @lattice.WideningLattice::widen(
              oracle_to_lattice_interval(old),
              oracle_to_lattice_interval(joined),
            ),
          )
      }
    },
  )
  let t_ops_o : OracleLatticeOps = {
    join: (a, b) => {
      oracle_from_lattice_interval(
        @lattice.Lattice::join(
          oracle_to_lattice_interval(a),
          oracle_to_lattice_interval(b),
        ),
      )
    },
    leq: None,
    widen: Some((old, joined) => {
      match joined {
        Interval(lo=Some(l), hi=Some(h)) if h - l > 10L =>
          Interval(lo=None, hi=None)
        _ =>
          oracle_from_lattice_interval(
            @lattice.WideningLattice::widen(
              oracle_to_lattice_interval(old),
              oracle_to_lattice_interval(joined),
            ),
          )
      }
    }),
    narrow: None,
  }
  eng1.register_lattice("TIv", t_ops_e)
  o1.register_lattice("TIv", t_ops_o)
  eng1.register_fn("t_iv", 2, args => {
    match (args[0], args[1]) {
      (Int(l), Int(h)) => Interval(lo=Some(l), hi=Some(h))
      _ => raise DatalogError::type_mismatch("int")
    }
  })
  o1.register_fn("t_iv", 2, args => {
    match (args[0], args[1]) {
      (Int(l), Int(h)) => Interval(lo=Some(l), hi=Some(h))
      _ => raise DatalogError::type_mismatch("int")
    }
  })
  eng1.register_fn("t_add", 2, is_monotone=true, args => {
    match args[1] {
      Int(d) =>
        oracle_iv_arith("iv_add", args[0], Interval(lo=Some(d), hi=Some(d)))
      _ => raise DatalogError::type_mismatch("int")
    }
  })
  o1.register_fn("t_add", 2, args => {
    match args[1] {
      Int(d) =>
        oracle_iv_arith("iv_add", args[0], Interval(lo=Some(d), hi=Some(d)))
      _ => raise DatalogError::type_mismatch("int")
    }
  })
  let rt1_src =
    #|lat T(k: Str; v: TIv).
    #|T("x"; t_iv(0, 4)).
    #|T("x"; t_add(v, 4)) :- T("x"; v).
  eng1.load_program(rt1_src)
  o1.load_program(rt1_src)
  ignore(eng1.run())
  ignore(o1.run())
  assert_eq(eng1.query("T"), o1.query("T"))
  assert_eq(eng1.query("T"), [[Str("x"), Interval(lo=None, hi=None)]])

  // RT-2: Unified Round 1 (mixed EDB + base rule + recursive rule, kills M1!)
  let rt2_src =
    #|rel Seed(k: Str, a: Int, b: Int).
    #|lat Iv(k: Str; v: Interval).
    #|Seed("x", 0, 1).
    #|Iv("x"; iv(0, 0)).
    #|Iv(k; iv(a, b)) :- Seed(k, a, b).
    #|Iv(k; iv_add(v, iv(1, 1))) :- Iv(k; v), iv_lo_le(v, 10), iv_hi_ge(v, 0).
  let eng2 = Engine::new(config=EngineConfig::new(widen_delay=1))
  let o2 = new_ref_oracle(widen_delay=1)
  eng2.load_program(rt2_src)
  o2.load_program(rt2_src)
  ignore(eng2.run())
  ignore(o2.run())
  assert_eq(eng2.query("Iv"), o2.query("Iv"))
  // Also test RT-2 incremental add_fact driving existing I_0 on Round 1 (kills M1!)
  let rt2b_src =
    #|rel E(u: Int, v: Int).
    #|rel Reach(u: Int, v: Int).
    #|E(0, 1). E(2, 3).
    #|Reach(u, v) :- E(u, v).
    #|Reach(u, w) :- Reach(u, v), E(v, w).
  let eng2b = Engine::new()
  let o2b = new_ref_oracle()
  eng2b.load_program(rt2b_src)
  o2b.load_program(rt2b_src)
  ignore(eng2b.run())
  ignore(o2b.run())
  assert_eq(eng2b.query("Reach"), o2b.query("Reach"))
  assert_true(eng2b.add_fact("E", [Int(1L), Int(2L)]))
  assert_true(o2b.add_fact("E", [Int(1L), Int(2L)]))
  ignore(eng2b.run())
  ignore(o2b.run())
  assert_eq(eng2b.query("Reach"), o2b.query("Reach"))
  assert_eq(eng2b.query("Reach").length(), 6)

  // RT-3: Non-linear stale value prevention (A improves from INT64_MAX -> 10 in Round 1 when B is born)
  let rt3_src =
    #|rel Trigger(k: Int).
    #|lat A(k: Int; a: Min<Int>).
    #|lat B(k: Int; b: Min<Int>).
    #|lat C(k: Int; c: Min<Int>).
    #|Trigger(1).
    #|A(1; 9223372036854775807).
    #|A(k; 10) :- Trigger(k).
    #|B(k; 1) :- Trigger(k).
    #|C(k; a + b) :- A(k; a), B(k; b).
  let eng3 = Engine::new()
  let o3 = new_ref_oracle()
  eng3.load_program(rt3_src)
  o3.load_program(rt3_src)
  ignore(eng3.run())
  ignore(o3.run())
  assert_eq(eng3.query("C"), [[Int(1L), Int(11L)]])
  assert_eq(eng3.query("C"), o3.query("C"))

  // RT-4: Widening stratum incremental equivalence (`widen_delay=0` discriminates broken P0-3!)
  let rt4_src =
    #|rel Edge(u: Int, v: Int).
    #|lat Iv(u: Int; r: Interval).
    #|rel Bounded(u: Int).
    #|Edge(0, 1). Edge(1, 2). Edge(2, 0).
    #|Iv(0; iv(0, 0)).
    #|Iv(v; iv_add(r, iv(1, 1))) :- Iv(u; r), Edge(u, v).
    #|Bounded(u) :- Iv(u; r), iv_is_bounded(r).
  let eng4 = Engine::new(config=EngineConfig::new(widen_delay=0))
  let o4 = new_ref_oracle(widen_delay=0)
  eng4.load_program(rt4_src)
  o4.load_program(rt4_src)
  ignore(eng4.run())
  ignore(o4.run())
  assert_eq(eng4.query("Iv"), o4.query("Iv"))
  // Add a subsumed fact [10, 10] <= [0, +inf] AND a lower-extending fact [-5, -5].
  // Without P0-3 full recompute, `widen_delay=0` poisons Iv(1) to [-inf, +inf]!
  assert_true(
    eng4.add_fact("Iv", [Int(0L), Interval(lo=Some(10L), hi=Some(10L))]),
  )
  assert_true(
    o4.add_fact("Iv", [Int(0L), Interval(lo=Some(10L), hi=Some(10L))]),
  )
  ignore(eng4.run())
  ignore(o4.run())
  assert_eq(eng4.query("Iv"), o4.query("Iv"))
  assert_eq(eng4.query("Bounded"), o4.query("Bounded"))
  assert_true(
    eng4.add_fact("Iv", [Int(0L), Interval(lo=Some(-5L), hi=Some(-5L))]),
  )
  assert_true(
    o4.add_fact("Iv", [Int(0L), Interval(lo=Some(-5L), hi=Some(-5L))]),
  )
  ignore(eng4.run())
  ignore(o4.run())
  assert_eq(eng4.query("Iv"), o4.query("Iv"))
  assert_eq(eng4.query("Iv")[1], [Int(1L), Interval(lo=Some(-4L), hi=None)])
  // Counterexample B (`06` P0-3): guarded interval rule where even absorbed fact changes fresh fixpoint
  let rt4b_src =
    #|lat G(k: Str; r: Interval).
    #|G("x"; iv(0, 0)).
    #|G("x"; iv_add(r, iv(1, 1))) :- G("x"; r), iv_lo_le(r, 0).
  let eng4b = Engine::new(config=EngineConfig::new(widen_delay=0))
  let o4b = new_ref_oracle(widen_delay=0)
  eng4b.load_program(rt4b_src)
  o4b.load_program(rt4b_src)
  ignore(eng4b.run())
  ignore(o4b.run())
  assert_true(
    eng4b.add_fact("G", [Str("x"), Interval(lo=Some(-3L), hi=Some(-3L))]),
  )
  assert_true(
    o4b.add_fact("G", [Str("x"), Interval(lo=Some(-3L), hi=Some(-3L))]),
  )
  ignore(eng4b.run())
  ignore(o4b.run())
  assert_eq(eng4b.query("G"), o4b.query("G"))
  assert_eq(eng4b.query("G"), [[Str("x"), Interval(lo=Some(-3L), hi=None)]])

  // RT-5: LatTable exact (key, val) retract + no-zombie across load_program(p2) & clear_derived()
  let eng5 = Engine::new()
  eng5.load_program(
    "lat Cost(k: Str; c: Min<Int>). Cost(\"a\"; 10). Cost(\"a\"; 5).",
  )
  ignore(eng5.run())
  assert_eq(eng5.query("Cost"), [[Str("a"), Int(5L)]])
  assert_true(eng5.retract("Cost", [Str("a"), Int(5L)]))
  // Verify 0-rule pure-EDB lat reseed works directly on run()!
  ignore(eng5.run())
  assert_eq(eng5.query("Cost"), [[Str("a"), Int(10L)]])
  // load_program(p2) MUST NOT resurrect retracted ("a", 5)
  eng5.load_program("rel Out(k: Str, c: Int). Out(k, c) :- Cost(k; c).")
  ignore(eng5.run())
  assert_eq(eng5.query("Cost"), [[Str("a"), Int(10L)]])
  assert_eq(eng5.query("Out"), [[Str("a"), Int(10L)]])
  // clear_derived() -> run() MUST NOT resurrect retracted ("a", 5)
  eng5.clear_derived()
  ignore(eng5.run())
  assert_eq(eng5.query("Cost"), [[Str("a"), Int(10L)]])
  assert_eq(eng5.query("Out"), [[Str("a"), Int(10L)]])

  // RT-6: load_program atomic rollback on NewRel(1/0) keeps old state intact & is_aborted() == false (kills M14!)
  let eng6 = Engine::new()
  eng6.load_program("rel A(x: Int). rel B(x: Int). A(1). B(x) :- A(x).")
  ignore(eng6.run())
  let snap6_a = eng6.query("A")
  let snap6_b = eng6.query("B")
  let snap6_cells = eng6.stats().arena_cells()
  let err6 = try {
    eng6.load_program(
      "rel NewRel(x: Int). rel S(s: Str). S(\"temp_roll\"). NewRel(1 / 0).",
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err6, Some(DivisionByZero))
  assert_false(eng6.is_aborted())
  assert_eq(eng6.query("A"), snap6_a)
  assert_eq(eng6.query("B"), snap6_b)
  assert_eq(eng6.stats().arena_cells(), snap6_cells)
  assert_true(eng6.add_fact("A", [Int(2L)]))
  ignore(eng6.run())
  assert_eq(eng6.query("B"), [[Int(1L)], [Int(2L)]])

  // RT-7: Escaped RowView stays valid across LatTable upgrade, retract, clear_derived(), and reset()
  let eng7 = Engine::new()
  eng7.load_program("lat Score(k: Str; s: Min<Int>). Score(\"alice\"; 100).")
  ignore(eng7.run())
  let escaped : Array[RowView] = []
  eng7.query_rows("Score", rv => escaped.push(rv))
  assert_true(eng7.add_fact("Score", [Str("alice"), Int(25L)]))
  ignore(eng7.run())
  assert_eq(escaped[0].get_str(0), "alice")
  assert_eq(escaped[0].get_int64(1), 100L) // original snapshot unchanged!
  eng7.clear_derived()
  assert_eq(escaped[0].get_str(0), "alice")
  assert_eq(escaped[0].get_int32(1), 100)
  eng7.reset()
  assert_eq(escaped[0].get_str(0), "alice")
  assert_eq(escaped[0].get_value(1), Int(100L))

  // RT-8: All 6 `can_error` guard barriers + `flat_mul("oops", 0)` + UTF-16 `str_len("😀") == 2` (kills M6!)
  let rt8_src =
    #|rel A(x: Int).
    #|rel Bad(x: Int).
    #|rel Guard(x: Int, ok: Bool).
    #|rel Raw(k: Str, v: Any).
    #|rel Empty(x: Int).
    #|rel GFilter(x: Int, q: Int).
    #|rel GNeg(x: Int, q: Int).
    #|rel GPos(x: Int, q: Int).
    #|rel GAny(k: Str, n: Int).
    #|rel GAnyRev(k: Str).
    #|rel GUnlock(x: Int, q: Int).
    #|rel BadY(y: Int).
    #|rel GEmpty(x: Int, q: Int).
    #|rel Utf16(s: Str, n: Int).
    #|A(0). A(1). A(2).
    #|Bad(0).
    #|BadY(1).
    #|Guard(2, true).
    #|Raw("bad", 999). Raw("ok", "hello").
    #|GFilter(x, q) :- A(x), x - 1 != 0, x != 0, let q = 10 / (x - 1).
    #|GNeg(x, q) :- A(x), not Bad(x), let q = 10 / x.
    #|GPos(x, q) :- A(x), Guard(x, true), let q = 10 / x.
    #|GAny(k, n) :- Raw(k, v), k == "ok", let n = str_len(v).
    #|GAnyRev(k) :- Raw(k, v), str_len(v) > 0, k == "ok".
    #|GUnlock(x, q) :- A(x), let y = x + 1, let q = 10 / x, not BadY(y).
    #|GEmpty(x, q) :- A(x), Empty(x), let q = 10 / x.
    #|Utf16("😀", str_len("😀")).
  let eng8 = Engine::new()
  let o8 = new_ref_oracle()
  eng8.load_program(rt8_src)
  o8.load_program(rt8_src)
  ignore(eng8.run())
  ignore(o8.run())
  assert_engine_matches_oracle(eng8, o8, [
    "GFilter", "GNeg", "GPos", "GAny", "GAnyRev", "GUnlock", "GEmpty", "Utf16",
  ])
  assert_eq(eng8.query("GFilter"), [[Int(2L), Int(10L)]])
  assert_eq(eng8.query("GAny"), [[Str("ok"), Int(5L)]])
  assert_eq(eng8.query("GAnyRev"), [[Str("ok")]])
  assert_eq(eng8.query("GUnlock"), [[Int(1L), Int(10L)], [Int(2L), Int(5L)]])
  assert_eq(eng8.query("Utf16"), [[Str("😀"), Int(2L)]])
}

///|
/// Targeted killers for M2, M3, M4, M5, M7, M9, M10, M11, M12, M13.
test "Stage 4 targeted mutation killers: M2-M13 direct verification" {
  // M2: Mutual recursion (rel<->rel and lat<->lat) + non-linear transitive closure (Delta x Delta)
  let m2_src =
    #|rel E(u: Int, v: Int).
    #|rel Even(u: Int). rel Odd(u: Int).
    #|lat EvenD(u: Int; c: Min<Int>). lat OddD(u: Int; c: Min<Int>).
    #|rel Path(u: Int, v: Int).
    #|E(0, 1). E(1, 2). E(2, 3). E(3, 4).
    #|Even(0). EvenD(0; 0).
    #|Odd(v) :- Even(u), E(u, v).
    #|Even(v) :- Odd(u), E(u, v).
    #|OddD(v; c + 1) :- EvenD(u; c), E(u, v).
    #|EvenD(v; c + 1) :- OddD(u; c), E(u, v).
    #|Path(u, v) :- E(u, v).
    #|Path(u, w) :- Path(u, v), Path(v, w).
  let eng_m2 = Engine::new()
  let o_m2 = new_ref_oracle()
  eng_m2.load_program(m2_src)
  o_m2.load_program(m2_src)
  ignore(eng_m2.run())
  ignore(o_m2.run())
  assert_engine_matches_oracle(eng_m2, o_m2, [
    "Even", "Odd", "EvenD", "OddD", "Path",
  ])
  assert_eq(eng_m2.query("Path").length(), 10) // 4 + 3 + 2 + 1

  // M3: Multi-upstream Bootstrap incremental add_fact ONLY on right table B
  let m3_src =
    #|rel A(x: Int, y: Int).
    #|rel B(y: Int, z: Int).
    #|rel Out(x: Int, z: Int).
    #|A(1, 10). A(2, 20).
    #|B(10, 100).
    #|Out(x, z) :- A(x, y), B(y, z).
  let eng_m3 = Engine::new()
  eng_m3.load_program(m3_src)
  ignore(eng_m3.run())
  assert_eq(eng_m3.query("Out"), [[Int(1L), Int(100L)]])
  assert_true(eng_m3.add_fact("B", [Int(20L), Int(200L)]))
  ignore(eng_m3.run())
  assert_eq(eng_m3.query("Out"), [[Int(1L), Int(100L)], [Int(2L), Int(200L)]])

  // M4: Cross-stratum LatTable value-column secondary index invalidates on `val_version` bump
  let m4_src =
    #|lat Score(k: Int; s: Min<Int>).
    #|rel Probe(s: Int).
    #|rel Hit(k: Int, s: Int).
    #|Score(1; 10). Score(2; 20).
    #|Probe(10). Probe(5).
    #|Hit(k, s) :- Probe(s), Score(k; s).
  let eng_m4 = Engine::new()
  let o_m4 = new_ref_oracle()
  eng_m4.load_program(m4_src)
  o_m4.load_program(m4_src)
  ignore(eng_m4.run())
  ignore(o_m4.run())
  assert_eq(eng_m4.query("Hit"), [[Int(1L), Int(10L)]])
  // Upgrade Score(1) from 10 -> 5: old bucket (10) MUST be cleared, new bucket (5) MUST match!
  assert_true(eng_m4.add_fact("Score", [Int(1L), Int(5L)]))
  assert_true(o_m4.add_fact("Score", [Int(1L), Int(5L)]))
  ignore(eng_m4.run())
  ignore(o_m4.run())
  assert_eq(eng_m4.query("Hit"), [[Int(1L), Int(5L)]])
  assert_eq(eng_m4.query("Hit"), o_m4.query("Hit"))

  // M5 & M12: Incremental add_fact invalidates downstream NegAtom, AggBind, AND E006 Strict lattice read
  let m5_src =
    #|rel Dom(x: Int).
    #|rel Bad(x: Int).
    #|rel Safe(x: Int).
    #|rel Cnt(n: Int).
    #|lat Dist(u: Int; d: Min<Int>).
    #|rel Far(u: Int).
    #|lat Fl(k: Str; v: Flat<Int>).
    #|rel Exact(k: Str, v: Int).
    #|Dom(1). Dom(2).
    #|Dist(1; 20).
    #|Fl("a"; 7).
    #|Safe(x) :- Dom(x), not Bad(x).
    #|Cnt(n) :- let n = agg count() over Bad(_).
    #|Far(u) :- Dist(u; d), d > 10.
    #|Exact(k, flat_unwrap(v)) :- Fl(k; v).
  let eng_m5 = Engine::new()
  let o_m5 = new_ref_oracle()
  eng_m5.load_program(m5_src)
  o_m5.load_program(m5_src)
  ignore(eng_m5.run())
  ignore(o_m5.run())
  assert_engine_matches_oracle(eng_m5, o_m5, ["Safe", "Cnt", "Far", "Exact"])
  assert_true(eng_m5.add_fact("Bad", [Int(2L)]))
  assert_true(o_m5.add_fact("Bad", [Int(2L)]))
  assert_true(eng_m5.add_fact("Dist", [Int(1L), Int(5L)])) // drops from 20 -> 5, Far(1) MUST disappear!
  assert_true(o_m5.add_fact("Dist", [Int(1L), Int(5L)]))
  assert_true(eng_m5.add_fact("Fl", [Str("a"), Int(8L)])) // conflicts to Top, Exact("a", 7) MUST disappear!
  assert_true(o_m5.add_fact("Fl", [Str("a"), Int(8L)]))
  ignore(eng_m5.run())
  ignore(o_m5.run())
  assert_eq(eng_m5.query("Safe"), [[Int(1L)]])
  assert_eq(eng_m5.query("Cnt"), [[Int(1L)]])
  assert_eq(eng_m5.query("Far"), [])
  assert_eq(eng_m5.query("Exact"), [])
  assert_engine_matches_oracle(eng_m5, o_m5, ["Safe", "Cnt", "Far", "Exact"])

  // M7: Reverse-interned Float agg sum `[1e16, -1e16, 1.0]` == 1.0 (NOT ValId order 0.0!)
  //     + Int128Acc `[MIN, MIN, MAX, MAX] -> -2L`
  let eng_m7 = Engine::new()
  eng_m7.load_program(
    (
      #|rel Pre(s: Str).
      #|rel F(k: Str, v: Float).
      #|rel FSum(s: Float).
      #|rel Big(k: Int, v: Int).
      #|rel ISum(s: Int).
      #|Pre("z_first"). Pre("m_second"). Pre("a_third").
      #|F("z_first", 1.0).
      #|F("m_second", -1.0e16).
      #|F("a_third", 1.0e16).
      #|Big(1, -9223372036854775808). Big(2, -9223372036854775808).
      #|Big(3, 9223372036854775807). Big(4, 9223372036854775807).
      #|FSum(s) :- let s = agg sum(v) over F(_, v).
      #|ISum(s) :- let s = agg sum(v) over Big(_, v).
    ),
  )
  ignore(eng_m7.run())
  // Logical PK order: "a_third"(1e16) + "m_second"(-1e16) + "z_first"(1.0) == 1.0!
  // ValId order would fold "z_first"(1.0) + "m_second"(-1e16) + "a_third"(1e16) == 0.0!
  assert_eq(eng_m7.query("FSum"), [[Float(1.0)]])
  assert_eq(eng_m7.query("ISum"), [[Int(-2L)]])

  // M9: Intra-atom repeated variables: Edge(x, x), T(x, x, x), L(x; x)
  let m9_src =
    #|rel Edge(a: Int, b: Int).
    #|rel Tri(a: Int, b: Int, c: Int).
    #|lat SelfL(k: Int; v: Min<Int>).
    #|rel LoopE(x: Int). rel DiagT(x: Int). rel FixedL(x: Int).
    #|Edge(1, 2). Edge(2, 2). Edge(3, 1).
    #|Tri(1, 1, 2). Tri(3, 3, 3).
    #|SelfL(1; 5). SelfL(2; 2).
    #|LoopE(x) :- Edge(x, x).
    #|DiagT(x) :- Tri(x, x, x).
    #|FixedL(x) :- SelfL(x; x).
  let eng_m9 = Engine::new()
  eng_m9.load_program(m9_src)
  ignore(eng_m9.run())
  assert_eq(eng_m9.query("LoopE"), [[Int(2L)]])
  assert_eq(eng_m9.query("DiagT"), [[Int(3L)]])
  assert_eq(eng_m9.query("FixedL"), [[Int(2L)]])

  // M10: LazyGroupCache & FlatHashIndex invalidation across retract + run
  let m10_src =
    #|rel G(g: Int).
    #|rel Item(g: Int, v: Int).
    #|rel SumG(g: Int, s: Int).
    #|G(1). Item(1, 10). Item(1, 20).
    #|SumG(g, s) :- G(g), let s = agg sum(v) over Item(g, v).
  let eng_m10 = Engine::new()
  eng_m10.load_program(m10_src)
  ignore(eng_m10.run())
  assert_eq(eng_m10.query("SumG"), [[Int(1L), Int(30L)]])
  assert_true(eng_m10.retract("Item", [Int(1L), Int(20L)]))
  ignore(eng_m10.run())
  assert_eq(eng_m10.query("SumG"), [[Int(1L), Int(10L)]])

  // M11: 7-node acyclic DAG exact Interval (per-key upgrades, NOT global round!) + non-rec widen_delay=0
  let m11_dag =
    #|rel Dag(u: Int, v: Int).
    #|lat Iv(u: Int; r: Interval).
    #|Dag(0, 1). Dag(1, 2). Dag(2, 3). Dag(3, 4). Dag(4, 5). Dag(5, 6).
    #|Iv(0; iv(0, 0)).
    #|Iv(v; iv_add(r, iv(1, 1))) :- Iv(u; r), Dag(u, v).
  let eng_m11 = Engine::new(config=EngineConfig::new(widen_delay=2))
  eng_m11.load_program(m11_dag)
  ignore(eng_m11.run())
  // Node 6 receives its value at Round 6 > widen_delay=2, but per-key upgrades == 0 -> exact [6, 6]!
  assert_eq(eng_m11.query("Iv")[6], [
    Int(6L),
    Interval(lo=Some(6L), hi=Some(6L)),
  ])

  let m11_nonrec =
    #|lat Base(k: Str; r: Interval).
    #|lat Out(k: Str; r: Interval).
    #|Base("a"; iv(0, 1)).
    #|Out("a"; iv(0, 0)).
    #|Out(k; iv_add(r, iv(0, 2))) :- Base(k; r).
  let eng_m11b = Engine::new(config=EngineConfig::new(widen_delay=0))
  eng_m11b.load_program(m11_nonrec)
  ignore(eng_m11b.run())
  // Non-recursive stratum MUST NOT widen even with widen_delay=0!
  assert_eq(eng_m11b.query("Out"), [
    [Str("a"), Interval(lo=Some(0L), hi=Some(3L))],
  ])

  // M13: Same-round multi-rule join into same LatTable PK (staged join, NOT overwrite!)
  let m13_src =
    #|rel R(k: Str).
    #|lat Best(k: Str; c: Min<Int>).
    #|lat Fl(k: Str; v: Flat<Int>).
    #|R("a").
    #|Best(k; 5) :- R(k).
    #|Best(k; 20) :- R(k).
    #|Fl(k; 1) :- R(k).
    #|Fl(k; 2) :- R(k).
  let eng_m13 = Engine::new()
  eng_m13.load_program(m13_src)
  ignore(eng_m13.run())
  assert_eq(eng_m13.query("Best"), [[Str("a"), Int(5L)]])
  assert_eq(eng_m13.query("Fl"), [[Str("a"), Top]])
}

///|
/// Exit Gate Dim 4: All 6 Wasm32 hard budgets trip `ResourceLimitExceeded` + `aborted` + recovery,
/// plus 20-round incremental `add_fact -> run -> retract -> run` 0-drift leak verification.
test "Stage 4 Exit Gate Dim 4: 6 hard budgets & 20-round zero-drift leak check" {
  // 1. max_iterations
  let e_iter = Engine::new(config=EngineConfig::new(max_iterations=3))
  e_iter.load_program("rel N(x: Int). N(0). N(x + 1) :- N(x), x < 20.")
  let err_iter = try {
    ignore(e_iter.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_iter, Some(ResourceLimitExceeded))
  assert_true(e_iter.is_aborted())
  e_iter.clear_derived()
  assert_false(e_iter.is_aborted())

  // 2. max_facts
  let e_facts = Engine::new(config=EngineConfig::new(max_facts=5))
  e_facts.load_program("rel N(x: Int). N(0). N(x + 1) :- N(x), x < 20.")
  let err_facts = try {
    ignore(e_facts.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_facts, Some(ResourceLimitExceeded))
  assert_true(e_facts.is_aborted())
  e_facts.clear_derived()
  assert_false(e_facts.is_aborted())

  // 3. max_arena_cells
  let e_cells = Engine::new(config=EngineConfig::new(max_arena_cells=120))
  e_cells.load_program("rel N(x: Int). N(0). N(x + 1) :- N(x), x < 100.")
  let err_cells = try {
    ignore(e_cells.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_cells, Some(ResourceLimitExceeded))
  assert_true(e_cells.is_aborted())
  e_cells.clear_derived()
  assert_false(e_cells.is_aborted())

  // 4. max_index_entries
  let e_idx = Engine::new(config=EngineConfig::new(max_index_entries=32))
  e_idx.load_program("rel N(x: Int). N(0). N(x + 1) :- N(x), x < 50.")
  let err_idx = try {
    ignore(e_idx.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_idx, Some(ResourceLimitExceeded))
  assert_true(e_idx.is_aborted())
  e_idx.clear_derived()
  assert_false(e_idx.is_aborted())

  // 5. max_string_bytes
  let e_str = Engine::new(config=EngineConfig::new(max_string_bytes=64))
  e_str.load_program(
    "rel S(k: Int, s: Str). S(0, \"abcd\"). S(k + 1, str_concat(s, s)) :- S(k, s), k < 10.",
  )
  let err_str = try {
    ignore(e_str.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_str, Some(ResourceLimitExceeded))
  assert_true(e_str.is_aborted())
  e_str.clear_derived()
  assert_false(e_str.is_aborted())

  // 6. max_proof_nodes (with enable_provenance = true)
  let e_prf = Engine::new(
    config=EngineConfig::new(max_proof_nodes=4, enable_provenance=true),
  )
  e_prf.load_program("rel N(x: Int). N(0). N(x + 1) :- N(x), x < 20.")
  let err_prf = try {
    ignore(e_prf.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_prf, Some(ResourceLimitExceeded))
  assert_true(e_prf.is_aborted())
  e_prf.clear_derived()
  assert_false(e_prf.is_aborted())

  // 20-round zero-drift check (includes pure-EDB rel, recursive lat, cross-stratum lat val-index, & clear_derived)
  let leak_src =
    #|rel Edge(u: Int, v: Int, w: Int).
    #|rel QueryCost(c: Int).
    #|lat Dist(u: Int, v: Int; c: Min<Int>).
    #|rel Matched(u: Int, v: Int, c: Int).
    #|Edge(0, 1, 4). Edge(1, 2, 3). Edge(2, 3, 2).
    #|QueryCost(7). QueryCost(2).
    #|Dist(u, v; w) :- Edge(u, v, w).
    #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
    #|Matched(u, v, c) :- QueryCost(c), Dist(u, v; c).
  let fresh = Engine::new()
  fresh.load_program(leak_src)
  let fresh_stats = fresh.run()

  let eng = Engine::new()
  eng.load_program(leak_src)
  ignore(eng.run())
  for round = 0; round < 20; round = round + 1 {
    let extra_w = (round % 3 + 1).to_int64()
    assert_true(eng.add_fact("Edge", [Int(0L), Int(2L), Int(extra_w)]))
    ignore(eng.run())
    assert_true(eng.retract("Edge", [Int(0L), Int(2L), Int(extra_w)]))
    ignore(eng.run())
    if round == 9 {
      eng.clear_derived()
      ignore(eng.run())
    }
  }
  let after_stats = eng.stats()
  assert_eq(after_stats.index_entries(), fresh_stats.index_entries())
  assert_eq(after_stats.total_facts(), fresh_stats.total_facts())
  assert_eq(after_stats.arena_cells(), fresh_stats.arena_cells())
  assert_eq(after_stats.string_bytes(), fresh_stats.string_bytes())
  assert_eq(eng.query("Dist"), fresh.query("Dist"))
  assert_eq(eng.query("Matched"), fresh.query("Matched"))
}

///|
/// Auditor P0-1 & P1-1 regression: pure-EDB `rel` promotion under tight `max_arena_cells`,
/// normal promotion + retract no-zombie, and multi-round SCC merge (`rel<->rel` & `lat<->lat`).
test "Stage 4 Auditor regression: pure-EDB promotion under tight budget & multi-round SCC merge" {
  // 1. P0-1 exact counterexample: 20 rows (`row_cap=64`, `ext=128`, `arena=4` -> 132 <= 140)
  //    promoted to mixed EDB+IDB MUST succeed cleanly without mid-Phase-4 budget failure!
  let eng_tight = Engine::new(config=EngineConfig::new(max_arena_cells=140))
  eng_tight.load_program("rel A(x: Int).")
  for i = 1; i <= 20; i = i + 1 {
    assert_true(eng_tight.add_fact("A", [Int(i.to_int64())]))
  }
  ignore(eng_tight.run())
  // Before fix: `store.insert` ran before `clear_release` and tripped 132 + 9 > 140 mid-Phase-4!
  eng_tight.load_program("A(x) :- A(x).")
  assert_false(eng_tight.is_aborted())
  // Note: re-seeding 20 rows into live A takes 128 + 20 = 148 > 140 on run(), which properly trips
  // budget inside run() (NOT mid-load_program corruption); verify retracting 10 rows fits cleanly!
  for i = 11; i <= 20; i = i + 1 {
    assert_true(eng_tight.retract("A", [Int(i.to_int64())]))
  }
  ignore(eng_tight.run())
  assert_eq(eng_tight.query("A").length(), 10)

  // 2. Normal pure-EDB `rel` -> mixed `rel` promotion preserves EDB facts across retract & clear_derived
  let eng_p = Engine::new()
  let o_p = new_ref_oracle()
  let s1 = "rel A(x: Int). rel B(x: Int). A(1). A(2). B(2)."
  eng_p.load_program(s1)
  o_p.load_program(s1)
  ignore(eng_p.run())
  ignore(o_p.run())
  assert_true(eng_p.retract("A", [Int(1L)]))
  assert_true(o_p.retract("A", [Int(1L)]))
  // Promote A to mixed EDB+IDB & merge A <-> B into a recursive SCC!
  let s2 = "B(x + 1) :- A(x), x < 5. A(x) :- B(x)."
  eng_p.load_program(s2)
  o_p.load_program(s2)
  ignore(eng_p.run())
  ignore(o_p.run())
  assert_eq(eng_p.query("A"), o_p.query("A"))
  assert_eq(eng_p.query("B"), o_p.query("B"))
  // Retracted A(1) must NOT resurrect; clear_derived -> run stays identical!
  eng_p.clear_derived()
  ignore(eng_p.run())
  assert_eq(eng_p.query("A"), o_p.query("A"))
  assert_eq(eng_p.query("B"), o_p.query("B"))

  // 3. Multi-round `lat <-> lat` SCC merge
  let eng_lm = Engine::new()
  let o_lm = new_ref_oracle()
  let lm1 =
    #|rel E(u: Int, v: Int).
    #|lat P(u: Int; c: Min<Int>).
    #|lat Q(u: Int; c: Min<Int>).
    #|E(0, 1). E(1, 2). E(2, 3).
    #|P(0; 0).
    #|Q(v; c + 1) :- P(u; c), E(u, v).
  eng_lm.load_program(lm1)
  o_lm.load_program(lm1)
  ignore(eng_lm.run())
  ignore(o_lm.run())
  assert_eq(eng_lm.query("Q"), o_lm.query("Q"))
  let lm2 = "P(v; c + 1) :- Q(u; c), E(u, v)."
  eng_lm.load_program(lm2)
  o_lm.load_program(lm2)
  ignore(eng_lm.run())
  ignore(o_lm.run())
  assert_eq(eng_lm.query("P"), o_lm.query("P"))
  assert_eq(eng_lm.query("Q"), o_lm.query("Q"))
  assert_eq(eng_lm.query("P"), [[Int(0L), Int(0L)], [Int(2L), Int(2L)]])
  assert_eq(eng_lm.query("Q"), [[Int(1L), Int(1L)], [Int(3L), Int(3L)]])
}

///|
/// Exit Gate Dim 5: Anti-O(N^2) smoke guardrails (2,000-row skewed Hub Andersen + 2,000 misses,
/// incremental stratum locality, and deduplicated secondary index plan).
test "Stage 4 Exit Gate Dim 5: skewed Hub 2000 rows, incremental locality, index dedup" {
  // 1. Skewed Hub Andersen: hub=0 points to 2,000 targets + 2,000 cold probes (with `not`)
  let eng_hub = Engine::new()
  eng_hub.load_program(
    (
      #|rel Pts(p: Int, o: Int).
      #|rel Load(dst: Int, src: Int).
      #|rel Blocked(o: Int).
      #|rel Out(dst: Int, o: Int).
      #|Out(dst, o) :- Load(dst, src), Pts(src, o), not Blocked(o).
    ),
  )
  for i = 0; i < 2000; i = i + 1 {
    ignore(eng_hub.add_fact("Pts", [Int(0L), Int(i.to_int64())]))
    // 2,000 cold-key Load entries that miss Pts completely
    ignore(
      eng_hub.add_fact("Load", [
        Int((i + 1).to_int64()),
        Int((i + 10_000).to_int64()),
      ]),
    )
  }
  ignore(eng_hub.add_fact("Load", [Int(99_999L), Int(0L)]))
  ignore(eng_hub.add_fact("Blocked", [Int(500L)]))
  let hub_stats = eng_hub.run()
  assert_eq(eng_hub.query("Out").length(), 1999)
  // Linear index_entries bound (~2000 rows per table -> well below O(N^2))
  assert_true(hub_stats.index_entries() < 60_000)

  // 2. Incremental locality: adding fact ONLY to upper stratum skips lower stratum (`strata_evaluated == 1`)
  let loc_src =
    #|rel Edge(u: Int, v: Int).
    #|rel Reach(u: Int, v: Int).
    #|rel Tag(u: Int, t: Str).
    #|rel Labeled(u: Int, v: Int, t: Str).
    #|Edge(1, 2). Edge(2, 3).
    #|Reach(u, v) :- Edge(u, v).
    #|Reach(u, w) :- Reach(u, v), Edge(v, w).
    #|Labeled(u, v, t) :- Reach(u, v), Tag(v, t).
  let eng_loc = Engine::new()
  eng_loc.load_program(loc_src)
  let s_init = eng_loc.run()
  assert_eq(s_init.strata_evaluated(), 2) // Reach + Labeled
  // Add fact ONLY to Tag (does NOT touch Reach!)
  assert_true(eng_loc.add_fact("Tag", [Int(3L), Str("sink")]))
  let s_inc = eng_loc.run()
  assert_eq(s_inc.strata_evaluated(), 1) // ONLY Labeled evaluated, Reach skipped in O(1)!
  assert_eq(eng_loc.query("Labeled").length(), 2)
  // No-op run evaluates 0 strata & 0 rounds
  let s_noop = eng_loc.run()
  assert_eq(s_noop.strata_evaluated(), 0)
  assert_eq(s_noop.iterations(), 0)

  // 3. Planner index dedup: emits real secondary indexes without full-PK or Lat full-key+val bloat
  let plan_src =
    #|rel Edge(u: Int, v: Int, w: Int).
    #|rel Query(u: Int).
    #|lat Dist(u: Int, v: Int; c: Min<Int>).
    #|rel Out(u: Int, v: Int, c: Int).
    #|Dist(u, v; w) :- Edge(u, v, w).
    #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
    #|Out(u, v, c) :- Query(u), Dist(u, v; c).
  let p_val = validate_program(plan_src)
  let eng_plan = Engine::new()
  eng_plan.load_program(plan_src)
  let p_eng = eng_plan.explain_plan()
  assert_eq(p_val.indexes, p_eng.indexes)
  assert_true(p_eng.indexes.length() > 0)
  for idx_sig in p_eng.indexes {
    assert_false(idx_sig == "Edge[u, v, w]")
    assert_false(idx_sig == "Dist[u, v]")
    assert_false(idx_sig == "Dist[u, v, c]")
  }
}

///|
/// Stage 7A regression (#25): `Table::remove_tid` shrinks SoA pages across every
/// capacity tier (`2048 -> 1024 -> 256 -> 64 -> 16 -> 0`), refunds exact
/// `ext_arena_cells`, and achieves 0-drift across 20 cross-page `3 -> 1,203 -> 3` rounds.
test "Stage 7A: Table::remove_tid multi-tier SoA shrink & cross-page 20-round zero-drift" {
  // 1. Direct multi-tier shrink & re-growth integrity
  let eng = Engine::new()
  eng.load_program("rel Item(k: Int, v: Int).")
  for i = 0; i < 1203; i = i + 1 {
    assert_true(
      eng.add_fact("Item", [Int(i.to_int64()), Int((i * 7).to_int64())]),
    )
  }
  let tbl = eng.tables[0]
  assert_eq(tbl.len, 1203)
  assert_eq(tbl.row_cap, 2048)
  assert_eq(tbl.cols[0].pages.length(), 2)
  assert_eq(eng.vt.ext_arena_cells, 2048 * tbl.col_count_for_arena())

  // Shrink across every boundary: 1203 -> 1024 -> 256 -> 64 -> 16 -> 3 -> 0
  let checkpoints : Array[(Int32, Int32, Int32)] = [
    (1024, 1024, 1),
    (256, 256, 1),
    (64, 64, 1),
    (16, 16, 1),
    (3, 16, 1),
    (0, 0, 0),
  ]
  let mut cur = 1203
  for cp in checkpoints {
    let (target_len, exp_cap, exp_pages) = cp
    while cur > target_len {
      cur = cur - 1
      assert_true(
        eng.retract("Item", [Int(cur.to_int64()), Int((cur * 7).to_int64())]),
      )
    }
    assert_eq(tbl.len, target_len)
    assert_eq(tbl.row_cap, exp_cap)
    assert_eq(tbl.cols[0].pages.length(), exp_pages)
    assert_eq(tbl.epochs.pages.length(), exp_pages)
    if exp_pages == 1 {
      assert_eq(tbl.cols[0].pages[0].length(), exp_cap)
      assert_eq(tbl.epochs.pages[0].length(), exp_cap)
    }
    assert_eq(eng.vt.ext_arena_cells, exp_cap * tbl.col_count_for_arena())
    if target_len == 3 {
      // Verify surviving rows remain intact after Page-0 downshift
      assert_eq(eng.query("Item"), [
        [Int(0L), Int(0L)],
        [Int(1L), Int(7L)],
        [Int(2L), Int(14L)],
      ])
    }
  }

  // Re-grow cleanly after full shrink
  for i = 0; i < 300; i = i + 1 {
    assert_true(
      eng.add_fact("Item", [Int(i.to_int64()), Int((i * 3).to_int64())]),
    )
  }
  assert_eq(tbl.len, 300)
  assert_eq(tbl.row_cap, 1024)
  assert_eq(eng.query("Item").length(), 300)

  // 2. Cross-page 20-round zero-drift gate (3 anchor rows -> burst +1,200 -> retract -> 3)
  let prog =
    #|rel Edge(u: Int, v: Int).
    #|rel Reach(u: Int, v: Int).
    #|Edge(1, 2). Edge(2, 3). Edge(3, 4).
    #|Reach(u, v) :- Edge(u, v).
    #|Reach(u, w) :- Reach(u, v), Edge(v, w), u < 10.
  let fresh = Engine::new()
  fresh.load_program(prog)
  let fresh_st = fresh.run()

  let live = Engine::new()
  live.load_program(prog)
  ignore(live.run())

  for round = 0; round < 20; round = round + 1 {
    for i = 100; i < 1300; i = i + 1 {
      assert_true(
        live.add_fact("Edge", [Int(i.to_int64()), Int((i + 10000).to_int64())]),
      )
    }
    assert_eq(live.tables[0].row_cap, 2048)
    ignore(live.run())
    for i = 100; i < 1300; i = i + 1 {
      assert_true(
        live.retract("Edge", [Int(i.to_int64()), Int((i + 10000).to_int64())]),
      )
    }
    assert_eq(live.tables[0].row_cap, 16)
    let st = live.run()
    assert_eq(st.arena_cells(), fresh_st.arena_cells())
    assert_eq(st.index_entries(), fresh_st.index_entries())
    assert_eq(st.total_facts(), fresh_st.total_facts())
    assert_eq(st.string_bytes(), fresh_st.string_bytes())
  }
  assert_eq(live.query("Reach"), fresh.query("Reach"))
}
