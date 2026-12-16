///|
/// Stage 5 Blackbox Public API Test Suite (`test/stage5_test.mbt`).
/// Strictly exercises exported symbols from `wehhew/latticelog`'s frozen `.mbti`:
/// - Why-Provenance `explain()` error matrix, witness policies, 3-state `NegatedAbsence`,
///   `Widened`, `AggSummary`, 25-layer diamond, 2,500-hop chain, 500-way flattened `SetUnion`
/// - JSON Fact Bridge (`load_json[_str]_rows`, `query_json`, `query_typed`, `col_encodings`,
///   exact RFC 8259 `Int64`, 9-variant `$` sentinel round-trip, unpaired surrogates,
///   100 KB single-line bounded diagnostic, CycloneDX SBOM `T12` `ShredSpec`,
///   4-table anti-collapse `load_json[_str]_doc`, and batch atomicity)

///|
#derive(Eq, @debug.Debug, @json.FromJson)
struct MixedIdRow {
  small_id : Int32
  big_id : Int64
  name : String
  score : Double
}

///|
fn bb_json_int_id(j : Json) -> Int32 raise {
  guard j is Number(d, ..) else { fail("expected numeric node ID in DAG") }
  d.to_int()
}

///|
fn bb_assert_dag_valid(dag : Json) -> (Int32, Map[String, Json]) raise {
  guard dag is Object(top) else { fail("DAG must be JSON object") }
  assert_eq(top.get("version"), Some(Json::number(1.0)))
  let root = bb_json_int_id(top["root"])
  guard top["nodes"] is Object(nodes) else {
    fail("DAG `nodes` must be object")
  }
  let n = nodes.length()
  assert_true(root >= 0 && root < n)
  for id = 0; id < n; id = id + 1 {
    guard nodes[id.to_string()] is Object(nobj) else {
      fail("missing node \{id}")
    }
    guard nobj["type"] is String(ty) else { fail("missing type") }
    match ty {
      "EdbFact" | "NegatedAbsence" => ()
      "RuleDerivation" => {
        guard nobj["premises"] is Array(ps) else { fail("missing premises") }
        for p in ps {
          let ch = bb_json_int_id(p)
          assert_true(ch >= 0 && ch < id)
        }
        guard nobj["negations"] is Array(ns) else { fail("missing negations") }
        for ng in ns {
          let ch = bb_json_int_id(ng)
          assert_true(ch >= 0 && ch < id)
        }
      }
      "LatticeJoin" => {
        guard nobj["inputs"] is Array(ins) else { fail("missing inputs") }
        assert_true(ins.length() >= 2)
        for inp in ins {
          let ch = bb_json_int_id(inp)
          assert_true(ch >= 0 && ch < id)
        }
      }
      "Widened" => {
        let p = bb_json_int_id(nobj["prev_node"])
        let t = bb_json_int_id(nobj["trigger_node"])
        assert_true(p >= 0 && p < id)
        assert_true(t >= 0 && t < id)
      }
      _ => fail("unexpected node type \{ty}")
    }
  }
  (root, nodes)
}

///|
fn bb_count_node_type(nodes : Map[String, Json], ty : String) -> Int32 {
  let mut c = 0
  nodes.each((_, v) => {
    if v is Object(m) && m.get("type") == Some(Json::string(ty)) {
      c += 1
    }
  })
  c
}

///|
/// `explain()` complete error matrix + 0-key `rel` and `lat` support.
test "Stage 5 Blackbox: explain() error matrix and 0-key relations" {
  // Disabled provenance raises ProvenanceDisabled (E019)
  let off = @latticelog.Engine::new()
  off.load_program("rel P(x: Int). P(1).")
  let err_off = try {
    ignore(off.explain("P", [Int(1L)]))
    None
  } catch {
    e => Some((e.kind(), e.code()))
  }
  assert_eq(err_off, Some((ProvenanceDisabled, "E019")))

  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel P(x: Int).
      #|rel ZeroRel().
      #|lat ZeroLat(; f: BoolOr).
      #|P(1).
      #|ZeroRel() :- P(1).
      #|ZeroLat(; true) :- P(1).
    ),
  )
  ignore(eng.run())

  // UnknownRelation
  let e_unk = try {
    ignore(eng.explain("NoSuch", [Int(1L)]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_unk, Some(UnknownRelation))

  // Arity mismatch -> TypeMismatch
  let e_ar = try {
    ignore(eng.explain("P", [Int(1L), Int(2L)]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_ar, Some(TypeMismatch))

  // Non-finite Float in key -> FloatNonFinite
  let e_nan = try {
    ignore(eng.explain("P", [Float(0.0 / 0.0)]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_nan, Some(FloatNonFinite))

  // Absent key -> Ok(None)
  assert_eq(eng.explain("P", [Int(999L)]), None)

  // 0-key rel and 0-key lat with `key = []`
  match eng.explain("ZeroRel", []) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      assert_eq(robj["type"], Json::string("RuleDerivation"))
      assert_eq(bb_count_node_type(nodes, "RuleDerivation"), 1)
    }
    None => fail("ZeroRel should have proof")
  }
  match eng.explain("ZeroLat", []) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "RuleDerivation"), 1)
    }
    None => fail("ZeroLat should have proof")
  }
}

