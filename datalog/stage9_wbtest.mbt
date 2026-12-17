///|
/// Whitebox Stage 9 (`v0.2.0` Issue #22) verification suite:
/// - Binary search vs linear threshold widening exact parity (incl. INT64_MIN/MAX)
/// - Isolated full-T_P narrowing, iv_meet vs pure boolean iv_lo_le, Tier-2 Kleene bounds
/// - Multi-step & mutually recursive 2-relation SCC narrowing (P0-A2 epoch refresh)
/// - Absent-key, IntervalEmpty (P0-A5), 0-arity & base-case rule preservation
/// - Custom lattice narrow + InvalidLatticeResult + aborted rollback & clear_derived
/// - ProofNode::Narrowed DAG acyclicity, tight max_proof_nodes GC, no-op GC (P0-A1/A3)
/// - 20-round zero-leak soak with enable_provenance=true & narrow_iterations=4
/// - 100U randomized narrowing + threshold-widening differential vs RefOracle

///|
fn parse_nonneg_int(s : String) -> Int32 {
  let mut acc = 0
  for i = 0; i < s.length(); i = i + 1 {
    let ch = s.code_unit_at(i).to_int()
    if ch < '0'.to_int() || ch > '9'.to_int() {
      abort("non-integer local node id")
    }
    acc = acc * 10 + (ch - '0'.to_int())
  }
  acc
}

///|
fn assert_narrow_dag_acyclic_and_matches(
  dag : Json,
  expected_narrowed_val : Json,
) -> (Bool, Bool) {
  let obj = match dag {
    Object(m) => m
    _ => abort("expected JSON object for Proof DAG")
  }
  let root_id = match obj.get("root") {
    Some(Number(n, ..)) => n.to_int()
    _ => abort("missing root id")
  }
  let nodes = match obj.get("nodes") {
    Some(Object(m)) => m
    _ => abort("missing nodes map")
  }
  let mut saw_narrowed = false
  let mut saw_widened = false
  nodes.each((k_str, v) => {
    let nid = parse_nonneg_int(k_str)
    let nobj = match v {
      Object(m) => m
      _ => abort("expected node object")
    }
    let check_child = fn(field : String) -> Unit {
      match nobj.get(field) {
        Some(Number(c, ..)) => {
          let cid = c.to_int()
          if cid < 0 || cid >= nid {
            abort("acyclicity violated: child \{cid} >= parent \{nid}")
          }
          if !nodes.contains(cid.to_string()) {
            abort("dangling child reference \{cid}")
          }
        }
        _ => abort("missing child field \{field}")
      }
    }
    match nobj.get("type") {
      Some(String("Narrowed")) => {
        saw_narrowed = true
        check_child("prior_node")
        check_child("rhs_node")
        if nid == root_id {
          if nobj.get("narrowed_value") != Some(expected_narrowed_val) {
            abort("root Narrowed value mismatch")
          }
        }
      }
      Some(String("Widened")) => {
        saw_widened = true
        check_child("prev_node")
        check_child("trigger_node")
      }
      Some(String("LatticeJoin")) =>
        if nobj.get("inputs") is Some(Array(xs)) {
          for x in xs {
            if x is Number(c, ..) {
              let cid = c.to_int()
              if cid < 0 || cid >= nid || !nodes.contains(cid.to_string()) {
                abort("invalid LatticeJoin input \{cid}")
              }
            }
          }
        }
      Some(String("RuleDerivation")) => {
        if nobj.get("premises") is Some(Array(xs)) {
          for x in xs {
            if x is Number(c, ..) {
              let cid = c.to_int()
              if cid < 0 || cid >= nid || !nodes.contains(cid.to_string()) {
                abort("invalid RuleDerivation premise \{cid}")
              }
            }
          }
        }
        if nobj.get("negations") is Some(Array(xs)) {
          for x in xs {
            if x is Number(c, ..) {
              let cid = c.to_int()
              if cid < 0 || cid >= nid || !nodes.contains(cid.to_string()) {
                abort("invalid RuleDerivation negation \{cid}")
              }
            }
          }
        }
      }
      _ => ()
    }
  })
  (saw_narrowed, saw_widened)
}

///|
fn assert_rows_interval_leq(
  lower : Array[Array[Value]],
  upper : Array[Array[Value]],
) -> Unit raise {
  let umap : Map[String, Value] = Map([])
  for row in upper {
    let klen = row.length() - 1
    let keys = Array::makei(klen, i => row[i])
    umap[oracle_encode_tuple(keys)] = row[klen]
  }
  for row in lower {
    let klen = row.length() - 1
    let keys = Array::makei(klen, i => row[i])
    let k_enc = oracle_encode_tuple(keys)
    match umap.get(k_enc) {
      None => fail("lower bound key missing from upper bound table")
      Some(uv) => {
        let lv = row[klen]
        let li = oracle_to_lattice_interval(lv)
        let ui = oracle_to_lattice_interval(uv)
        assert_true(@lattice.Lattice::leq(li, ui))
      }
    }
  }
}

