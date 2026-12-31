///|
/// White-box tests for Issue #97:
/// - O(1) point lookups (`count_rows`, `contains_key`, `query_key`, `query_key_row`)
///   with strict zero `ValTable` allocation on hit and miss
/// - Atomic 1-epoch `add_facts`
/// - `needs_run()` including widenable recursive `Interval` relations (C3)
/// - `RowView` completeness (`col_name`, `col_names`, `get_set`, `get_interval`, `get_custom`)
/// - Empty-name `E004` parity in `register_lattice` / `register_fn` (C1)

///|
test "issue97: register_lattice and register_fn reject empty names with E004" {
  let eng = Engine::new()
  let res_lat : Result[Unit, DatalogError] = try
    Ok(
      eng.register_lattice(
        "",
        LatticeOps::new(join=(a, _b) => a),
      ),
    )
  catch {
    e => Err(e)
  }
  match res_lat {
    Err(e) => {
      assert_eq(e.kind(), TypeMismatch)
      assert_eq(e.code(), "E004")
    }
    Ok(_) => fail("expected E004 for empty custom lattice name")
  }

  let res_fn : Result[Unit, DatalogError] = try
    Ok(eng.register_fn("", 1, _args => Int(0L)))
  catch {
    e => Err(e)
  }
  match res_fn {
    Err(e) => {
      assert_eq(e.kind(), TypeMismatch)
      assert_eq(e.code(), "E004")
    }
    Ok(_) => fail("expected E004 for empty custom function name")
  }
}

///|
test "issue97: point lookup zero ValTable allocation on hit, miss, and errors" {
  let eng = Engine::new(
    config=EngineConfig::new(enable_provenance=true),
  )
  eng.register_lattice(
    "KeepFirst",
    LatticeOps::new(join=(a, _b) => a),
  )
  eng.load_program(
    (
      #|rel User(id: Str, score: Int).
      #|rel Flag().
      #|lat Dist(u: Str; d: Min<Int>).
      #|lat Tags(k: Str; s: SetUnion).
      #|lat Range(k: Str; r: Interval).
      #|lat Blob(k: Str; c: KeepFirst).
      #|User("alice", 10).
      #|User("bob", 20).
      #|Flag().
      #|Dist("s"; 5).
      #|Tags("t1"; set["b", "a"]).
      #|Range("r1"; iv(1, 10)).
    ),
  )
  ignore(eng.add_fact("Blob", [Str("b1"), Custom(tag=7, payload=b"\xDE\xAD")]))
  ignore(eng.run())

  assert_eq(eng.count_rows("User"), 2)
  assert_eq(eng.count_rows("Flag"), 1)
  assert_eq(eng.count_rows("Dist"), 1)
  assert_eq(eng.count_rows("Tags"), 1)
  assert_eq(eng.count_rows("Range"), 1)
  assert_eq(eng.count_rows("Blob"), 1)

  // Snapshot ALL ValTable pool counters before lookups
  let cells0 = eng.vt.total_arena_cells()
  let str_bytes0 = eng.vt.string_bytes
  let str_len0 = eng.vt.strings.length()
  let i64_len0 = eng.vt.int64s.length()
  let f64_len0 = eng.vt.floats.length()
  let set_len0 = eng.vt.set_offsets.length()
  let iv_len0 = eng.vt.iv_flags.length()
  let ext_len0 = eng.vt.exts.length()

  // Hits
  assert_true(eng.contains_key("User", [Str("alice"), Int(10L)]))
  assert_true(eng.contains_key("Flag", []))
  assert_true(eng.contains_key("Dist", [Str("s")]))
  assert_eq(eng.query_key("User", [Str("bob"), Int(20L)]), Some([Str("bob"), Int(20L)]))
  assert_eq(eng.query_key("Flag", []), Some([]))
  assert_eq(eng.query_key("Dist", [Str("s")]), Some([Str("s"), Int(5L)]))
  assert_eq(eng.query_key("Tags", [Str("t1")]), Some([Str("t1"), Set([Str("a"), Str("b")])]))
  assert_eq(
    eng.query_key("Range", [Str("r1")]),
    Some([Str("r1"), Interval(lo=Some(1L), hi=Some(10L))]),
  )
  assert_eq(
    eng.query_key("Blob", [Str("b1")]),
    Some([Str("b1"), Custom(tag=7, payload=b"\xDE\xAD")]),
  )

  // Misses with brand-new unseen strings / big ints
  assert_false(eng.contains_key("User", [Str("unseen_user_xyz"), Int(9_000_000_000_000L)]))
  assert_eq(eng.query_key("User", [Str("another_unseen"), Int(10L)]), None)
  assert_true(eng.query_key_row("Dist", [Str("unseen_node")]) is None)

  // Wrong key column type EVEN WHEN another column is unseen must raise E004 without interning
  let bad_ty : Result[Bool, DatalogError] = try
    Ok(eng.contains_key("User", [Int(123L), Str("unseen_wrong_col")]))
  catch {
    e => Err(e)
  }
  match bad_ty {
    Err(e) => assert_eq(e.kind(), TypeMismatch)
    Ok(_) => fail("expected TypeMismatch on wrong key column types")
  }

  // Wrong arity raises E004
  let bad_arity : Result[Array[Value]?, DatalogError] = try
    Ok(eng.query_key("Dist", [Str("s"), Int(5L)]))
  catch {
    e => Err(e)
  }
  match bad_arity {
    Err(e) => assert_eq(e.kind(), TypeMismatch)
    Ok(_) => fail("expected TypeMismatch on key arity mismatch")
  }

  // Unknown relation raises E005
  let bad_rel : Result[Int32, DatalogError] = try
    Ok(eng.count_rows("NoSuchRel"))
  catch {
    e => Err(e)
  }
  match bad_rel {
    Err(e) => assert_eq(e.kind(), UnknownRelation)
    Ok(_) => fail("expected UnknownRelation")
  }

  // NaN raises FloatNonFinite even on miss
  let nan = 0.0 / 0.0
  let bad_nan : Result[Bool, DatalogError] = try
    Ok(eng.contains_key("User", [Str("unseen_nan_probe"), Float(nan)]))
  catch {
    e => Err(e)
  }
  match bad_nan {
    Err(e) => assert_eq(e.kind(), FloatNonFinite)
    Ok(_) => fail("expected FloatNonFinite on NaN key")
  }

  // Verify STRICT ZERO ValTable pool mutation across every single probe above
  assert_eq(eng.vt.total_arena_cells(), cells0)
  assert_eq(eng.vt.string_bytes, str_bytes0)
  assert_eq(eng.vt.strings.length(), str_len0)
  assert_eq(eng.vt.int64s.length(), i64_len0)
  assert_eq(eng.vt.floats.length(), f64_len0)
  assert_eq(eng.vt.set_offsets.length(), set_len0)
  assert_eq(eng.vt.iv_flags.length(), iv_len0)
  assert_eq(eng.vt.exts.length(), ext_len0)

  // Verify point lookups survive compact_values() and fork()
  let forked = eng.fork()
  eng.compact_values()
  assert_true(eng.contains_key("Dist", [Str("s")]))
  assert_eq(eng.query_key("Tags", [Str("t1")]), Some([Str("t1"), Set([Str("a"), Str("b")])]))
  assert_eq(forked.query_key("Dist", [Str("s")]), Some([Str("s"), Int(5L)]))
}