///|
/// Witness policies across all 5 ProofNode kinds:
/// - `Min<Int>` O(1) overwrite (0 `LatticeJoin`)
/// - `Flat<Int>` 2-input minimal conflict freeze (3rd value excluded)
/// - `SetUnion` flattened multi-input `LatticeJoin`
/// - `Widened` (`trigger_value` matches `trigger_node`, plus `joined_value`)
/// - Below-threshold custom widen (0 `Widened`)
/// - 3-state `NegatedAbsence` (`absent_in_stratum` + `"_"`, `bottom_value`, `value_mismatch`)
/// - `pos_count == 0` rule & `AggSummary` (`matched_count == 0` and `> 0`)
test "Stage 5 Blackbox: witness policies, 3-state NegatedAbsence, Widened, AggSummary" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=2, enable_provenance=true),
  )
  // Custom lattice whose widen returns `joined` unchanged until > 100
  eng.register_lattice(
    "SoftCap",
    @latticelog.LatticeOps::new(
      join=(a, b) => {
        match (a, b) {
          (Int(x), Int(y)) => Int(if x >= y { x } else { y })
          _ =>
            raise @latticelog.DatalogError::type_mismatch("SoftCap expects Int")
        }
      },
      widen=(_old, joined) => {
        match joined {
          Int(y) => if y > 100L { Int(1000L) } else { Int(y) }
          _ =>
            raise @latticelog.DatalogError::type_mismatch("SoftCap expects Int")
        }
      },
    ),
  )
  eng.register_fn("soft_val", 1, args => args[0])
  eng.register_fn("soft_inc", 1, is_monotone=true, args => {
    match args[0] {
      Int(x) => Int(if x < 5L { x + 1L } else { x })
      _ => raise @latticelog.DatalogError::type_mismatch("soft_inc expects Int")
    }
  })
  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; c: Min<Int>).
      #|lat FlatC(k: Str; v: Flat<Int>).
      #|lat Bag(k: Str; s: SetUnion).
      #|lat Iv(k: Str; r: Interval).
      #|lat Soft(k: Str; v: SoftCap).
      #|rel Ban(x: Str).
      #|lat Score(x: Str; s: Min<Int>).
      #|rel NegRel(x: Str).
      #|rel NegBot(x: Str).
      #|rel NegMis(x: Str).
      #|rel ZeroPosEmpty().
      #|rel ZeroPosAgg(n: Int).
      #|rel Deg(u: Str, n: Int).
      #|
      #|Edge("a", "b", 4). Edge("b", "c", 2). Edge("a", "c", 10).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
      #|
      #|FlatC("k"; 1). FlatC("k"; 2). FlatC("k"; 3).
      #|Bag("k"; set[1]). Bag("k"; set[2]). Bag("k"; set[3]).
      #|
      #|Iv("x"; iv(0, 0)).
      #|Iv("x"; iv_add(r, iv(1, 1))) :- Iv("x"; r).
      #|
      #|Soft("s"; soft_val(1)).
      #|Soft("s"; soft_inc(v)) :- Soft("s"; v).
      #|
      #|Score("hit"; 10).
      #|NegRel(x) :- Edge(x, _, _), not Ban(x), not Edge(x, "zzz", _).
      #|NegBot(x) :- Edge(x, _, _), not Score(x; _).
      #|NegMis(x) :- Score(x; _), not Score(x; 99).
      #|ZeroPosEmpty() :- not Ban(_).
      #|ZeroPosAgg(n) :- let n = agg count() over Ban(_).
      #|Deg(u, n) :- Edge(u, _, _), let n = agg count() over Edge(u, _, _).
    ),
  )
  ignore(eng.run())

  // 1. Min<Int>: Dist("a", "c") == 6 via a->b->c with ZERO LatticeJoin nodes
  match eng.explain("Dist", [Str("a"), Str("c")]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "LatticeJoin"), 0)
      assert_eq(bb_count_node_type(nodes, "RuleDerivation"), 2)
      assert_eq(bb_count_node_type(nodes, "EdbFact"), 2)
    }
    None => fail("Dist(a,c) missing")
  }

  // 2. Flat<Int>: 3 conflicting facts -> minimal 2-input LatticeJoin (3rd excluded!)
  match eng.explain("FlatC", [Str("k")]) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "LatticeJoin"), 1)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      guard robj["inputs"] is Array(ins) else { fail("bad inputs") }
      assert_eq(ins.length(), 2)
      assert_eq(bb_count_node_type(nodes, "EdbFact"), 2)
    }
    None => fail("FlatC(k) missing")
  }

  // 3. SetUnion: 3 facts flattened into 1 LatticeJoin with 3 inputs
  match eng.explain("Bag", [Str("k")]) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "LatticeJoin"), 1)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      guard robj["inputs"] is Array(ins) else { fail("bad inputs") }
      assert_eq(ins.length(), 3)
    }
    None => fail("Bag(k) missing")
  }

  // 4. Interval Widened: exact fields + trigger_value matches trigger_node's head.value
  match eng.explain("Iv", [Str("x")]) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      assert_true(bb_count_node_type(nodes, "Widened") >= 1)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      assert_eq(robj["type"], Json::string("Widened"))
      assert_eq(robj["threshold_k"], Json::number(2.0))
      assert_eq(robj["upgrades_count"], Json::number(3.0))
      let trig_id = bb_json_int_id(robj["trigger_node"])
      guard nodes[trig_id.to_string()] is Object(tobj) else {
        fail("bad trigger")
      }
      guard tobj["head"] is Object(hobj) else {
        fail("trigger not RuleDerivation")
      }
      assert_eq(robj["trigger_value"], hobj["value"])
    }
    None => fail("Iv(x) missing")
  }

  // 5. Below-threshold custom widen (final_v == joined): ZERO Widened nodes!
  match eng.explain("Soft", [Str("s")]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "Widened"), 0)
    }
    None => fail("Soft(s) missing")
  }

  // 6. NegatedAbsence 3 states (`absent_in_stratum` + `"_"`, `bottom_value`, `value_mismatch`)
  match eng.explain("NegRel", [Str("a")]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "NegatedAbsence"), 2)
      let s = dag.stringify()
      assert_true(s.contains("\"absent_in_stratum\""))
      assert_true(s.contains("\"_\""))
    }
    None => fail("NegRel(a) missing")
  }
  match eng.explain("NegBot", [Str("a")]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "NegatedAbsence"), 1)
      assert_true(dag.stringify().contains("\"bottom_value\""))
    }
    None => fail("NegBot(a) missing")
  }
  match eng.explain("NegMis", [Str("hit")]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "NegatedAbsence"), 1)
      let s = dag.stringify()
      assert_true(s.contains("\"value_mismatch\""))
      assert_true(s.contains("\"expected\":\"99\""))
      assert_true(s.contains("\"actual\":\"10\""))
    }
    None => fail("NegMis(hit) missing")
  }

  // 7. pos_count == 0 & AggSummary (`matched_count == 0` and `> 0`)
  match eng.explain("ZeroPosEmpty", []) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      assert_eq(robj["premises"], Json::array([]))
      assert_eq(bb_count_node_type(nodes, "NegatedAbsence"), 1)
    }
    None => fail("ZeroPosEmpty missing")
  }
  match eng.explain("ZeroPosAgg", [Int(0L)]) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      assert_eq(robj["premises"], Json::array([]))
      assert_true(dag.stringify().contains("\"matched_count\":0"))
    }
    None => fail("ZeroPosAgg(0) missing")
  }
  match eng.explain("Deg", [Str("a"), Int(2L)]) {
    Some(dag) => {
      ignore(bb_assert_dag_valid(dag))
      let s = dag.stringify()
      assert_true(s.contains("\"matched_count\":2"))
      assert_true(s.contains("\"op\":\"count\""))
    }
    None => fail("Deg(a, 2) missing")
  }
}