///|
test "stage9 wbtest T1: ValTable binary-search threshold widening parity with @lattice linear scan" {
  let vt = new_val_table()
  let raw_cases : Array[Array[Int64]] = [
    [],
    [0L],
    [100L, 10L, 10L, -5L, 0L, 50L, -5L],
    [@int64.MAX_VALUE, @int64.MIN_VALUE, 0L, @int64.MIN_VALUE],
    [-1000L, -10L, -1L, 1L, 10L, 1000L],
  ]
  let vals : Array[Value] = [
    IntervalEmpty,
    Interval(lo=None, hi=None),
    Interval(lo=Some(0L), hi=Some(0L)),
    Interval(lo=Some(0L), hi=Some(5L)),
    Interval(lo=Some(-3L), hi=Some(10L)),
    Interval(lo=Some(-10L), hi=Some(100L)),
    Interval(lo=Some(@int64.MIN_VALUE), hi=Some(@int64.MIN_VALUE)),
    Interval(lo=Some(@int64.MAX_VALUE), hi=Some(@int64.MAX_VALUE)),
    Interval(lo=None, hi=Some(0L)),
    Interval(lo=Some(0L), hi=None),
  ]
  for raw_ts in raw_cases {
    let norm_ts = normalize_widen_thresholds(raw_ts)
    for va in vals {
      let ida = vt.intern_value(va)
      let la = oracle_to_lattice_interval(va)
      for vb in vals {
        let idb = vt.intern_value(vb)
        let lb = oracle_to_lattice_interval(vb)
        let got_w = vt.materialize(
          vt.interval_widen_thresholds(ida, idb, norm_ts),
        )
        let exp_w = oracle_from_lattice_interval(
          la.widen_with_thresholds(lb, raw_ts),
        )
        assert_eq(got_w, exp_w)
        // Also verify interval_meet and interval_narrow against @lattice::meet
        let got_m = vt.materialize(vt.interval_meet(ida, idb))
        let exp_m = oracle_from_lattice_interval(la.meet(lb))
        assert_eq(got_m, exp_m)
        let got_n = vt.materialize(vt.interval_narrow(ida, idb))
        assert_eq(got_n, exp_m)
      }
    }
  }
}

///|
test "stage9 wbtest T2: hand-calculated loop narrowing (iv_meet vs iv_lo_le) + Tier-2 Kleene bounds" {
  // Program A: explicit domain-narrowing guard `iv_meet(r, iv_le(99))`
  let prog_meet =
    #|lat Loop(k: Str; r: Interval).
    #|Loop("i"; iv(0, 0)).
    #|Loop("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Loop("i"; r).

  // 1. Widen-only (narrow_iterations = 0)
  let eng_widen = Engine::new(
    config=EngineConfig::new(widen_delay=3, narrow_iterations=0),
  )
  eng_widen.load_program(prog_meet)
  let st_w = eng_widen.run()
  assert_true(st_w.widening_applied() > 0)
  assert_eq(st_w.narrowing_applied(), 0)
  let rows_widen = eng_widen.query("Loop")
  assert_eq(rows_widen, [[Str("i"), Interval(lo=Some(0L), hi=None)]])

  // 2. Widen + Narrow (narrow_iterations = 4) with provenance enabled
  let eng_narrow = Engine::new(
    config=EngineConfig::new(
      widen_delay=3,
      narrow_iterations=4,
      enable_provenance=true,
    ),
  )
  eng_narrow.load_program(prog_meet)
  let st_n = eng_narrow.run()
  assert_true(st_n.widening_applied() > 0)
  assert_eq(st_n.narrowing_applied(), 1)
  let rows_narrow = eng_narrow.query("Loop")
  assert_eq(rows_narrow, [[Str("i"), Interval(lo=Some(0L), hi=Some(100L))]])

  // Verify RefOracle parity + fixpoint closure + bounded Kleene lower bound
  let oracle = new_ref_oracle(widen_delay=3, narrow_iterations=4)
  oracle.load_program(prog_meet)
  let o_st = oracle.run()
  assert_eq(oracle.query("Loop"), rows_narrow)
  assert_eq(o_st.narrowing_applied, st_n.narrowing_applied())
  assert_true(oracle.verify_fixpoint_closure())

  let kleene = new_ref_oracle()
  kleene.load_program(prog_meet)
  kleene.run_bounded_kleene(105)
  let rows_kleene = kleene.query("Loop")
  assert_eq(rows_kleene, [[Str("i"), Interval(lo=Some(0L), hi=Some(100L))]])
  // I_Kleene,M <= I*_narrow < I*_widen
  assert_rows_interval_leq(rows_kleene, rows_narrow)
  assert_rows_interval_leq(rows_narrow, rows_widen)
  assert_true(rows_narrow != rows_widen)

  // Verify ProofNode::Narrowed DAG root & acyclicity
  let dag = eng_narrow.explain("Loop", [Str("i")]).unwrap()
  let exp_val = encode_value_json(
    Interval(lo=Some(0L), hi=Some(100L)),
    AsString,
  )
  let (saw_n, saw_w) = assert_narrow_dag_acyclic_and_matches(dag, exp_val)
  assert_true(saw_n)
  assert_true(saw_w)

  // Program B: contrast with pure boolean predicate `iv_lo_le(r, 99)` (does NOT shrink r)
  let prog_bool =
    #|lat Loop(k: Str; r: Interval).
    #|Loop("i"; iv(0, 0)).
    #|Loop("i"; iv_add(r, iv(1, 1))) :- Loop("i"; r), iv_lo_le(r, 99).
  let eng_bool = Engine::new(
    config=EngineConfig::new(widen_delay=3, narrow_iterations=4),
  )
  eng_bool.load_program(prog_bool)
  let st_b = eng_bool.run()
  assert_eq(st_b.narrowing_applied(), 0)
  assert_eq(eng_bool.query("Loop"), [[Str("i"), Interval(lo=Some(0L), hi=None)]])
}

