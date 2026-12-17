///|
/// Blackbox Stage 8 (`v0.2.0`) end-to-end tests covering ONLY public `.mbti`:
/// - Skewed hub Andersen 3-way joins (with & without provenance)
/// - Triangle & cyclic intersection joins (skewed degrees, provenance parity)
/// - Multi-page Int/Float range scans (with retract, lattice overwrite, extreme values)
/// - Fallible suffix & error-barrier preservation
/// - `Engine::fork()` What-If isolation across Stage 8 optimizer paths

///|
test "stage8 blackbox: skewed triangle join parity and explain() on all 3 premises" {
  let src = StringBuilder()
  src.write_string("rel E(u: Int, v: Int).\n")
  src.write_string("rel Tri(x: Int, y: Int, z: Int).\n")
  // Asymmetric star: node 0 -> 1..40, node 1 -> 2..5, node 2 -> 3..5, node 3 -> 4,5
  for k = 1; k <= 40; k = k + 1 {
    src.write_string("E(0, \{k}).\n")
  }
  for k = 2; k <= 5; k = k + 1 {
    src.write_string("E(1, \{k}).\n")
  }
  for k = 3; k <= 5; k = k + 1 {
    src.write_string("E(2, \{k}).\n")
  }
  src.write_string("E(3, 4).\nE(3, 5).\n")
  src.write_string("Tri(x, y, z) :- E(x, y), E(y, z), E(x, z).\n")

  let eng_fast = @latticelog.Engine::new()
  eng_fast.load_program(src.to_string())
  ignore(eng_fast.run())

  let eng_prov = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng_prov.load_program(src.to_string())
  ignore(eng_prov.run())

  let fast_rows = eng_fast.query("Tri")
  let prov_rows = eng_prov.query("Tri")
  assert_eq(fast_rows, prov_rows)
  // Expected triangles:
  // (0,1,2..5)=4, (0,2,3..5)=3, (0,3,4..5)=2, (1,2,3..5)=3, (1,3,4..5)=2, (2,3,4..5)=2 => 16
  assert_eq(fast_rows.length(), 16)
  for row in prov_rows {
    let dag = eng_prov.explain("Tri", row).unwrap().stringify()
    assert_true(dag.contains("\"RuleDerivation\""))
    assert_true(dag.contains("\"EdbFact\""))
  }
}

///|
test "stage8 blackbox: multi-page range queries with retract, lat overwrite, and fork isolation" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Metric(id: Int, val: Int, ratio: Float).
      #|lat Best(k: Int; cost: Min<Int>).
      #|rel HighMetric(id: Int, val: Int).
      #|rel GoodRatio(id: Int).
      #|rel Cheap(k: Int, cost: Int).
      #|HighMetric(id, v) :- Metric(id, v, _), v >= 2400 && v <= 2410.
      #|GoodRatio(id) :- Metric(id, _, r), r > 2.5, r <= 2.6.
      #|Cheap(k, c) :- Best(k; c), c < 20.
    ),
  )
  for i = 0; i < 3100; i = i + 1 {
    ignore(
      eng.add_fact("Metric", [
        Int(i.to_int64()),
        Int(i.to_int64()),
        Float(i.to_double() / 1000.0),
      ]),
    )
    ignore(eng.add_fact("Best", [Int(i.to_int64()), Int(500L)]))
  }
  ignore(eng.run())
  assert_eq(eng.query("HighMetric").length(), 11) // 2400..2410 inclusive
  assert_eq(eng.query("GoodRatio").length(), 100) // 2501..2600
  assert_eq(eng.query("Cheap").length(), 0)

  // Fork What-If branch: update Best on Page 0 & retract a HighMetric row
  let branch = eng.fork()
  assert_true(branch.add_fact("Best", [Int(42L), Int(7L)]))
  assert_true(branch.retract("Metric", [Int(2405L), Int(2405L), Float(2.405)]))
  ignore(branch.run())
  assert_eq(branch.query("Cheap"), [[Int(42L), Int(7L)]])
  assert_eq(branch.query("HighMetric").length(), 10)

  // Parent remains untouched
  assert_eq(eng.query("Cheap").length(), 0)
  assert_eq(eng.query("HighMetric").length(), 11)
}

///|
test "stage8 blackbox: fallible suffix and range filter error-barrier semantics preserved" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Row(k: Int, d: Int, x: Int).
      #|rel Out(k: Int, q: Int).
      #|Out(k, q) :- Row(k, d, x), let q = 100 / d, x < 10.
    ),
  )
  // Put 2,000 rows all with x >= 5000, including one with d = 0
  for i = 0; i < 2000; i = i + 1 {
    let d = if i == 1500 { 0 } else { 1 }
    ignore(
      eng.add_fact("Row", [
        Int(i.to_int64()),
        Int(d.to_int64()),
        Int((5000 + i).to_int64()),
      ]),
    )
  }
  let res = try {
    ignore(eng.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(res, Some(DivisionByZero))
  assert_true(eng.is_aborted())
  // Recover by retracting offending row and calling clear_derived()
  assert_true(eng.retract_key("Row", [Int(1500L), Int(0L), Int(6500L)]))
  eng.clear_derived()
  assert_false(eng.is_aborted())
  ignore(eng.run())
  assert_eq(eng.query("Out").length(), 0)
}