///|
/// Anti-stack-overflow & anti-blowup stress across all 4 targets (incl. Wasm32):
/// - 25-layer diamond ($2^25$ trees -> <= 60 compact DAG nodes)
/// - 2,500-hop linear chain (iterative stack -> zero overflow)
/// - 500-way flattened `SetUnion` join
test "Stage 5 Blackbox: 25-layer diamond, 2500-hop chain, 500-way SetUnion DAG stress" {
  // 1. 25-layer diamond
  let d = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  d.load_program(
    (
      #|rel Node(l: Int, s: Int).
      #|Node(0, 0). Node(0, 1).
      #|Node(l + 1, 0) :- Node(l, 0), Node(l, 1), l < 25.
      #|Node(l + 1, 1) :- Node(l, 0), Node(l, 1), l < 25.
    ),
  )
  ignore(d.run())
  match d.explain("Node", [Int(25L), Int(0L)]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      // 2 base EdbFacts + 24*2 intermediate + 1 final = 51 nodes (vs 2^25 trees!)
      assert_true(nodes.length() <= 60)
      assert_eq(nodes.length(), 51)
    }
    None => fail("diamond Node(25, 0) missing")
  }

  // 2. 2,500-hop linear chain
  let c = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_iterations=3000,
      enable_provenance=true,
    ),
  )
  c.load_program(
    (
      #|rel Hop(x: Int).
      #|Hop(0).
      #|Hop(x + 1) :- Hop(x), x < 2500.
    ),
  )
  ignore(c.run())
  match c.explain("Hop", [Int(2500L)]) {
    Some(dag) => {
      let (_, nodes) = bb_assert_dag_valid(dag)
      assert_eq(nodes.length(), 2501)
    }
    None => fail("Hop(2500) missing")
  }

  // 3. 500-way flattened SetUnion
  let s = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  s.load_program("lat All(k: Str; xs: SetUnion).")
  for i = 0; i < 500; i = i + 1 {
    ignore(s.add_fact("All", [Str("u"), Set([Int(i.to_int64())])]))
  }
  ignore(s.run())
  match s.explain("All", [Str("u")]) {
    Some(dag) => {
      let (root, nodes) = bb_assert_dag_valid(dag)
      assert_eq(bb_count_node_type(nodes, "LatticeJoin"), 1)
      guard nodes[root.to_string()] is Object(robj) else { fail("bad root") }
      guard robj["inputs"] is Array(ins) else { fail("bad inputs") }
      assert_eq(ins.length(), 500)
    }
    None => fail("All(u) missing")
  }
}

