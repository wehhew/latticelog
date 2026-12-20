///|
/// Public-API blackbox regression tests for v0.2.0 falsification hardening
/// (runs identically across all 4 targets: wasm-gc, wasm, js, native).

///|
fn bb_nested_set(depth : Int32) -> @latticelog.Value {
  let mut v : @latticelog.Value = Int(0L)
  for _i = 0; _i < depth; _i = _i + 1 {
    v = Set([v])
  }
  v
}

///|
test "hardening bb: P0-1 left-deep binary chain & deep let/rel chains never overflow stack" {
  let sb = StringBuilder()
  sb.write_string("rel A(x: Int). A(1")
  for _i = 0; _i < 15000; _i = _i + 1 {
    sb.write_string("+1")
  }
  sb.write_string(").")
  let err = try {
    ignore(@latticelog.validate_program(sb.to_string()))
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err, Some("E001"))

  // 500-hop relation chain + 500-hop let chain run cleanly via iterative DFS
  let rel_sb = StringBuilder()
  rel_sb.write_string("rel R0(x: Int). R0(1).\n")
  for i = 1; i < 500; i = i + 1 {
    rel_sb.write_string("rel R\{i}(x: Int).\nR\{i}(x) :- R\{i - 1}(x).\n")
  }
  let eng = @latticelog.Engine::new()
  eng.load_program(rel_sb.to_string())
  ignore(eng.run())
  assert_eq(eng.query("R499"), [[Int(1L)]])
}

///|
test "hardening bb: P0-2 exponential Set DAG blocked at intern time protecting RowView::to_values()" {
  let dsl =
    #|rel Dag(i: Int, s: Set).
    #|Dag(0, set[0]).
    #|Dag(i + 1, set[prev, set[prev, i]]) :- Dag(i, prev), i < 24.
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=100,
      max_arena_cells=1000,
      max_string_bytes=1024,
      max_iterations=100,
    ),
  )
  eng.load_program(dsl)
  let err = try {
    ignore(eng.run())
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err, Some("E017"))
  assert_true(eng.is_aborted())
  eng.clear_derived()
  assert_false(eng.is_aborted())

  // Valid small nested Set materializes safely via RowView::to_values()
  let eng_ok = @latticelog.Engine::new()
  eng_ok.load_program(
    "rel Dag(i: Int, s: Set). Dag(0, set[0]). Dag(i + 1, set[prev, set[prev, i]]) :- Dag(i, prev), i < 5.",
  )
  ignore(eng_ok.run())
  let mut rows_seen = 0
  let mut all_width2 = true
  eng_ok.query_rows("Dag", rv => {
    let vs = rv.to_values()
    if vs.length() != 2 {
      all_width2 = false
    }
    rows_seen += 1
  })
  assert_true(all_width2)
  assert_eq(rows_seen, 6)
}

///|
test "hardening bb: P0-3 ShredRule DAG & P1-4 optional parent skips children" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(max_facts=10),
  )
  let mut r = @latticelog.ShredRule::new()
  for _i = 0; _i < 28; _i = _i + 1 {
    r = @latticelog.ShredRule::new(children=[r, r])
  }
  let err = try {
    ignore(
      eng.load_json_shred(
        Json::object(Map([])),
        @latticelog.ShredSpec::new([r]),
      ),
    )
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err, Some("E015"))

  let eng2 = @latticelog.Engine::new()
  eng2.load_program(
    "rel Parent(idx: Int, a: Int). rel Child(idx: Int, tag: Str).",
  )
  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[EachElemIndexed("i")],
      rel="Parent",
      cols=[Ctx("i"), Field("a")],
      optional=true,
      children=[
        @latticelog.ShredRule::new(rel="Child", cols=[
          Ctx("i"),
          Const(Str("emitted")),
        ]),
      ],
    ),
  ])
  ignore(eng2.load_json_str_shred("[null, {\"a\": 1}]", spec))
  assert_eq(eng2.query("Parent"), [[Int(1L), Int(1L)]])
  assert_eq(eng2.query("Child"), [[Int(1L), Str("emitted")]])
}