///|
test "stage9 wbtest T3: multi-step 2-relation SCC narrowing & threshold paradox resolution (P0-A2)" {
  // Mutual recursion A <-> B with thresholds [0, 128] (Option B tightens A=[0,100], B=[0,101] in 2 steps!)
  let prog =
    #|lat A(k: Str; r: Interval).
    #|lat B(k: Str; r: Interval).
    #|A("x"; iv(0, 0)).
    #|B("x"; iv(0, 0)).
    #|A("x"; iv_meet(r, iv_le(100))) :- B("x"; r).
    #|B("x"; iv_add(r, iv(1, 1))) :- A("x"; r).

  let cfg = EngineConfig::new(
    widen_delay=1,
    narrow_iterations=5,
    widen_thresholds=[128L, 0L, 128L],
    enable_provenance=true,
  )
  let eng = Engine::new(config=cfg)
  eng.load_program(prog)
  let st = eng.run()
  assert_true(st.widening_applied() > 0)
  assert_true(st.narrowing_applied() >= 2)
  assert_eq(eng.query("A"), [[Str("x"), Interval(lo=Some(0L), hi=Some(100L))]])
  assert_eq(eng.query("B"), [[Str("x"), Interval(lo=Some(0L), hi=Some(101L))]])

  // Must match RefOracle 1:1 and pass fixpoint closure & Kleene lower bound
  let oracle = new_ref_oracle(
    widen_delay=1,
    narrow_iterations=5,
    widen_thresholds=[128L, 0L, 128L],
  )
  oracle.load_program(prog)
  let o_st = oracle.run()
  assert_eq(oracle.query("A"), eng.query("A"))
  assert_eq(oracle.query("B"), eng.query("B"))
  assert_eq(o_st.narrowing_applied, st.narrowing_applied())
  assert_true(oracle.verify_fixpoint_closure())

  // Multi-step proof DAG for B("x") MUST be acyclic and show final [0, 101]
  let dag_b = eng.explain("B", [Str("x")]).unwrap()
  let (saw_n, saw_w) = assert_narrow_dag_acyclic_and_matches(
    dag_b,
    encode_value_json(Interval(lo=Some(0L), hi=Some(101L)), AsString),
  )
  assert_true(saw_n)
  assert_true(saw_w)

  // Cascading 3-var loop (step 1 narrows i, step 2 narrows j, step 3 narrows k): directly catches P0-A2!
  let prog_cascade =
    #|lat V(name: Str; r: Interval).
    #|V("i"; iv(0, 0)).
    #|V("i"; iv_add(iv_meet(r, iv_le(9)), iv(1, 1))) :- V("i"; r).
    #|V("j"; r) :- V("i"; r).
    #|V("k"; r) :- V("j"; r).
  let eng_c = Engine::new(
    config=EngineConfig::new(widen_delay=2, narrow_iterations=5),
  )
  eng_c.load_program(prog_cascade)
  ignore(eng_c.run())
  let o_c = new_ref_oracle(widen_delay=2, narrow_iterations=5)
  o_c.load_program(prog_cascade)
  ignore(o_c.run())
  assert_eq(eng_c.query("V"), o_c.query("V"))
  assert_eq(eng_c.query("V"), [
    [Str("i"), Interval(lo=Some(0L), hi=Some(10L))],
    [Str("j"), Interval(lo=Some(0L), hi=Some(10L))],
    [Str("k"), Interval(lo=Some(0L), hi=Some(10L))],
  ])
  assert_true(o_c.verify_fixpoint_closure())
}