///|
/// JSON Precision, RFC 8259 exact Int64, 9-variant `$` sentinel round-trip,
/// `col_encodings` + `query_typed`, unpaired surrogates, and 100 KB bounded diagnostics.
test "Stage 5 Blackbox: JSON exact Int64, sentinels, query_typed, surrogates, bounded diag" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Nums(k: Str, v: Int).
      #|rel Flts(k: Str, v: Float).
      #|rel AnyT(k: Str, v: Any).
      #|rel Mixed(small_id: Int, big_id: Int, name: Str, score: Float).
    ),
  )
  // Exact RFC 8259 Int64 edge cases via `load_json_str_rows`
  let added = eng.load_json_str_rows(
    "Nums",
    (
      #|[
      #|  {"k": "p53", "v": 9007199254740993},
      #|  {"k": "m53", "v": -9007199254740993},
      #|  {"k": "min", "v": -9223372036854775808},
      #|  {"k": "max", "v": 9223372036854775807},
      #|  {"k": "zexp", "v": 0e9999999999},
      #|  {"k": "nzexp", "v": -0.0e-9999999999},
      #|  {"k": "tstrip", "v": 1000000000000000000000e-18},
      #|  {"k": "sci1", "v": 1e5},
      #|  {"k": "sci2", "v": 1.5e1},
      #|  {"k": "sbig", "v": "9007199254740993"},
      #|  {"k": "smin", "v": "-9223372036854775808"}
      #|]
    ),
    strict_keys=true,
  )
  assert_eq(added, 11)
  assert_eq(eng.query("Nums"), [
    [Str("m53"), Int(-9_007_199_254_740_993L)],
    [Str("max"), Int(@int64.MAX_VALUE)],
    [Str("min"), Int(@int64.MIN_VALUE)],
    [Str("nzexp"), Int(0L)],
    [Str("p53"), Int(9_007_199_254_740_993L)],
    [Str("sbig"), Int(9_007_199_254_740_993L)],
    [Str("sci1"), Int(100_000L)],
    [Str("sci2"), Int(15L)],
    [Str("smin"), Int(@int64.MIN_VALUE)],
    [Str("tstrip"), Int(1000L)],
    [Str("zexp"), Int(0L)],
  ])

  // Precision & overflow rejections -> JsonPrecisionError
  let bad_ints = [
    "[{\"k\":\"a\",\"v\":1.5}]", "[{\"k\":\"a\",\"v\":1e-400}]", "[{\"k\":\"a\",\"v\":1e9999999999}]",
    "[{\"k\":\"a\",\"v\":1e-9999999999}]", "[{\"k\":\"a\",\"v\":9007199254740992.5}]",
    "[{\"k\":\"a\",\"v\":9223372036854775808}]", "[{\"k\":\"a\",\"v\":-9223372036854775809}]",
    "[{\"k\":\"a\",\"v\":\"9223372036854775808\"}]",
  ]
  for js in bad_ints {
    let err = try {
      ignore(eng.load_json_str_rows("Nums", js))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err, Some(JsonPrecisionError))
  }

  // Pre-parsed unsafe Double (repr=None) rejected with JsonPrecisionError
  let unsafe_obj : Map[String, Json] = Map([])
  unsafe_obj["k"] = Json::string("u")
  unsafe_obj["v"] = Json::number(9007199254740992.0)
  let err_pre = try {
    ignore(eng.load_json_rows("Nums", Json::array([Json::object(unsafe_obj)])))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_pre, Some(JsonPrecisionError))

  // query_json AsNumber rejects > 2^53 - 1 with JsonPrecisionError
  let err_as_num = try {
    ignore(eng.query_json("Nums", int_encoding=AsNumber))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_as_num, Some(JsonPrecisionError))

  // Float rejects NaN / Infinity strings and non-finite Doubles
  for
    bad_f in [
      "[{\"k\":\"a\",\"v\":\"NaN\"}]", "[{\"k\":\"a\",\"v\":\"Infinity\"}]", "[{\"k\":\"a\",\"v\":\"-Infinity\"}]",
    ] {
    let ef = try {
      ignore(eng.load_json_str_rows("Flts", bad_f))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(ef, Some(FloatNonFinite))
  }
  let nan_obj : Map[String, Json] = Map([])
  nan_obj["k"] = Json::string("n")
  nan_obj["v"] = Json::number(0.0 / 0.0)
  let ef_nan = try {
    ignore(eng.load_json_rows("Flts", Json::array([Json::object(nan_obj)])))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(ef_nan, Some(FloatNonFinite))

  // Any keeps "123" as Str; rejects plain Json::Object with shred/doc hint; rejects null
  ignore(eng.load_json_str_rows("AnyT", "[{\"k\":\"s\",\"v\":\"123\"}]"))
  assert_eq(eng.query("AnyT"), [[Str("s"), Str("123")]])
  let e_obj = try {
    ignore(eng.load_json_str_rows("AnyT", "[{\"k\":\"o\",\"v\":{\"a\":1}}]"))
    None
  } catch {
    e => Some((e.kind(), e.hint()))
  }
  match e_obj {
    Some((InvalidJson, Some(h))) =>
      assert_true(h.contains("load_json_shred") && h.contains("load_json_doc"))
    _ => fail("expected InvalidJson with shred/doc hint")
  }
  let e_null = try {
    ignore(eng.load_json_str_rows("AnyT", "[{\"k\":\"n\",\"v\":null}]"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_null, Some(InvalidJson))

  // strict_keys=true rejects unknown key with edit-distance hint
  let e_strict = try {
    ignore(
      eng.load_json_str_rows(
        "Nums",
        "[{\"k\":\"x\",\"v\":1,\"vv\":2}]",
        strict_keys=true,
      ),
    )
    None
  } catch {
    e => Some((e.kind(), e.hint()))
  }
  match e_strict {
    Some((InvalidJson, Some(h))) => assert_true(h.contains("`v`"))
    _ => fail("expected strict_keys hint")
  }

  // Unpaired surrogate escapes raise InvalidJson (zero abort/panic)
  for
    bad_u in [
      "[{\"k\":\"\\uD800\",\"v\":1}]", "[{\"k\":\"\\uDC00\",\"v\":1}]", "[{\"k\":\"\\uDC00\\uD800\",\"v\":1}]",
    ] {
    let eu = try {
      ignore(eng.load_json_str_rows("Nums", bad_u))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(eu, Some(InvalidJson))
  }

  // 100 KB single-line malformed JSON -> bounded format_diagnostic() (<= 512 chars!)
  let huge = StringBuilder()
  huge.write_string("{\"pad\":\"")
  for _i = 0; _i < 100_000; _i = _i + 1 {
    huge.write_char('a')
  }
  huge.write_string("\", @}")
  let diag_len = try {
    ignore(eng.load_json_str_rows("Nums", huge.to_string()))
    -1
  } catch {
    e => {
      assert_eq(e.kind(), InvalidJson)
      e.format_diagnostic().length()
    }
  }
  assert_true(diag_len > 0 && diag_len <= 512)

  // Mixed Int32/Int64 `query_typed` with `col_encodings` + unknown col error
  ignore(
    eng.load_json_str_rows(
      "Mixed", "[{\"small_id\":42,\"big_id\":9007199254740993,\"name\":\"ok\",\"score\":3.5}]",
    ),
  )
  let col_enc : Map[String, @latticelog.JsonIntEncoding] = Map([])
  col_enc["small_id"] = AsNumber
  let typed : Array[MixedIdRow] = eng.query_typed(
    "Mixed",
    int_encoding=AsString,
    col_encodings=col_enc,
  )
  assert_eq(typed, [
    { small_id: 42, big_id: 9_007_199_254_740_993L, name: "ok", score: 3.5, },
  ])
  let bad_col_enc : Map[String, @latticelog.JsonIntEncoding] = Map([])
  bad_col_enc["small_i"] = AsNumber
  let e_bad_col = try {
    ignore(eng.query_json("Mixed", col_encodings=bad_col_enc))
    None
  } catch {
    e => Some((e.kind(), e.hint()))
  }
  match e_bad_col {
    Some((DecodeError, Some(h))) => assert_true(h.contains("small_id"))
    _ => fail("expected DecodeError with column suggestion")
  }

  // All 9 Value variants JSON round-trip (incl. recursive Set/Interval col_encodings & Custom hex)
  let rt = @latticelog.Engine::new()
  rt.register_lattice("Opaque", @latticelog.LatticeOps::new(join=(a, _b) => a))
  rt.load_program(
    (
      #|rel All9(k: Str, v: Any).
      #|lat Cst(k: Str; v: Opaque).
      #|lat Flt(k: Str; v: Flat<Int>).
      #|lat IvL(k: Str; r: Interval).
    ),
  )
  let vals : Array[(String, @latticelog.Value)] = [
    ("1_int", Int(42L)),
    ("2_flt", Float(1.25)),
    ("3_bool", Bool(true)),
    ("4_str", Str("hello")),
    ("5_set", Set([Int(10L), Set([Str("nested")])])),
    ("6_ive", IntervalEmpty),
    ("7_iv1", Interval(lo=Some(-5L), hi=Some(10L))),
    ("8_iv2", Interval(lo=Some(0L), hi=None)),
    ("9_iv3", Interval(lo=None, hi=Some(7L))),
    ("a_iv4", Interval(lo=None, hi=None)),
    ("b_top", Top),
    ("c_cst", Custom(tag=7, payload=b"\x00\xde\xad\xbe\xef")),
  ]
  for pair in vals {
    ignore(rt.add_fact("All9", [Str(pair.0), pair.1]))
  }
  ignore(rt.add_fact("Cst", [Str("c"), Custom(tag=9, payload=b"\x0a\xff")]))
  ignore(rt.add_fact("Flt", [Str("t"), Top]))
  ignore(rt.add_fact("IvL", [Str("r"), Interval(lo=Some(1L), hi=Some(9L))]))

  let exported = rt.query_json("All9", int_encoding=AsNumber)
  // Verify Custom payload is lowercase hex
  assert_true(exported.stringify().contains("\"00deadbeef\""))

  let rt2 = @latticelog.Engine::new()
  rt2.load_program("rel All9(k: Str, v: Any). rel BigInts(k: Str, v: Int).")
  ignore(rt2.load_json_rows("All9", exported))
  assert_eq(rt2.query("All9"), rt.query("All9"))

  // Typed `Int` column lossless `AsString` round-trip for > 2^53 & INT64_MIN
  let exported_nums = eng.query_json("Nums", int_encoding=AsString)
  ignore(rt2.load_json_rows("BigInts", exported_nums))
  assert_eq(rt2.query("BigInts"), eng.query("Nums"))

  // Verify `col_encodings` propagates recursively into Set and Interval
  let rec_enc : Map[String, @latticelog.JsonIntEncoding] = Map([])
  rec_enc["r"] = AsNumber
  let iv_json = rt.query_json(
    "IvL",
    int_encoding=AsString,
    col_encodings=rec_enc,
  )
  assert_true(iv_json.stringify().contains("\"lo\":1"))
  assert_true(iv_json.stringify().contains("\"hi\":9"))

  // Invalid hex & extra sentinel keys rejected
  let bad_sentinels = [
    "[{\"k\":\"x\",\"v\":{\"$custom\":1,\"payload\":\"abc\"}}]", "[{\"k\":\"x\",\"v\":{\"$custom\":1,\"payload\":\"zz\"}}]",
    "[{\"k\":\"x\",\"v\":{\"$top\":true,\"extra\":1}}]", "[{\"k\":\"x\",\"v\":{\"$interval\":{\"lo\":1,\"hi\":2,\"extra\":3}}}]",
  ]
  for bs in bad_sentinels {
    let eb = try {
      ignore(rt2.load_json_str_rows("All9", bs))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(eb, Some(InvalidJson))
  }
}

///|
/// CycloneDX SBOM `T12` `ShredSpec` + `optional=true` type-mismatch strictness
/// + static validation + 500-deep iterative `max_depth` guard.
test "Stage 5 Blackbox: CycloneDX SBOM T12 ShredSpec, optional strictness, depth guard" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Comp(bom_ref: Str, name: Str, idx: Int).
      #|rel Dep(src: Str, dst: Str).
      #|rel Prop(bom_ref: Str, k: Str, v: Str).
      #|rel Vuln(bom_ref: Str, sev: Str).
      #|rel Impacted(bom_ref: Str, sev: Str).
      #|Impacted(r, s) :- Vuln(r, s).
      #|Impacted(src, s) :- Dep(src, dst), Impacted(dst, s).
    ),
  )

  let sbom_json =
    #|{
    #|  "bom.meta/v1": {"tool": "cyclonedx"},
    #|  "components": [
    #|    {
    #|      "bom-ref": "pkg:npm/app@1.0",
    #|      "name": "app",
    #|      "props": {"env.name": "prod", "tier/level": "1"}
    #|    },
    #|    {
    #|      "bom-ref": "pkg:npm/mid@2.0",
    #|      "name": "mid",
    #|      "props": null
    #|    },
    #|    {
    #|      "bom-ref": "pkg:npm/leaf@3.0",
    #|      "name": "leaf"
    #|    }
    #|  ],
    #|  "dependencies": [
    #|    {"ref": "pkg:npm/app@1.0", "dependsOn": ["pkg:npm/mid@2.0"]},
    #|    {"ref": "pkg:npm/mid@2.0", "dependsOn": ["pkg:npm/leaf@3.0"]}
    #|  ],
    #|  "vulnerabilities": [
    #|    {"id": "CVE-2026-0001", "affects": [{"ref": "pkg:npm/leaf@3.0"}], "rating": {"sev": "critical"}}
    #|  ]
    #|}

  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("components"), EachElemIndexed("idx")],
      rel="Comp",
      cols=[Field("bom-ref"), Field("name"), Ctx("idx")],
      bind=[("cref", Field("bom-ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("props"), EachEntry("pk")],
          rel="Prop",
          cols=[Ctx("cref"), Ctx("pk"), SelfVal],
          optional=true,
        ),
      ],
    ),
    @latticelog.ShredRule::new(
      path=[Field("dependencies"), EachElem],
      bind=[("src", Field("ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("dependsOn"), EachElem],
          rel="Dep",
          cols=[Ctx("src"), SelfVal],
        ),
      ],
    ),
    @latticelog.ShredRule::new(
      path=[Field("vulnerabilities"), EachElem],
      bind=[("sev", Path(["rating", "sev"]))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("affects"), Index(0)],
          rel="Vuln",
          cols=[Field("ref"), Ctx("sev")],
        ),
      ],
    ),
  ])

  let added = eng.load_json_str_shred(sbom_json, spec)
  assert_eq(added, 8) // 3 Comp + 2 Prop + 2 Dep + 1 Vuln
  ignore(eng.run())
  assert_eq(eng.query("Comp"), [
    [Str("pkg:npm/app@1.0"), Str("app"), Int(0L)],
    [Str("pkg:npm/leaf@3.0"), Str("leaf"), Int(2L)],
    [Str("pkg:npm/mid@2.0"), Str("mid"), Int(1L)],
  ])
  assert_eq(eng.query("Prop"), [
    [Str("pkg:npm/app@1.0"), Str("env.name"), Str("prod")],
    [Str("pkg:npm/app@1.0"), Str("tier/level"), Str("1")],
  ])
  assert_eq(eng.query("Impacted"), [
    [Str("pkg:npm/app@1.0"), Str("critical")],
    [Str("pkg:npm/leaf@3.0"), Str("critical")],
    [Str("pkg:npm/mid@2.0"), Str("critical")],
  ])

  // `optional=true` MUST still fail loudly on real type mismatch!
  let opt_spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("items"), EachElem],
      rel="Comp",
      cols=[Field("r"), Field("n"), Field("i")],
      optional=true,
    ),
  ])
  let e_opt_ty = try {
    ignore(
      eng.load_json_str_shred(
        "{\"items\":[{\"r\":\"a\",\"n\":\"b\",\"i\":\"NOT_INT\"}]}", opt_spec,
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_opt_ty, Some(InvalidJson))

  // Static validation errors
  let bad_rel_none = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(cols=[SelfVal]),
  ])
  let e_rn = try {
    ignore(eng.load_json_str_shred("{}", bad_rel_none))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_rn, Some(DecodeError))

  let bad_depth = @latticelog.ShredSpec::new([], max_depth=0)
  let e_md = try {
    ignore(eng.load_json_str_shred("{}", bad_depth))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_md, Some(DecodeError))

  let bad_ctx = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(rel="Vuln", cols=[
      Ctx("missing"),
      Const(Str("x")),
    ]),
  ])
  let e_ctx = try {
    ignore(eng.load_json_str_shred("{}", bad_ctx))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_ctx, Some(DecodeError))

  // 100-deep nested array with valid Str leaf: `max_depth=64` MUST reject with "max_depth",
  // while `max_depth=128` succeeds cleanly via iterative stack (kills JM5!).
  let mut deep_json = Json::string("deep_leaf")
  for _i = 0; _i < 100; _i = _i + 1 {
    deep_json = Json::array([deep_json])
  }
  let deep_steps : Array[@latticelog.ShredStep] = []
  for _i = 0; _i < 100; _i = _i + 1 {
    deep_steps.push(Index(0))
  }
  let deep_spec_tight = @latticelog.ShredSpec::new(
    [
      @latticelog.ShredRule::new(path=deep_steps, rel="Vuln", cols=[
        SelfVal,
        Const(Str("low")),
      ]),
    ],
    max_depth=64,
  )
  let e_deep = try {
    ignore(eng.load_json_shred(deep_json, deep_spec_tight))
    None
  } catch {
    e => Some((e.kind(), e.message().contains("max_depth")))
  }
  assert_eq(e_deep, Some((InvalidJson, true)))

  let deep_spec_ok = @latticelog.ShredSpec::new(
    [
      @latticelog.ShredRule::new(path=deep_steps, rel="Vuln", cols=[
        SelfVal,
        Const(Str("low")),
      ]),
    ],
    max_depth=128,
  )
  assert_eq(eng.load_json_shred(deep_json, deep_spec_ok), 1)
}