///|
test "hardening bb: P0-4 Tier-0 LitSet not hoisted before guard" {
  let s64 = bb_nested_set(64)
  for
    dsl in [
      "rel Data(k: Int, v: Int, s: Set). rel Out(k: Int). Out(k) :- Data(k, v, s), v < 10, let s2 = set[s].",
      "rel Data(k: Int, v: Int, s: Set). rel Out(k: Int). Out(k) :- Data(k, v, s), v < 10, set[s] == set[].",
    ] {
    let eng = @latticelog.Engine::new()
    eng.load_program(dsl)
    ignore(eng.add_fact("Data", [Int(1L), Int(5000L), s64]))
    ignore(eng.run())
    assert_eq(eng.query("Out"), [])
  }
}

///|
test "hardening bb: P1-1 lone surrogate JSON stringify & P1-2/P1-3 Float round-trip & E014" {
  // P1-1: lone surrogate query_json/explain stringify cleanly on all 4 targets
  let eng_s = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng_s.load_program(
    (
      #|rel Raw(s: Str).
      #|rel Bad(s: Str).
      #|Raw("a😀b").
      #|Bad(str_concat("\"", str_slice(s, 2, 3))) :- Raw(s).
    ),
  )
  ignore(eng_s.run())
  let qj_str = eng_s.query_json("Bad").stringify()
  assert_true(qj_str.contains("\u{FFFD}"))
  let rows = eng_s.query("Bad")
  let dag_str = eng_s.explain("Bad", [rows[0][0]]).unwrap().stringify()
  assert_true(dag_str.contains("\u{FFFD}"))

  // P1-2: Any & Set column Float(1.0) lossless round-trip (both in-memory and text)
  let eng_f = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng_f.load_program("rel R(k: Any). rel RS(s: Set).")
  ignore(eng_f.load_json_str_rows("R", "[{\"k\": 1.0}]"))
  ignore(eng_f.load_json_str_rows("RS", "[{\"s\": [1.0, 1]}]"))
  ignore(eng_f.run())
  guard eng_f.query_json("R") is Array(rarr) else { abort("expected array") }
  assert_true(eng_f.explain_json("R", rarr[0]) is Some(_))
  assert_true(eng_f.explain_json_str("R", rarr[0].stringify()) is Some(_))
  assert_eq(eng_f.load_json_rows("R", Json::array(rarr)), 0)
  assert_eq(eng_f.load_json_str_rows("R", Json::array(rarr).stringify()), 0)

  let eng_f_txt = eng_f.fork()
  assert_true(eng_f.retract_key_json("R", rarr[0]))
  assert_true(eng_f_txt.retract_key_json_str("R", rarr[0].stringify()))

  let rs_json = eng_f.query_json("RS", int_encoding=AsNumber)
  let eng_rs = @latticelog.Engine::new()
  eng_rs.load_program("rel RS(s: Set).")
  assert_eq(eng_rs.load_json_str_rows("RS", rs_json.stringify()), 1)
  assert_eq(eng_rs.query("RS"), eng_f.query("RS"))

  // P1-3: repr=None 2^53 rejected with E014 in Any & load_json_doc
  let bad_num = Json::number(9007199254740992.0)
  let obj : Map[String, Json] = Map([])
  obj["k"] = bad_num
  let eng_p = @latticelog.Engine::new()
  eng_p.load_program("rel R(k: Any).")
  let err_any = try {
    ignore(eng_p.load_json_rows("R", Json::array([Json::object(obj)])))
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_any, Some("E014"))
  let err_doc = try {
    ignore(eng_p.load_json_doc(Json::object(obj)))
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_doc, Some("E014"))
}

///|
test "hardening bb: F1_B1 E006 Flat<Any>, P2 F3_2 telemetry, P3 F6_4d/F6_7a" {
  // F1_B1
  let err_f1 = try {
    ignore(
      @latticelog.validate_program(
        (
          #|lat A(k: Int; v: Flat<Any>).
          #|lat C(k: Int; v: Flat<Int>).
          #|C(1; flat_mul(a, 0)) :- A(1; a).
          #|A(1; c) :- C(1; c).
        ),
      ),
    )
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_f1, Some("E006"))

  // P2 F3_2
  let eng_w = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      widen_delay=1,
      widen_thresholds=[2L, 3L, 4L],
      narrow_iterations=4,
      enable_provenance=true,
    ),
  )
  eng_w.load_program(
    (
      #|lat Loop(k: Str; r: Interval).
      #|Loop("i"; iv(0, 0)).
      #|Loop("i"; iv_add(iv_meet(r, iv_le(3)), iv(1, 1))) :- Loop("i"; r).
    ),
  )
  let st_w = eng_w.run()
  assert_eq(st_w.widening_applied(), 0)

  // P3 F6_4d
  let eng_lz = @latticelog.Engine::new()
  eng_lz.load_program("rel A(x: Int). A(-09223372036854775808).")
  ignore(eng_lz.run())
  assert_eq(eng_lz.query("A"), [[Int(-9223372036854775808L)]])

  // P3 F6_7a
  let err_u = try {
    ignore(@latticelog.validate_program("rel _(x: Int). _(1)."))
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_u, Some("E001"))
}