///|
test "stage9 wbtest T4: IntervalEmpty narrowing (P0-A5), absent keys, 0-arity & base-case rules" {
  // Dead-path guard narrows [0, +inf] -> IntervalEmpty without aborting in ValTable,
  // while 0-arity rule & base-case rule remain intact across narrowing steps.
  let prog =
    #|rel Seed(k: Str, lo: Int, hi: Int).
    #|lat Base(; r: Interval).
    #|lat Loop(k: Str; r: Interval).
    #|lat Dead(k: Str; r: Interval).
    #|Seed("i", 0, 0).
    #|Base(; iv(0, 0)) :- 1 == 1.
    #|Base(; iv_add(iv_meet(r, iv_le(4)), iv(1, 1))) :- Base(; r).
    #|Loop(k; iv(a, b)) :- Seed(k, a, b).
    #|Loop(k; iv_add(iv_meet(r, iv_le(9)), iv(1, 1))) :- Loop(k; r).
    #|Dead(k; iv_meet(r, iv_ge(200))) :- Loop(k; r).
    #|Dead(k; iv_add(d, iv(0, 0))) :- Dead(k; d).

  let eng = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=5,
      enable_provenance=true,
    ),
  )
  eng.load_program(prog)
  ignore(eng.run())

  let oracle = new_ref_oracle(widen_delay=2, narrow_iterations=5)
  oracle.load_program(prog)
  ignore(oracle.run())
  assert_eq(eng.query("Base"), oracle.query("Base"))
  assert_eq(eng.query("Loop"), oracle.query("Loop"))
  assert_eq(eng.query("Dead"), oracle.query("Dead"))
  assert_eq(eng.query("Base"), [[Interval(lo=Some(0L), hi=Some(5L))]])
  assert_eq(eng.query("Loop"), [[Str("i"), Interval(lo=Some(0L), hi=Some(10L))]])
  assert_eq(eng.query("Dead"), [[Str("i"), IntervalEmpty]])
  assert_true(oracle.verify_fixpoint_closure())

  // Absent-key test in same SCC: key "ghost" derived only when Loop >= 200 stays intact (sound!)
  let prog_absent =
    #|lat X(k: Str; r: Interval).
    #|X("i"; iv(0, 0)).
    #|X("i"; iv_add(iv_meet(r, iv_le(9)), iv(1, 1))) :- X("i"; r).
    #|X("ghost"; iv(1, 1)) :- X("i"; r), iv_hi_ge(r, 200).
  let eng_a = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=4,
      enable_provenance=true,
    ),
  )
  eng_a.load_program(prog_absent)
  ignore(eng_a.run())
  let o_a = new_ref_oracle(widen_delay=2, narrow_iterations=4)
  o_a.load_program(prog_absent)
  ignore(o_a.run())
  assert_eq(eng_a.query("X"), o_a.query("X"))
  assert_true(o_a.verify_fixpoint_closure())
  assert_eq(eng_a.query("X"), [
    [Str("ghost"), Interval(lo=Some(1L), hi=Some(1L))],
    [Str("i"), Interval(lo=Some(0L), hi=Some(10L))],
  ])
}

