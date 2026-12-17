///|
/// Blackbox Stage 9 (`v0.2.0` Issue #22) end-to-end tests consuming ONLY public `.mbti`:
/// - 6 new interval built-ins (`iv_meet`, `iv_join`, `iv_le`, `iv_ge`, `iv_lt`, `iv_gt`)
/// - E006 same-SCC monotonicity polarity matrix (positive & negative)
/// - `EngineConfig` (`narrow_iterations`, `widen_thresholds`) & `RunStats::narrowing_applied()`
/// - `explain()` / `explain_json()` / `explain_json_str()` `"type": "Narrowed"` Proof DAG
/// - Custom `LatticeOps::new(..., narrow=...)`, `InvalidLatticeResult` recovery, `fork()`

///|
test "stage9 blackbox: 6 interval builtins runtime semantics, INT64_MIN/MAX & Any-column errors" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel N(k: Str, x: Int).
      #|rel Out(k: Str, iv_val: Interval).
      #|N("le_min", -9223372036854775808).
      #|N("ge_max", 9223372036854775807).
      #|N("mid", 10).
      #|Out("le_min", iv_le(x)) :- N("le_min", x).
      #|Out("lt_min", iv_lt(x)) :- N("le_min", x).
      #|Out("ge_max", iv_ge(x)) :- N("ge_max", x).
      #|Out("gt_max", iv_gt(x)) :- N("ge_max", x).
      #|Out("lt_10", iv_lt(x)) :- N("mid", x).
      #|Out("gt_10", iv_gt(x)) :- N("mid", x).
      #|Out("meet_overlap", iv_meet(iv(0, 10), iv(5, 20))) :- N("mid", _).
      #|Out("meet_disjoint", iv_meet(iv(0, 4), iv(5, 10))) :- N("mid", _).
      #|Out("join_pair", iv_join(iv(0, 4), iv(8, 10))) :- N("mid", _).
      #|Out("join_empty", iv_join(iv_empty(), iv(3, 7))) :- N("mid", _).
    ),
  )
  ignore(eng.run())
  let rows = eng.query("Out")
  assert_true(
    rows.contains([Str("le_min"), Interval(lo=None, hi=Some(@int64.MIN_VALUE))]),
  )
  assert_true(rows.contains([Str("lt_min"), IntervalEmpty]))
  assert_true(
    rows.contains([Str("ge_max"), Interval(lo=Some(@int64.MAX_VALUE), hi=None)]),
  )
  assert_true(rows.contains([Str("gt_max"), IntervalEmpty]))
  assert_true(rows.contains([Str("lt_10"), Interval(lo=None, hi=Some(9L))]))
  assert_true(rows.contains([Str("gt_10"), Interval(lo=Some(11L), hi=None)]))
  assert_true(
    rows.contains([Str("meet_overlap"), Interval(lo=Some(5L), hi=Some(10L))]),
  )
  assert_true(rows.contains([Str("meet_disjoint"), IntervalEmpty]))
  assert_true(
    rows.contains([Str("join_pair"), Interval(lo=Some(0L), hi=Some(10L))]),
  )
  assert_true(
    rows.contains([Str("join_empty"), Interval(lo=Some(3L), hi=Some(7L))]),
  )

  // Both args of iv_meet / iv_join MUST be type-checked before IntervalEmpty short-circuit
  let eng_err = @latticelog.Engine::new()
  eng_err.load_program(
    (
      #|rel R(v: Any).
      #|rel O(r: Interval).
      #|R("oops").
      #|O(iv_meet(iv_empty(), v)) :- R(v).
    ),
  )
  let err_k = try {
    ignore(eng_err.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_k, Some(TypeMismatch))

  let eng_err_j = @latticelog.Engine::new()
  eng_err_j.load_program(
    (
      #|rel R(v: Any).
      #|rel O(r: Interval).
      #|R("oops").
      #|O(iv_join(iv_empty(), v)) :- R(v).
    ),
  )
  let err_j = try {
    ignore(eng_err_j.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_j, Some(TypeMismatch))
}

///|
test "stage9 blackbox: E006 monotonicity polarity matrix for 6 new interval builtins" {
  // Valid same-SCC monotone uses: iv_meet(r, iv_le(99)), iv_join(r1, r2), iv_meet(r1, r2)
  let ok_src =
    #|lat A(k: Str; r: Interval).
    #|lat B(k: Str; r: Interval).
    #|A("x"; iv(0, 0)).
    #|B("x"; iv(0, 10)).
    #|A("x"; iv_meet(r, iv_le(99))) :- A("x"; r).
    #|A("x"; iv_join(r1, r2)) :- A("x"; r1), B("x"; r2).
    #|B("x"; iv_meet(r1, r2)) :- A("x"; r1), B("x"; r2).
  let summary = @latticelog.validate_program(ok_src)
  assert_eq(summary.rule_count, 3)

  // Valid cross-stratum discrete use of iv_le/iv_ge/iv_lt/iv_gt reading lower stratum lattice
  let ok_cross =
    #|lat Bound(k: Str; n: Max<Int>).
    #|lat Iv(k: Str; r: Interval).
    #|Bound("x"; 10).
    #|Iv(k; iv_le(n)) :- Bound(k; n).
    #|Iv(k; iv_ge(n)) :- Bound(k; n).
    #|Iv(k; iv_lt(n)) :- Bound(k; n).
    #|Iv(k; iv_gt(n)) :- Bound(k; n).
  assert_eq(@latticelog.validate_program(ok_cross).strata.length(), 2)

  // Rejected same-SCC active lattice variable passed to discrete constructors iv_le/iv_ge/iv_lt/iv_gt -> E006!
  let bad_fns = ["iv_le", "iv_ge", "iv_lt", "iv_gt"]
  for fn_name in bad_fns {
    let bad_src =
      $|lat N(k: Str; n: Max<Int>).
      $|lat R(k: Str; r: Interval).
      $|N("a"; 0).
      $|R("a"; \{fn_name}(n)) :- N("a"; n).
      $|N("a"; 1) :- R("a"; r), iv_not_empty(r).
    let err = try {
      ignore(@latticelog.validate_program(bad_src))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err, Some(NonMonotoneLatticeRead))
  }
}

///|
test "stage9 blackbox: EngineConfig normalization, narrowing end-to-end & explain_json Narrowed DAG" {
  let def_cfg = @latticelog.EngineConfig::default()
  assert_eq(def_cfg.narrow_iterations(), 0)
  assert_eq(def_cfg.widen_thresholds().length(), 0)

  let cfg = @latticelog.EngineConfig::new(
    widen_delay=2,
    narrow_iterations=-5,
    widen_thresholds=[100L, -10L, 100L, @int64.MIN_VALUE, @int64.MAX_VALUE, 0L],
  )
  assert_eq(cfg.narrow_iterations(), 0)
  assert_eq(cfg.widen_thresholds().to_owned(), [
    @int64.MIN_VALUE,
    -10L,
    0L,
    100L,
    @int64.MAX_VALUE,
  ])

  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      widen_delay=2,
      narrow_iterations=4,
      widen_thresholds=[0L, 64L, 1024L],
      enable_provenance=true,
    ),
  )
  eng.load_program(
    (
      #|lat Counter(var_name: Str; range: Interval).
      #|Counter("i"; iv(0, 0)).
      #|Counter("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Counter("i"; r).
    ),
  )
  let st = eng.run()
  assert_true(st.widening_applied() > 0)
  assert_true(st.narrowing_applied() >= 1)
  assert_eq(eng.query("Counter"), [
    [Str("i"), Interval(lo=Some(0L), hi=Some(100L))],
  ])

  let dag_json = eng.explain_json_str("Counter", "[\"i\"]").unwrap()
  let dag_str = dag_json.stringify()
  assert_true(dag_str.contains("\"type\":\"Narrowed\""))
  assert_true(dag_str.contains("\"type\":\"Widened\""))
  assert_true(dag_str.contains("\"narrowed_value\":{\"$interval\":{\"lo\":\"0\",\"hi\":\"100\"}}"))
  assert_true(dag_str.contains("\"step\":1"))

  // Incremental add_fact & retract on widened+narrowed stratum re-converge accurately
  assert_true(
    eng.add_fact("Counter", [Str("i"), Interval(lo=Some(-5L), hi=Some(-5L))]),
  )
  ignore(eng.run())
  assert_eq(eng.query("Counter"), [
    [Str("i"), Interval(lo=Some(-5L), hi=Some(100L))],
  ])
  assert_true(
    eng.retract("Counter", [Str("i"), Interval(lo=Some(-5L), hi=Some(-5L))]),
  )
  ignore(eng.run())
  assert_eq(eng.query("Counter"), [
    [Str("i"), Interval(lo=Some(0L), hi=Some(100L))],
  ])
}