///|
test "issue97: add_facts atomic rollback, 1-epoch batching, and lattice merge" {
  let eng = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_facts=10),
  )
  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str).
      #|lat Cost(k: Str; c: Min<Int>).
    ),
  )
  let ep0 = eng.global_epoch
  assert_eq(eng.add_facts("Edge", []), 0)
  assert_eq(eng.global_epoch, ep0)

  // Batch of 3 novel rows + 1 duplicate inside batch -> consumes exactly 1 epoch, returns 3
  let added = eng.add_facts("Edge", [
    [Str("a"), Str("b")],
    [Str("b"), Str("c")],
    [Str("a"), Str("b")],
    [Str("c"), Str("d")],
  ])
  assert_eq(added, 3)
  assert_eq(eng.count_rows("Edge"), 3)
  assert_eq(eng.global_epoch, ep0 + 1)

  // All-duplicate batch -> returns 0 and consumes 0 epochs
  let ep1 = eng.global_epoch
  assert_eq(
    eng.add_facts("Edge", [[Str("a"), Str("b")], [Str("c"), Str("d")]]),
    0,
  )
  assert_eq(eng.global_epoch, ep1)

  // Mid-batch type error rolls back BOTH ValTable and table state completely
  let cells_before = eng.vt.total_arena_cells()
  let strs_before = eng.vt.strings.length()
  let facts_before = eng.total_facts
  let bad_batch : Result[Int32, DatalogError] = try
    Ok(
      eng.add_facts("Edge", [
        [Str("brand_new_u"), Str("brand_new_v")],
        [Str("bad_row"), Int(42L)],
      ]),
    )
  catch {
    e => Err(e)
  }
  match bad_batch {
    Err(e) => assert_eq(e.kind(), TypeMismatch)
    Ok(_) => fail("expected TypeMismatch for mid-batch invalid row")
  }
  assert_false(eng.is_aborted())
  assert_eq(eng.count_rows("Edge"), 3)
  assert_eq(eng.total_facts, facts_before)
  assert_eq(eng.global_epoch, ep1)
  assert_eq(eng.vt.total_arena_cells(), cells_before)
  assert_eq(eng.vt.strings.length(), strs_before)
  assert_false(eng.contains_key("Edge", [Str("brand_new_u"), Str("brand_new_v")]))

  // Mid-batch max_facts overflow rolls back completely
  let too_many : Array[Array[Value]] = []
  for i = 0; i < 9; i = i + 1 {
    too_many.push([Str("x\{i}"), Str("y\{i}")])
  }
  let over_res : Result[Int32, DatalogError] = try
    Ok(eng.add_facts("Edge", too_many))
  catch {
    e => Err(e)
  }
  match over_res {
    Err(e) => assert_eq(e.kind(), ResourceLimitExceeded)
    Ok(_) => fail("expected ResourceLimitExceeded on max_facts overflow")
  }
  assert_eq(eng.count_rows("Edge"), 3)
  assert_eq(eng.vt.strings.length(), strs_before)

  // Lattice batch merge + provenance
  let ep2 = eng.global_epoch
  let lat_added = eng.add_facts("Cost", [
    [Str("k1"), Int(20L)],
    [Str("k1"), Int(7L)],
    [Str("k1"), Int(12L)],
  ])
  assert_eq(lat_added, 3)
  assert_eq(eng.global_epoch, ep2 + 1)
  assert_eq(eng.query_key("Cost", [Str("k1")]), Some([Str("k1"), Int(7L)]))
  assert_true(eng.explain("Cost", [Str("k1")]) is Some(_))
}