///|
test "stage9 wbtest T5: custom narrow valid, InvalidLatticeResult rollback, and widen-without-narrow" {
  // 1. Valid custom lattice with widen + narrow (capped Int up to 1000)
  let mk_cap_ops = fn(
    narrow_fn : ((Value, Value) -> Value raise DatalogError)?,
  ) -> LatticeOps {
    LatticeOps::new(
      join=(a, b) => {
        match (a, b) {
          (Int(x), Int(y)) => Int(if x > y { x } else { y })
          _ => raise DatalogError::type_mismatch("expected Int")
        }
      },
      widen=(old, joined) => {
        match (old, joined) {
          (Int(x), Int(y)) => if y > x { Int(1000L) } else { Int(x) }
          _ => raise DatalogError::type_mismatch("expected Int")
        }
      },
      narrow?=narrow_fn,
    )
  }
  let eng = Engine::new(
    config=EngineConfig::new(
      widen_delay=1,
      narrow_iterations=3,
      enable_provenance=true,
    ),
  )
  eng.register_lattice(
    "CapInt",
    mk_cap_ops(
      Some((old, rhs) => {
        match (old, rhs) {
          (Int(1000L), Int(r)) => Int(r)
          (Int(x), _) => Int(x)
          _ => raise DatalogError::type_mismatch("expected Int")
        }
      }),
    ),
  )
  eng.register_fn("step_cap", 1, is_monotone=true, args => {
    match args[0] {
      Int(v) => Int(if v < 10L { v + 1L } else { 10L })
      _ => raise DatalogError::type_mismatch("expected Int")
    }
  })
  eng.load_program(
    (
      #|lat C(k: Str; v: CapInt).
      #|C("a"; step_cap(v)) :- C("a"; v).
    ),
  )
  ignore(eng.add_fact("C", [Str("a"), Int(0L)]))
  let st = eng.run()
  assert_eq(eng.query("C"), [[Str("a"), Int(10L)]])
  assert_eq(st.narrowing_applied(), 1)
  let dag = eng.explain("C", [Str("a")]).unwrap()
  let (saw_n, saw_w) = assert_narrow_dag_acyclic_and_matches(
    dag,
    encode_value_json(Int(10L), AsString),
  )
  assert_true(saw_n)
  assert_true(saw_w)

  // 2. Broken custom narrow (< rhs) -> InvalidLatticeResult + aborted + clear_derived rollback!
  let eng_bad = Engine::new(
    config=EngineConfig::new(widen_delay=1, narrow_iterations=3),
  )
  eng_bad.register_lattice("BadLo", mk_cap_ops(Some((_, _) => Int(-1L))))
  eng_bad.register_fn("step_cap", 1, is_monotone=true, args => {
    match args[0] {
      Int(v) => Int(if v < 10L { v + 1L } else { 10L })
      _ => raise DatalogError::type_mismatch("expected Int")
    }
  })
  eng_bad.load_program(
    (
      #|lat C(k: Str; v: BadLo).
      #|C("a"; step_cap(v)) :- C("a"; v).
    ),
  )
  ignore(eng_bad.add_fact("C", [Str("a"), Int(0L)]))
  let pre_cells = eng_bad.stats().arena_cells()
  let err_lo = try {
    ignore(eng_bad.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_lo, Some(InvalidLatticeResult))
  assert_true(eng_bad.is_aborted())
  // fork() blocked while aborted
  let fork_err = try {
    ignore(eng_bad.fork())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(fork_err, Some(EngineAborted))
  eng_bad.clear_derived()
  assert_false(eng_bad.is_aborted())
  assert_eq(eng_bad.stats().narrowing_applied(), 0)
  // ValTable rolled back cleanly
  assert_true(eng_bad.stats().arena_cells() <= pre_cells)

  // 3. Broken custom narrow (> old) -> InvalidLatticeResult
  let eng_hi = Engine::new(
    config=EngineConfig::new(widen_delay=1, narrow_iterations=3),
  )
  eng_hi.register_lattice("BadHi", mk_cap_ops(Some((_, _) => Int(9999L))))
  eng_hi.register_fn("step_cap", 1, is_monotone=true, args => {
    match args[0] {
      Int(v) => Int(if v < 10L { v + 1L } else { 10L })
      _ => raise DatalogError::type_mismatch("expected Int")
    }
  })
  eng_hi.load_program(
    (
      #|lat C(k: Str; v: BadHi).
      #|C("a"; step_cap(v)) :- C("a"; v).
    ),
  )
  ignore(eng_hi.add_fact("C", [Str("a"), Int(0L)]))
  let err_hi = try {
    ignore(eng_hi.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_hi, Some(InvalidLatticeResult))

  // 4. Custom lattice with widen=Some, narrow=None (P1-1: MUST NOT waste iterations)
  let eng_nw0 = Engine::new(
    config=EngineConfig::new(widen_delay=1, narrow_iterations=0),
  )
  let eng_nw5 = Engine::new(
    config=EngineConfig::new(widen_delay=1, narrow_iterations=5),
  )
  eng_nw0.register_lattice("NoNarrow", mk_cap_ops(None))
  eng_nw5.register_lattice("NoNarrow", mk_cap_ops(None))
  let sf = fn(args : ArrayView[Value]) -> Value raise DatalogError {
    match args[0] {
      Int(v) => Int(if v < 10L { v + 1L } else { 10L })
      _ => raise DatalogError::type_mismatch("expected Int")
    }
  }
  eng_nw0.register_fn("step_cap", 1, is_monotone=true, sf)
  eng_nw5.register_fn("step_cap", 1, is_monotone=true, sf)
  let p_nn = "lat C(k: Str; v: NoNarrow). C(\"a\"; step_cap(v)) :- C(\"a\"; v)."
  eng_nw0.load_program(p_nn)
  eng_nw5.load_program(p_nn)
  ignore(eng_nw0.add_fact("C", [Str("a"), Int(0L)]))
  ignore(eng_nw5.add_fact("C", [Str("a"), Int(0L)]))
  let s0 = eng_nw0.run()
  let s5 = eng_nw5.run()
  assert_eq(s0.iterations(), s5.iterations())
  assert_eq(s5.narrowing_applied(), 0)

  // 5. `max_iterations` enforced inside narrowing phase (aborts cleanly)
  let eng_iter = Engine::new(
    config=EngineConfig::new(
      widen_delay=1,
      narrow_iterations=10,
      max_iterations=4,
    ),
  )
  eng_iter.load_program(
    (
      #|lat Loop(k: Str; r: Interval).
      #|Loop("i"; iv(0, 0)).
      #|Loop("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Loop("i"; r).
    ),
  )
  let iter_err = try {
    ignore(eng_iter.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(iter_err, Some(ResourceLimitExceeded))
  assert_true(eng_iter.is_aborted())
  eng_iter.clear_derived()
  assert_false(eng_iter.is_aborted())
}

///|
test "stage9 wbtest T6: tight max_proof_nodes GC during narrowing & no-op narrowing GC (P0-A1/A3)" {
  // Multi-key program where several keys widen and only some narrow (tests P0-A1 non-update cleanup
  // and on-demand compaction during narrowing under tight max_proof_nodes!)
  let src = StringBuilder()
  src.write_string("rel Key(k: Int, cap: Int).\n")
  src.write_string("lat Loop(k: Int; r: Interval).\n")
  for i = 0; i < 12; i = i + 1 {
    src.write_string("Key(\{i}, \{10 + i}).\n")
  }
  src.write_string("Loop(k; iv(0, 0)) :- Key(k, _).\n")
  src.write_string(
    "Loop(k; iv_add(iv_meet(r, iv_le(c)), iv(1, 1))) :- Loop(k; r), Key(k, c).\n",
  )
  // Run once with generous budget to see final live proof count, then tighten max_proof_nodes to force compaction!
  let eng_big = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=4,
      enable_provenance=true,
    ),
  )
  eng_big.load_program(src.to_string())
  ignore(eng_big.run())
  let live_nodes = eng_big.stats().proof_nodes()
  assert_true(live_nodes > 0)

  let eng_tight = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=4,
      enable_provenance=true,
      max_proof_nodes=live_nodes + 40,
    ),
  )
  eng_tight.load_program(src.to_string())
  ignore(eng_tight.run())
  assert_eq(eng_tight.query("Loop"), eng_big.query("Loop"))
  for i = 0; i < 12; i = i + 1 {
    let dag = eng_tight.explain("Loop", [Int(i.to_int64())]).unwrap()
    let exp_hi = (11 + i).to_int64()
    let (saw_n, saw_w) = assert_narrow_dag_acyclic_and_matches(
      dag,
      encode_value_json(Interval(lo=Some(0L), hi=Some(exp_hi)), AsString),
    )
    assert_true(saw_n)
    assert_true(saw_w)
  }

  // P0-A3: No-op narrowing step on > 4,096 & < 65,536 proof nodes MUST still compact via `any_narrowing_ran`!
  let prog_noop = StringBuilder()
  prog_noop.write_string("rel Key(k: Int).\n")
  prog_noop.write_string("lat Loop(k: Int; r: Interval).\n")
  for i = 0; i < 650; i = i + 1 {
    prog_noop.write_string("Key(\{i}).\n")
  }
  prog_noop.write_string("Loop(k; iv(0, 0)) :- Key(k).\n")
  prog_noop.write_string("Loop(k; iv_add(r, iv(1, 1))) :- Loop(k; r).\n")
  let eng_no_n = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=0,
      enable_provenance=true,
    ),
  )
  let eng_noop = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=3,
      enable_provenance=true,
    ),
  )
  eng_no_n.load_program(prog_noop.to_string())
  eng_noop.load_program(prog_noop.to_string())
  let st_no_n = eng_no_n.run()
  let st_noop = eng_noop.run()
  assert_true(st_no_n.proof_nodes() > 4096 && st_no_n.proof_nodes() < 65_536)
  assert_eq(st_noop.narrowing_applied(), 0)
  // After end-of-run compaction, dead narrowing nodes are completely reclaimed!
  assert_eq(st_noop.proof_nodes(), st_no_n.proof_nodes())
}