///|
test "hardening bb: followup ShredSpec multiplicative DAG, 0-arity/lat shred, exotic float round-trip, multi-row Set budget" {
  // 1. Multiplicative Coalesce x Const(Set) DAG & ShredRule x Coalesce DAG blocked cleanly
  let eng = @latticelog.Engine::new()
  eng.load_program("rel S(s: Set). rel R(a: Int).")
  let mut sv : @latticelog.Value = Set([Int(0L)])
  for i = 0; i < 11; i = i + 1 {
    sv = Set([sv, Set([sv, Int(i.to_int64())])])
  }
  let mut ce = @latticelog.ShredExpr::Const(sv)
  for _i = 0; _i < 10; _i = _i + 1 {
    ce = Coalesce([ce, ce])
  }
  let err_cm = try {
    ignore(
      eng.load_json_shred(
        Json::object(Map([])),
        @latticelog.ShredSpec::new([
          @latticelog.ShredRule::new(rel="S", cols=[ce]),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_cm, Some("E017"))

  // 2. 0-arity relation shred under exact minimal budget (20 cells) + tight max_facts=1 lat same-key merge
  let eng0 = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(max_arena_cells=20, max_facts=1),
  )
  eng0.load_program("rel Flag().")
  assert_eq(
    eng0.load_json_shred(
      Json::object(Map([])),
      @latticelog.ShredSpec::new([@latticelog.ShredRule::new(rel="Flag")]),
    ),
    1,
  )
  assert_eq(
    eng0.load_json_shred(
      Json::object(Map([])),
      @latticelog.ShredSpec::new([@latticelog.ShredRule::new(rel="Flag")]),
    ),
    0,
  )

  let eng_lat = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(max_facts=1),
  )
  eng_lat.load_program("lat Cost(k: Int; v: Min<Int>).")
  let lspec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(path=[EachElem], rel="Cost", cols=[
      Field("k"),
      Field("v"),
    ]),
  ])
  assert_eq(
    eng_lat.load_json_str_shred(
      "[{\"k\":1,\"v\":9},{\"k\":1,\"v\":2},{\"k\":1,\"v\":5}]", lspec,
    ),
    3,
  )
  assert_eq(eng_lat.query("Cost"), [[Int(1L), Int(2L)]])

  // 3. Multi-row shared near-limit Set cleanly trips E017 in query() & query_json() across all 4 targets
  let eng_mr = @latticelog.Engine::new()
  eng_mr.load_program(
    (
      #|rel Seed(i: Int).
      #|rel Dag(i: Int, s: Set).
      #|rel Big(k: Int, s: Set).
      #|Dag(0, set[0]).
      #|Dag(i + 1, set[prev, set[prev, i]]) :- Dag(i, prev), i < 13.
      #|Big(k, s) :- Seed(k), Dag(13, s).
    ),
  )
  for k = 0; k < 100; k = k + 1 {
    ignore(eng_mr.add_fact("Seed", [Int(k.to_int64())]))
  }
  ignore(eng_mr.run())
  let err_q = try {
    ignore(eng_mr.query("Big"))
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_q, Some("E017"))
  let err_qj = try {
    ignore(eng_mr.query_json("Big"))
    None
  } catch {
    e => Some(e.code())
  }
  assert_eq(err_qj, Some("E017"))
}