///|
test "issue97: needs_run reflects dirty, widenable-staged (C3), retracted, and aborted states" {
  let eng = Engine::new()
  assert_false(eng.needs_run())

  // Pure EDB relation with 0 rules: already materialized, no run needed
  eng.load_program("rel Pure(x: Int). Pure(1).")
  assert_false(eng.needs_run())

  // Add rules + widenable recursive Interval relation (C3)
  eng.load_program(
    (
      #|rel Out(x: Int).
      #|rel Isolated(x: Int).
      #|lat R(k: Str; r: Interval).
      #|Out(x) :- Pure(x).
      #|R(k; iv_add(iv_meet(r, iv_le(5)), iv(1, 1))) :- R(k; r).
    ),
  )
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())
  assert_eq(eng.count_rows("Out"), 1)

  // Adding to an isolated pure-EDB relation that feeds no rule does not require run()
  ignore(eng.add_fact("Isolated", [Int(99L)]))
  assert_false(eng.needs_run())

  // Adding to Pure feeds Out -> needs_run() becomes true
  ignore(eng.add_fact("Pure", [Int(2L)]))
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())
  assert_eq(eng.count_rows("Out"), 2)

  // C3: adding fact to widenable recursive Interval relation stages in EDB only -> needs_run() true
  assert_true(
    eng.add_fact("R", [Str("a"), Interval(lo=Some(0L), hi=Some(0L))]),
  )
  assert_false(eng.contains_key("R", [Str("a")]))
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())
  assert_true(eng.contains_key("R", [Str("a")]))

  // C3 via add_facts too
  assert_eq(
    eng.add_facts("R", [[Str("b"), Interval(lo=Some(2L), hi=Some(3L))]]),
    1,
  )
  assert_false(eng.contains_key("R", [Str("b")]))
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())
  assert_true(eng.contains_key("R", [Str("b")]))

  // Retracting absent fact keeps needs_run() false; retracting existing sets it true
  assert_false(eng.retract("Pure", [Int(999L)]))
  assert_false(eng.needs_run())
  assert_true(eng.retract("Pure", [Int(2L)]))
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())

  // clear_derived sets needs_run() true; reset() sets it false
  eng.clear_derived()
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())
  eng.reset()
  assert_false(eng.needs_run())
}