///|
test "stage9 wbtest T7: 20-round incremental + retract zero-leak soak with provenance + narrowing" {
  let prog =
    #|rel Seed(k: Str, init: Int, cap: Int).
    #|lat Loop(k: Str; r: Interval).
    #|Seed("a", 0, 20).
    #|Seed("b", 0, 40).
    #|Loop(k; iv(lo, lo)) :- Seed(k, lo, _).
    #|Loop(k; iv_add(iv_meet(r, iv_le(c)), iv(1, 1))) :- Loop(k; r), Seed(k, _, c).
  let eng = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      narrow_iterations=4,
      widen_thresholds=[0L, 10L, 50L],
      enable_provenance=true,
    ),
  )
  eng.load_program(prog)
  let base = eng.run()
  assert_eq(eng.query("Loop"), [
    [Str("a"), Interval(lo=Some(0L), hi=Some(21L))],
    [Str("b"), Interval(lo=Some(0L), hi=Some(41L))],
  ])
  assert_true(base.narrowing_applied() >= 2)
  // Warm up the temporary fact string once so ValTable string pool is in steady state
  assert_true(eng.add_fact("Seed", [Str("tmp"), Int(0L), Int(30L)]))
  ignore(eng.run())
  assert_true(eng.retract("Seed", [Str("tmp"), Int(0L), Int(30L)]))
  let steady = eng.run()
  for _r = 0; _r < 20; _r = _r + 1 {
    assert_true(eng.add_fact("Seed", [Str("tmp"), Int(0L), Int(30L)]))
    let st_add = eng.run()
    assert_eq(st_add.total_facts(), 6)
    assert_true(eng.retract("Seed", [Str("tmp"), Int(0L), Int(30L)]))
    let st_ret = eng.run()
    assert_eq(st_ret.total_facts(), steady.total_facts())
    assert_eq(st_ret.proof_nodes(), steady.proof_nodes())
    assert_eq(st_ret.index_entries(), steady.index_entries())
    assert_eq(st_ret.arena_cells(), steady.arena_cells())
    assert_eq(st_ret.string_bytes(), steady.string_bytes())
    assert_eq(st_ret.narrowing_applied(), steady.narrowing_applied())
  }
}