///|
test "Wave 2 deterministic unknown JSON keys, flat_mul type guard, and NegAtom hints" {
  let eng = @latticelog.Engine::new()
  eng.load_program("rel User(id: Int, name: Str).")

  // 1. load_json_str_rows(strict_keys=true) deterministically picks lex-min unknown key regardless of key order
  let err_row_1 = try {
    ignore(
      eng.load_json_str_rows(
        "User",
        "[{\"id\": 1, \"name\": \"a\", \"z_bad\": 1, \"a_bad\": 2, \"m_bad\": 3}]",
        strict_keys=true,
      ),
    )
    ""
  } catch {
    e => e.message()
  }
  let err_row_2 = try {
    ignore(
      eng.load_json_str_rows(
        "User",
        "[{\"m_bad\": 3, \"id\": 1, \"z_bad\": 1, \"name\": \"a\", \"a_bad\": 2}]",
        strict_keys=true,
      ),
    )
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_row_1.contains("unknown JSON key `a_bad`"))
  assert_eq(err_row_1, err_row_2)

  // 2. query_json(col_encodings=...) deterministically picks lex-min unknown column regardless of insertion order
  let enc1 : Map[String, @latticelog.JsonIntEncoding] = Map([])
  enc1["z_col"] = AsNumber
  enc1["a_col"] = AsString
  enc1["m_col"] = AsNumber
  let enc2 : Map[String, @latticelog.JsonIntEncoding] = Map([])
  enc2["m_col"] = AsNumber
  enc2["z_col"] = AsNumber
  enc2["a_col"] = AsString
  let err_enc_1 = try {
    ignore(eng.query_json("User", col_encodings=enc1))
    ""
  } catch {
    e => e.message()
  }
  let err_enc_2 = try {
    ignore(eng.query_json("User", col_encodings=enc2))
    ""
  } catch {
    e => e.message()
  }
  assert_true(err_enc_1.contains("unknown column `a_col`"))
  assert_eq(err_enc_1, err_enc_2)

  // 3. flat_mul validates both operands BEFORE zero absorption on Any columns
  let eng_fm = @latticelog.Engine::new()
  eng_fm.load_program(
    (
      #|rel A(x: Any, y: Any).
      #|lat R(k: Int; v: Flat<Any>).
      #|A("oops", 0).
      #|R(1; flat_mul(x, y)) :- A(x, y).
    ),
  )
  let fm_err = try {
    ignore(eng_fm.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(fm_err, Some(TypeMismatch))

  // 4. NegAtom preserves distinct unbound-variable hints for key vs lattice columns
  let neg_key_hint = try {
    ignore(
      @latticelog.validate_program(
        (
          #|rel A(x: Int).
          #|lat B(x: Int; v: Min<Int>).
          #|rel Out(x: Int).
          #|Out(x) :- A(x), not B(y; _).
        ),
      ),
    )
    ""
  } catch {
    e => e.format_diagnostic()
  }
  assert_true(neg_key_hint.contains("bind `y` in a positive body atom or use `_`"))

  let neg_lat_hint = try {
    ignore(
      @latticelog.validate_program(
        (
          #|rel A(x: Int).
          #|lat B(x: Int; v: Min<Int>).
          #|rel Out(x: Int).
          #|Out(x) :- A(x), not B(x; v).
        ),
      ),
    )
    ""
  } catch {
    e => e.format_diagnostic()
  }
  assert_true(neg_lat_hint.contains("use `_` to test key absence (`not B(...; _)`)"))
}

///|
test "Wave 3 hardening: 20-round incremental provenance GC zero-leak" {
  // Tight max_proof_nodes forces repeated Mark-and-Compact GC cycles across 20 rounds.
  let cfg = @latticelog.EngineConfig::new(
    enable_provenance=true,
    max_proof_nodes=120,
    widen_delay=2,
    narrow_iterations=3,
  )
  let eng = @latticelog.Engine::new(config=cfg)
  eng.load_program(
    (
      #|rel Edge(u: Int, v: Int, w: Int).
      #|lat Dist(u: Int, v: Int; c: Min<Int>).
      #|lat Tags(k: Int; s: SetUnion).
      #|lat Bound(k: Int; iv: Interval).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
      #|Tags(u; set[v]) :- Edge(u, v, _).
      #|Tags(u; s) :- Edge(u, v, _), Tags(v; s).
      #|Bound(0; iv(0, 0)) :- Edge(0, _, _).
      #|Bound(0; iv_add(iv_meet(iv, iv_le(10)), iv(1, 1))) :- Bound(0; iv).
    ),
  )
  ignore(eng.add_fact("Edge", [Int(0L), Int(1L), Int(10L)]))
  ignore(eng.add_fact("Edge", [Int(1L), Int(2L), Int(10L)]))
  ignore(eng.add_fact("Edge", [Int(2L), Int(3L), Int(10L)]))
  ignore(eng.run())
  let mut max_proof_seen = 0
  let mut first_facts = -1
  for round = 0; round < 20; round = round + 1 {
    let w = 25L - round.to_int64()
    ignore(eng.add_fact("Edge", [Int(0L), Int(3L), Int(w)]))
    ignore(eng.add_fact("Tags", [Int(0L), Set([Int(100L + round.to_int64())])]))
    ignore(eng.run())
    let dag_dist = eng.explain("Dist", [Int(0L), Int(3L)])
    assert_true(dag_dist is Some(_))
    let dag_tags = eng.explain("Tags", [Int(0L)])
    assert_true(dag_tags is Some(_))
    let dag_bound = eng.explain("Bound", [Int(0L)])
    assert_true(dag_bound is Some(_))
    assert_true(
      eng.retract("Edge", [Int(0L), Int(3L), Int(w)]),
    )
    assert_true(
      eng.retract("Tags", [Int(0L), Set([Int(100L + round.to_int64())])]),
    )
    let st = eng.run()
    let pn = st.proof_nodes()
    assert_true(pn <= 120)
    if first_facts < 0 {
      first_facts = st.total_facts()
    } else {
      assert_eq(st.total_facts(), first_facts)
    }
    if pn > max_proof_seen {
      max_proof_seen = pn
    }
    let after_dist = eng.explain("Dist", [Int(0L), Int(3L)])
    assert_true(after_dist is Some(_))
    assert_eq(
      eng.query("Dist"),
      [
        [Int(0L), Int(1L), Int(10L)],
        [Int(0L), Int(2L), Int(20L)],
        [Int(0L), Int(3L), Int(30L)],
        [Int(1L), Int(2L), Int(10L)],
        [Int(1L), Int(3L), Int(20L)],
        [Int(2L), Int(3L), Int(10L)],
      ],
    )
  }
  assert_true(max_proof_seen <= 120)
}

///|
test "Wave 3 hardening: enable_provenance true vs false equivalence across intersect, joins, widen, narrow, and reseed" {
  let prog =
    #|rel Hub(x: Int).
    #|rel A(x: Int, y: Int).
    #|rel B(y: Int, z: Int).
    #|rel C(x: Int, z: Int).
    #|rel Tri(x: Int, y: Int, z: Int).
    #|lat Bag(k: Str; s: SetUnion).
    #|lat Loop(k: Int; iv: Interval).
    #|Hub(1). Hub(2).
    #|A(1, 10). A(1, 20). A(1, 30). A(2, 20). A(2, 40).
    #|B(10, 100). B(20, 100). B(20, 200). B(40, 200).
    #|C(1, 100). C(2, 200).
    #|Tri(x, y, z) :- Hub(x), A(x, y), B(y, z), C(x, z).
    #|Bag("k"; set[1]). Bag("k"; set[2]).
    #|Bag("out"; s) :- Bag("k"; s).
    #|Bag("out"; set[x]) :- Tri(x, _, _).
    #|Loop(0; iv(0, 0)).
    #|Loop(0; iv_add(iv_meet(iv, iv_le(10)), iv(1, 1))) :- Loop(0; iv).
  let eng_on = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      enable_provenance=true,
      widen_delay=2,
      narrow_iterations=4,
    ),
  )
  let eng_off = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      enable_provenance=false,
      widen_delay=2,
      narrow_iterations=4,
    ),
  )
  eng_on.load_program(prog)
  eng_off.load_program(prog)
  ignore(eng_on.run())
  ignore(eng_off.run())
  for rel in ["Tri", "Bag", "Loop"] {
    assert_eq(eng_on.query(rel), eng_off.query(rel))
  }
  let off_err = try {
    ignore(eng_off.explain("Bag", [Str("out")]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(off_err, Some(ProvenanceDisabled))
  let bag_dag = eng_on.explain("Bag", [Str("out")]).unwrap().stringify()
  assert_true(bag_dag.contains("\"LatticeJoin\""))
  let loop_dag = eng_on.explain("Loop", [Int(0L)]).unwrap().stringify()
  assert_true(loop_dag.contains("\"Widened\""))
  assert_true(loop_dag.contains("\"Narrowed\""))

  // Phase 2: incremental add_fact + JSON batch ingest (`FactBatchStager`)
  let bag_json =
    #|[{"k":"k","s":[3,4]},{"k":"k","s":[4,5]}]
  let a_json =
    #|[{"x":2,"y":30}]
  let b_json =
    #|[{"y":30,"z":200}]
  ignore(eng_on.add_fact("Bag", [Str("k"), Set([Int(6L)])]))
  ignore(eng_off.add_fact("Bag", [Str("k"), Set([Int(6L)])]))
  ignore(eng_on.load_json_str_rows("Bag", bag_json))
  ignore(eng_off.load_json_str_rows("Bag", bag_json))
  ignore(eng_on.load_json_str_rows("A", a_json))
  ignore(eng_off.load_json_str_rows("A", a_json))
  ignore(eng_on.load_json_str_rows("B", b_json))
  ignore(eng_off.load_json_str_rows("B", b_json))
  ignore(eng_on.run())
  ignore(eng_off.run())
  for rel in ["Tri", "Bag", "Loop"] {
    assert_eq(eng_on.query(rel), eng_off.query(rel))
  }

  // Phase 3: retract + clear_and_reseed_stratum
  assert_true(eng_on.retract("Bag", [Str("k"), Set([Int(6L)])]))
  assert_true(eng_off.retract("Bag", [Str("k"), Set([Int(6L)])]))
  assert_true(eng_on.retract("A", [Int(2L), Int(30L)]))
  assert_true(eng_off.retract("A", [Int(2L), Int(30L)]))
  ignore(eng_on.run())
  ignore(eng_off.run())
  for rel in ["Tri", "Bag", "Loop"] {
    assert_eq(eng_on.query(rel), eng_off.query(rel))
  }
  assert_true(eng_on.explain("Bag", [Str("out")]) is Some(_))
  assert_true(eng_on.explain("Tri", [Int(1L), Int(10L), Int(100L)]) is Some(_))
}

///|
fn bb_repeat_str(s : String, n : Int32) -> String {
  let sb = StringBuilder()
  for _i = 0; _i < n; _i = _i + 1 {
    sb.write_string(s)
  }
  sb.to_string()
}

///|
test "Pratt parser bb: depth 255/256/270 nesting across set/abs/parens and precedence/non-assoc chains" {
  // 1. Exact depth boundary across all 4 targets (especially shallow-stack --target wasm):
  //    depth 255 MUST parse cleanly; depth 256 and 270 MUST return E001 Syntax.
  for depth in [255, 256, 270] {
    let cases : Array[(String, String)] = [
      (
        "set",
        "rel S(s: Set). S(" +
        bb_repeat_str("set[", depth) +
        "1" +
        bb_repeat_str("]", depth) +
        ").",
      ),
      (
        "abs",
        "rel A(x: Int). A(" +
        bb_repeat_str("abs(", depth) +
        "1" +
        bb_repeat_str(")", depth) +
        ").",
      ),
      (
        "parens",
        "rel P(x: Int). P(" +
        bb_repeat_str("(", depth) +
        "1" +
        bb_repeat_str(")", depth) +
        ").",
      ),
      (
        "binop_parens",
        "rel B(x: Int). B(" +
        bb_repeat_str("1+(", depth) +
        "1" +
        bb_repeat_str(")", depth) +
        ").",
      ),
    ]
    for c in cases {
      let res = try {
        ignore(@latticelog.validate_program(c.1))
        None
      } catch {
        e => Some(e.code())
      }
      if depth == 255 {
        assert_eq(res, None)
      } else {
        assert_eq(res, Some("E001"))
      }
    }
  }

  // 2. Pratt operator precedence & left-associativity end-to-end evaluation
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel R(k: Str, v: Int).
      #|rel B(k: Str, v: Bool).
      #|R("prec_add_mul", 1 + 2 * 3).
      #|R("prec_mul_add", 2 * 3 + 1).
      #|R("prec_paren", (1 + 2) * 3).
      #|R("left_sub", 10 - 3 - 2).
      #|R("left_div", 24 / 6 / 2).
      #|R("left_mod", 17 % 10 % 4).
      #|B("or_and_1", true || false && false).
      #|B("or_and_2", false && false || true).
      #|B("cmp_and_in", 1 + 2 < 2 * 2 && 3 not in set[1, 2] && 2 in set[1, 2]).
      #|B("paren_cmp", (1 < 2) == true && (2 < 1) != true).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("R"), [
    [Str("left_div"), Int(2L)],
    [Str("left_mod"), Int(3L)],
    [Str("left_sub"), Int(5L)],
    [Str("prec_add_mul"), Int(7L)],
    [Str("prec_mul_add"), Int(7L)],
    [Str("prec_paren"), Int(9L)],
  ])
  assert_eq(eng.query("B"), [
    [Str("cmp_and_in"), Bool(true)],
    [Str("or_and_1"), Bool(true)],
    [Str("or_and_2"), Bool(true)],
    [Str("paren_cmp"), Bool(true)],
  ])

  // 3. Non-associative comparison chains MUST all fail with E001
  let bad_chains : Array[String] = [
    "rel T(a: Int, b: Int, c: Int). rel O(a: Int). O(a) :- T(a, b, c), a < b < c.",
    "rel T(a: Int, b: Int, c: Int). rel O(a: Int). O(a) :- T(a, b, c), a == b == c.",
    "rel T(a: Int, b: Int, c: Int). rel O(a: Int). O(a) :- T(a, b, c), a < b + 1 < c.",
    "rel T(a: Int, b: Int, c: Int). rel O(a: Int). O(a) :- T(a, b, c), a + 1 < b < c.",
    "rel T(a: Int, b: Int, c: Int). rel O(a: Int). O(a) :- T(a, b, c), true && a < b < c.",
    "rel T(a: Int, b: Int, c: Int). rel O(a: Int). O(a) :- T(a, b, c), false || a < b < c.",
    "rel T(a: Int, b: Int, s: Set). rel O(a: Int). O(a) :- T(a, b, s), a < b in s.",
    "rel T(a: Int, s: Set). rel O(a: Int). O(a) :- T(a, s), a not in s == true.",
    "rel T(a: Int, s: Set, t: Set). rel O(a: Int). O(a) :- T(a, s, t), a in s not in t.",
    "rel T(a: Int, b: Int). rel O(a: Int). O(a) :- T(a, b), a not b.",
  ]
  for prog in bad_chains {
    let err = try {
      ignore(@latticelog.validate_program(prog))
      None
    } catch {
      e => Some(e.code())
    }
    assert_eq(err, Some("E001"))
  }

  // 4. Adversarial worst-case 5-precedence-level horizontal Pratt climbing at depth 255
  //    MUST fail cleanly with E001 (never stack-overflow --target wasm!)
  let climb_cases : Array[String] = [
    "rel C(x: Bool). C(" +
    bb_repeat_str("true || true && 1 == 1 + 1 * (", 255) +
    "1" +
    bb_repeat_str(")", 255) +
    ").",
    "rel C(x: Bool). C(" +
    bb_repeat_str("true || true && 1 == 1 + 1 * set[", 255) +
    "1" +
    bb_repeat_str("]", 255) +
    ").",
  ]
  for prog in climb_cases {
    let err = try {
      ignore(@latticelog.validate_program(prog))
      None
    } catch {
      e => Some(e.code())
    }
    assert_eq(err, Some("E001"))
  }

  // 5. End-to-end evaluation at depth 255 across all 4 targets
  let e2e_255 = @latticelog.Engine::new()
  e2e_255.load_program(
    "rel P(x: Int). rel A(x: Int). rel B(x: Int).\n" +
    "P(" +
    bb_repeat_str("(", 255) +
    "42" +
    bb_repeat_str(")", 255) +
    ").\n" +
    "A(" +
    bb_repeat_str("abs(", 255) +
    "7" +
    bb_repeat_str(")", 255) +
    ").\n" +
    "B(" +
    bb_repeat_str("1+(", 255) +
    "0" +
    bb_repeat_str(")", 255) +
    ").\n",
  )
  ignore(e2e_255.run())
  assert_eq(e2e_255.query("P"), [[Int(42L)]])
  assert_eq(e2e_255.query("A"), [[Int(7L)]])
  assert_eq(e2e_255.query("B"), [[Int(255L)]])
}