///|
/// 4-table anti-collapse `load_json_doc` + monotonic `root_id` + prefix +
/// schema reuse/conflict + 500-deep zero-schema-leak depth guard.
test "Stage 5 Blackbox: load_json_doc 4-table anti-collapse, prefix, reuse, depth guard" {
  let eng = @latticelog.Engine::new()
  let doc_str =
    #|{
    #|  "empty_arr": [],
    #|  "empty_obj": {},
    #|  "nil": null,
    #|  "i0": 0,
    #|  "f0": 0.0,
    #|  "s0": "0",
    #|  "bf": false,
    #|  "big": 9007199254740993
    #|}
  let root1 = eng.load_json_str_doc(doc_str)
  assert_eq(root1, 0L)

  // Query via Datalog rules to confirm ZERO semantic collapse!
  eng.load_program(
    (
      #|rel PropKind(k: Str, kind: Str, len: Int).
      #|rel PropVal(k: Str, v: Any).
      #|PropKind(k, kind, len) :- j_prop(0, k, cid), j_node(cid, kind, len).
      #|PropVal(k, v) :- j_prop(0, k, cid), j_val(cid, v).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("PropKind"), [
    [Str("bf"), Str("bool"), Int(0L)],
    [Str("big"), Str("int"), Int(0L)],
    [Str("empty_arr"), Str("array"), Int(0L)],
    [Str("empty_obj"), Str("object"), Int(0L)],
    [Str("f0"), Str("float"), Int(0L)],
    [Str("i0"), Str("int"), Int(0L)],
    [Str("nil"), Str("null"), Int(0L)],
    [Str("s0"), Str("str"), Int(0L)],
  ])
  assert_eq(eng.query("PropVal"), [
    [Str("bf"), Bool(false)],
    [Str("big"), Int(9_007_199_254_740_993L)],
    [Str("f0"), Float(0.0)],
    [Str("i0"), Int(0L)],
    [Str("s0"), Str("0")],
  ])

  // Second document gets strictly monotonic root_id > root1
  let root2 = eng.load_json_str_doc("[10, 20]")
  assert_true(root2 > root1)

  // Custom prefix & pre-declared schema reuse
  let p_eng = @latticelog.Engine::new()
  p_eng.load_program(
    (
      #|rel doc_j_node(id: Int, kind: Str, len: Int).
      #|rel doc_j_val(id: Int, val: Any).
    ),
  )
  let pr = p_eng.load_json_str_doc("{\"a\":1}", prefix="doc_")
  assert_eq(pr, 0L)
  assert_eq(p_eng.query("doc_j_prop").length(), 1)

  // Schema conflict raises TypeMismatch
  let bad_sch = @latticelog.Engine::new()
  bad_sch.load_program("rel j_node(id: Str, kind: Str, len: Int).")
  let e_mis = try {
    ignore(bad_sch.load_json_str_doc("{\"a\":1}"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_mis, Some(TypeMismatch))

  // Invalid prefix & max_depth <= 0 -> DecodeError
  let e_pfx = try {
    ignore(bad_sch.load_json_str_doc("{}", prefix="123bad_"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_pfx, Some(DecodeError))
  let e_md = try {
    ignore(bad_sch.load_json_str_doc("{}", max_depth=0))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_md, Some(DecodeError))

  // 500-deep nested JSON vs max_depth=64 -> InvalidJson with ZERO leaked relations!
  let clean = @latticelog.Engine::new()
  let mut deep_doc = Json::number(1.0)
  for _i = 0; _i < 500; _i = _i + 1 {
    deep_doc = Json::array([deep_doc])
  }
  let e_deep = try {
    ignore(clean.load_json_doc(deep_doc, max_depth=64))
    None
  } catch {
    e => Some((e.kind(), e.message().contains("max_depth")))
  }
  assert_eq(e_deep, Some((InvalidJson, true)))
  assert_eq(clean.explain_plan().relations.length(), 0)
  assert_eq(clean.stats().total_facts(), 0)
  assert_false(clean.is_aborted())
}

///|
/// Batch atomicity across all 3 JSON loaders: failure at row #50 leaves
/// 0 committed rows, `is_aborted() == false`, and `ValTable` rolled back cleanly.
test "Stage 5 Blackbox: batch atomicity on row 50 failure across all 3 JSON loaders" {
  // 1. load_json_str_rows
  let e1 = @latticelog.Engine::new()
  e1.load_program("rel R(k: Str, v: Int).")
  let s1_before = e1.stats()
  let buf = StringBuilder()
  buf.write_char('[')
  for i = 0; i < 60; i = i + 1 {
    if i > 0 {
      buf.write_char(',')
    }
    if i == 50 {
      buf.write_string("{\"k\":\"bad_50\",\"v\":1.5}")
    } else {
      buf.write_string("{\"k\":\"ok_\{i}\",\"v\":\{i}}")
    }
  }
  buf.write_char(']')
  let err1 = try {
    ignore(e1.load_json_str_rows("R", buf.to_string()))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err1, Some(JsonPrecisionError))
  assert_false(e1.is_aborted())
  assert_eq(e1.query("R"), [])
  assert_eq(e1.stats().total_facts(), s1_before.total_facts())
  assert_eq(e1.stats().arena_cells(), s1_before.arena_cells())
  assert_eq(e1.stats().string_bytes(), s1_before.string_bytes())

  // 2. load_json_str_shred
  let e2 = @latticelog.Engine::new()
  e2.load_program("rel R(k: Str, v: Int).")
  let s2_before = e2.stats()
  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(path=[EachElem], rel="R", cols=[
      Field("k"),
      Field("v"),
    ]),
  ])
  let err2 = try {
    ignore(e2.load_json_str_shred(buf.to_string(), spec))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err2, Some(JsonPrecisionError))
  assert_false(e2.is_aborted())
  assert_eq(e2.query("R"), [])
  assert_eq(e2.stats().arena_cells(), s2_before.arena_cells())
  assert_eq(e2.stats().string_bytes(), s2_before.string_bytes())

  // 3. load_json_str_doc hitting max_facts mid-document (0 rows, 0 leaked relations)
  let e3 = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(max_facts=20),
  )
  let s3_before = e3.stats()
  let err3 = try {
    ignore(e3.load_json_str_doc(buf.to_string()))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err3, Some(ResourceLimitExceeded))
  assert_false(e3.is_aborted())
  assert_eq(e3.explain_plan().relations.length(), 0)
  assert_eq(e3.stats().total_facts(), s3_before.total_facts())
  assert_eq(e3.stats().arena_cells(), s3_before.arena_cells())
  assert_eq(e3.stats().string_bytes(), s3_before.string_bytes())
}