///|
test "stage9 wbtest T8: fork() isolation & provenance=false vs true parity with DedupCut + narrowing" {
  // Include a dead-variable join so DedupCut activates when enable_provenance=false
  let prog =
    #|rel Tag(k: Str, dead: Int).
    #|lat Loop(k: Str; r: Interval).
    #|Tag("i", 1). Tag("i", 2). Tag("i", 3). Tag("i", 4).
    #|Loop("i"; iv(0, 0)).
    #|Loop(k; iv_add(iv_meet(r, iv_le(25)), iv(1, 1))) :- Tag(k, _), Loop(k; r).
  let cfg_off = EngineConfig::new(
    widen_delay=2,
    narrow_iterations=4,
    widen_thresholds=[0L, 64L],
    enable_provenance=false,
  )
  let cfg_on = EngineConfig::new(
    widen_delay=2,
    narrow_iterations=4,
    widen_thresholds=[0L, 64L],
    enable_provenance=true,
  )
  let e_off = Engine::new(config=cfg_off)
  let e_on = Engine::new(config=cfg_on)
  e_off.load_program(prog)
  e_on.load_program(prog)
  let s_off = e_off.run()
  let s_on = e_on.run()
  assert_eq(e_off.query("Loop"), e_on.query("Loop"))
  assert_eq(e_off.query("Loop"), [[Str("i"), Interval(lo=Some(0L), hi=Some(26L))]])
  assert_eq(s_off.narrowing_applied(), s_on.narrowing_applied())

  // Fork from e_on, mutate child, verify parent unchanged
  let child = e_on.fork()
  assert_eq(child.stats().narrowing_applied(), s_on.narrowing_applied())
  assert_true(child.add_fact("Loop", [Str("i"), Interval(lo=Some(-10L), hi=Some(0L))]))
  ignore(child.run())
  assert_eq(child.query("Loop"), [
    [Str("i"), Interval(lo=Some(-10L), hi=Some(26L))],
  ])
  assert_eq(e_on.query("Loop"), [[Str("i"), Interval(lo=Some(0L), hi=Some(26L))]])
  let p_dag = e_on.explain("Loop", [Str("i")]).unwrap()
  let (saw_n, _) = assert_narrow_dag_acyclic_and_matches(
    p_dag,
    encode_value_json(Interval(lo=Some(0L), hi=Some(26L)), AsString),
  )
  assert_true(saw_n)
}