///|
test "issue97: RowView col_name, col_names, get_set, get_interval, get_custom, and escape safety" {
  let eng = Engine::new()
  eng.register_lattice(
    "KeepFirst",
    LatticeOps::new(join=(a, _b) => a),
  )
  eng.load_program(
    (
      #|lat SetRel(id: Str; tags: SetUnion).
      #|lat IvRel(id: Str; rng: Interval).
      #|lat CustRel(id: Str; blob: KeepFirst).
    ),
  )
  ignore(
    eng.add_fact(
      "SetRel",
      [Str("s1"), Set([Str("z"), Int(1L), Set([Str("inner")])])],
    ),
  )
  ignore(eng.add_fact("IvRel", [Str("empty"), IntervalEmpty]))
  ignore(eng.add_fact("IvRel", [Str("bounded"), Interval(lo=Some(-5L), hi=Some(10L))]))
  ignore(eng.add_fact("IvRel", [Str("neg_inf"), Interval(lo=None, hi=Some(42L))]))
  ignore(eng.add_fact("IvRel", [Str("pos_inf"), Interval(lo=Some(7L), hi=None)]))
  ignore(eng.add_fact("IvRel", [Str("all"), Interval(lo=None, hi=None)]))
  ignore(eng.add_fact("CustRel", [Str("c1"), Custom(tag=99, payload=b"\x01\x02\xFF")]))
  ignore(eng.run())

  // col_name & col_names (defensive copy)
  let rv_set = eng.query_key_row("SetRel", [Str("s1")]).unwrap()
  assert_eq(rv_set.col_name(0), Some("id"))
  assert_eq(rv_set.col_name(1), Some("tags"))
  assert_eq(rv_set.col_name(-1), None)
  assert_eq(rv_set.col_name(2), None)
  let names = rv_set.col_names()
  assert_eq(names, ["id", "tags"])
  names[0] = "mutated"
  assert_eq(rv_set.col_name(0), Some("id"))

  // get_set + mismatch + OOB
  assert_eq(rv_set.get_set(1), [Int(1L), Str("z"), Set([Str("inner")])])
  let wrong_set : Result[Array[Value], DatalogError] = try
    Ok(rv_set.get_set(0))
  catch {
    e => Err(e)
  }
  assert_true(wrong_set is Err(_))

  // get_interval across all 5 interval shapes
  assert_eq(eng.query_key_row("IvRel", [Str("empty")]).unwrap().get_interval(1), None)
  assert_eq(
    eng.query_key_row("IvRel", [Str("bounded")]).unwrap().get_interval(1),
    Some((Some(-5L), Some(10L))),
  )
  assert_eq(
    eng.query_key_row("IvRel", [Str("neg_inf")]).unwrap().get_interval(1),
    Some((None, Some(42L))),
  )
  assert_eq(
    eng.query_key_row("IvRel", [Str("pos_inf")]).unwrap().get_interval(1),
    Some((Some(7L), None)),
  )
  assert_eq(
    eng.query_key_row("IvRel", [Str("all")]).unwrap().get_interval(1),
    Some((None, None)),
  )
  let wrong_iv : Result[(Int64?, Int64?)?, DatalogError] = try
    Ok(rv_set.get_interval(1))
  catch {
    e => Err(e)
  }
  assert_true(wrong_iv is Err(_))

  // get_custom + escape safety across compact_values() and reset()
  let rv_cust = eng.query_key_row("CustRel", [Str("c1")]).unwrap()
  assert_eq(rv_cust.get_custom(1), (99, b"\x01\x02\xFF"))
  let wrong_cust : Result[(Int32, Bytes), DatalogError] = try
    Ok(rv_cust.get_custom(0))
  catch {
    e => Err(e)
  }
  assert_true(wrong_cust is Err(_))

  eng.compact_values()
  eng.reset()
  assert_eq(rv_cust.get_custom(1), (99, b"\x01\x02\xFF"))
  assert_eq(rv_set.get_set(1), [Int(1L), Str("z"), Set([Str("inner")])])
}

///|
test "issue97: aborted engine blocks point queries and add_facts with E018" {
  let eng = Engine::new()
  eng.load_program(
    (
      #|rel A(x: Int).
      #|rel B(x: Int).
      #|A(0).
      #|B(1 / x) :- A(x).
    ),
  )
  let run_res : Result[RunStats, DatalogError] = try Ok(eng.run()) catch {
    e => Err(e)
  }
  assert_true(run_res is Err(_))
  assert_true(eng.is_aborted())
  assert_true(eng.needs_run())

  let r1 : Result[Int32, DatalogError] = try Ok(eng.count_rows("A")) catch {
    e => Err(e)
  }
  let r2 : Result[Bool, DatalogError] = try
    Ok(eng.contains_key("A", [Int(0L)]))
  catch {
    e => Err(e)
  }
  let r3 : Result[Array[Value]?, DatalogError] = try
    Ok(eng.query_key("A", [Int(0L)]))
  catch {
    e => Err(e)
  }
  let r4 : Result[RowView?, DatalogError] = try
    Ok(eng.query_key_row("A", [Int(0L)]))
  catch {
    e => Err(e)
  }
  let r5 : Result[Int32, DatalogError] = try
    Ok(eng.add_facts("A", [[Int(1L)]]))
  catch {
    e => Err(e)
  }
  for kind in [
    r1.unwrap_err().kind(),
    r2.unwrap_err().kind(),
    r3.unwrap_err().kind(),
    r4.unwrap_err().kind(),
    r5.unwrap_err().kind(),
  ] {
    assert_eq(kind, EngineAborted)
  }
}