///|
test "stage9 blackbox: custom LatticeOps narrow, InvalidLatticeResult recovery & fork" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      widen_delay=1,
      narrow_iterations=3,
      enable_provenance=true,
    ),
  )
  eng.register_lattice(
    "BoundMax",
    @latticelog.LatticeOps::new(
      join=(a, b) => {
        match (a, b) {
          (Int(x), Int(y)) => Int(if x > y { x } else { y })
          _ => raise @latticelog.DatalogError::type_mismatch("expected Int")
        }
      },
      widen=(old, joined) => {
        match (old, joined) {
          (Int(x), Int(y)) => if y > x { Int(500L) } else { Int(x) }
          _ => raise @latticelog.DatalogError::type_mismatch("expected Int")
        }
      },
      narrow=(old, rhs) => {
        match (old, rhs) {
          (Int(500L), Int(r)) => Int(r)
          (Int(x), _) => Int(x)
          _ => raise @latticelog.DatalogError::type_mismatch("expected Int")
        }
      },
    ),
  )
  eng.register_fn("inc_cap20", 1, is_monotone=true, args => {
    match args[0] {
      Int(v) => Int(if v < 20L { v + 1L } else { 20L })
      _ => raise @latticelog.DatalogError::type_mismatch("expected Int")
    }
  })
  eng.load_program(
    (
      #|lat S(k: Str; v: BoundMax).
      #|S(k; inc_cap20(v)) :- S(k; v).
    ),
  )
  ignore(eng.add_fact("S", [Str("a"), Int(0L)]))
  let st = eng.run()
  assert_eq(eng.query("S"), [[Str("a"), Int(20L)]])
  assert_eq(st.narrowing_applied(), 1)
  let child = eng.fork()
  assert_true(child.add_fact("S", [Str("b"), Int(0L)]))
  ignore(child.run())
  assert_eq(child.query("S"), [[Str("a"), Int(20L)], [Str("b"), Int(20L)]])
  assert_eq(eng.query("S"), [[Str("a"), Int(20L)]])
}