///|
test "stage9 wbtest T9: 100U randomized narrowing + threshold-widening differential vs RefOracle" {
  let rng = @splitmix.RandomState(seed=0x5909_2026_0220_0009UL)
  let mut widened_cases = 0
  let mut narrowed_cases = 0
  let mut strict_improved = 0
  for case_i = 0; case_i < 100; case_i = case_i + 1 {
    let init_lo = (rng.next_uint() % 5U).reinterpret_as_int() - 2 // [-2, 2]
    let step_hi = 1 + (rng.next_uint() % 3U).reinterpret_as_int() // [1, 3]
    let guard_hi = 10 + (rng.next_uint() % 30U).reinterpret_as_int() // [10, 39]
    let guard_lo = -10 - (rng.next_uint() % 20U).reinterpret_as_int() // [-29, -10]
    let wdelay = (rng.next_uint() % 3U).reinterpret_as_int() // 0..2
    let n_iters = 2 + (rng.next_uint() % 4U).reinterpret_as_int() // 2..5
    let use_thresh = rng.next_uint() % 2U == 0U
    let ts : Array[Int64] = if use_thresh {
      let t1 = (guard_hi + 20).to_int64()
      let t2 = (guard_lo - 15).to_int64()
      [t1, 0L, t2, t1] // intentionally unsorted & duplicated
    } else {
      []
    }
    let family = case_i % 4
    let prog = match family {
      0 =>
        // Single-relation upper-guarded loop
        (
          $|lat L(k: Str; r: Interval).
          $|L("x"; iv(\{init_lo}, \{init_lo})).
          $|L("x"; iv_add(iv_meet(r, iv_le(\{guard_hi})), iv(0, \{step_hi}))) :- L("x"; r).
        )
      1 =>
        // Two-sided guarded loop (growing both down and up)
        (
          $|lat L(k: Str; r: Interval).
          $|L("x"; iv(\{init_lo}, \{init_lo})).
          $|L("x"; iv_add(iv_meet(r, iv_le(\{guard_hi})), iv(0, \{step_hi}))) :- L("x"; r).
          $|L("x"; iv_sub(iv_meet(r, iv_ge(\{guard_lo})), iv(0, \{step_hi}))) :- L("x"; r).
        )
      2 =>
        // Mutually recursive 2-relation SCC A <-> B
        (
          $|lat L(k: Str; r: Interval).
          $|lat M(k: Str; r: Interval).
          $|L("x"; iv(\{init_lo}, \{init_lo})).
          $|M("x"; iv(\{init_lo}, \{init_lo})).
          $|L("x"; iv_meet(r, iv_lt(\{guard_hi + 1}))) :- M("x"; r).
          $|M("x"; iv_add(r, iv(0, \{step_hi}))) :- L("x"; r).
        )
      _ =>
        // Multi-key guarded loop with iv_join & bounded guards
        (
          $|rel Cfg(k: Str, cap: Int).
          $|lat L(k: Str; r: Interval).
          $|Cfg("a", \{guard_hi}).
          $|Cfg("b", \{guard_hi + 5}).
          $|L(k; iv(\{init_lo}, \{init_lo})) :- Cfg(k, _).
          $|L(k; iv_join(iv_meet(r, iv_le(c)), iv_add(iv_meet(r, iv_le(c)), iv(0, \{step_hi})))) :- L(k; r), Cfg(k, c).
        )
    }

    // 1. Widen-only baseline
    let eng_w = Engine::new(
      config=EngineConfig::new(
        widen_delay=wdelay,
        narrow_iterations=0,
        widen_thresholds=ts,
      ),
    )
    eng_w.load_program(prog)
    let st_w = eng_w.run()
    let rows_w = eng_w.query("L")

    // 2. Engine (prov=false) + Engine (prov=true) + RefOracle
    let eng_off = Engine::new(
      config=EngineConfig::new(
        widen_delay=wdelay,
        narrow_iterations=n_iters,
        widen_thresholds=ts,
        enable_provenance=false,
      ),
    )
    let eng_on = Engine::new(
      config=EngineConfig::new(
        widen_delay=wdelay,
        narrow_iterations=n_iters,
        widen_thresholds=ts,
        enable_provenance=true,
      ),
    )
    let oracle = new_ref_oracle(
      widen_delay=wdelay,
      narrow_iterations=n_iters,
      widen_thresholds=ts,
    )
    eng_off.load_program(prog)
    eng_on.load_program(prog)
    oracle.load_program(prog)
    let st_off = eng_off.run()
    let st_on = eng_on.run()
    let st_o = oracle.run()

    let rows_off = eng_off.query("L")
    let rows_on = eng_on.query("L")
    let rows_o = oracle.query("L")
    assert_eq(rows_off, rows_on)
    assert_eq(rows_off, rows_o)
    assert_eq(st_off.narrowing_applied(), st_on.narrowing_applied())
    assert_eq(st_off.narrowing_applied(), st_o.narrowing_applied)
    assert_true(oracle.verify_fixpoint_closure())

    // Bounded Kleene lower bound: I_Kleene,15 <= I*_narrow <= I*_widen
    let kleene = new_ref_oracle()
    kleene.load_program(prog)
    kleene.run_bounded_kleene(15)
    let rows_k = kleene.query("L")
    assert_rows_interval_leq(rows_k, rows_off)
    assert_rows_interval_leq(rows_off, rows_w)

    if st_w.widening_applied() > 0 {
      widened_cases += 1
    }
    if st_off.narrowing_applied() > 0 {
      narrowed_cases += 1
    }
    if rows_off != rows_w {
      strict_improved += 1
    }
  }
  assert_true(widened_cases >= 80)
  assert_true(narrowed_cases >= 75)
  assert_true(strict_improved >= 75)
}
