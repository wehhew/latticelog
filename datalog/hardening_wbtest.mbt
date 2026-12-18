///|
/// Whitebox regression tests for v0.2.0 Popperian falsification hardening
/// (covering all 4 P0 + 4 P1 + F1_B1 + P2 F3_2 + P3 F6_4d/F6_7a fixes).

///|
fn hardening_build_nested_set(depth : Int32) -> Value {
  let mut v : Value = Int(0L)
  for _i = 0; _i < depth; _i = _i + 1 {
    v = Set([v])
  }
  v
}

///|
fn hardening_build_shared_set_dag(layers : Int32) -> Value {
  let mut v : Value = Set([Int(0L)])
  for i = 0; i < layers; i = i + 1 {
    v = Set([v, Set([v, Int(i.to_int64())])])
  }
  v
}

///|
fn hardening_build_shared_json_dag(layers : Int32) -> Json {
  let mut j = Json::array([Json::number(0.0)])
  for i = 0; i < layers; i = i + 1 {
    j = Json::array([j, Json::array([j, Json::number(i.to_double())])])
  }
  j
}

///|
test "hardening wb [P0-1]: left-deep binary chains bounded by MAX_PARSE_DEPTH & iterative DFS" {
  // 1. Exact boundary: 255 `+` operators => height 255, depth 1 + 255 = 256 <= 256 (accepted)
  let ok_sb = StringBuilder()
  ok_sb.write_string("rel A(x: Int). A(1")
  for _i = 0; _i < 255; _i = _i + 1 {
    ok_sb.write_string("+1")
  }
  ok_sb.write_string(").")
  ignore(validate_program(ok_sb.to_string()))

  // 2. 256 `+` operators => depth 1 + 256 = 257 > 256 (rejected with E001 Syntax)
  let bad_sb = StringBuilder()
  bad_sb.write_string("rel A(x: Int). A(1")
  for _i = 0; _i < 256; _i = _i + 1 {
    bad_sb.write_string("+1")
  }
  bad_sb.write_string(").")
  let err_256 = try {
    ignore(validate_program(bad_sb.to_string()))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_256, Some(Syntax))

  // 3. 15,000 `+` left-deep bomb fails fast with E001 (no stack overflow!)
  let bomb_sb = StringBuilder()
  bomb_sb.write_string("rel A(x: Int). A(1")
  for _i = 0; _i < 15000; _i = _i + 1 {
    bomb_sb.write_string("+1")
  }
  bomb_sb.write_string(").")
  let err_bomb = try {
    ignore(validate_program(bomb_sb.to_string()))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_bomb, Some(Syntax))

  // 4. Mixed precedence (130 `*` inside 130 `+`) exceeds exact AST height 256 -> E001
  let mix_sb = StringBuilder()
  mix_sb.write_string("rel A(x: Int). A(1")
  for _i = 0; _i < 130; _i = _i + 1 {
    mix_sb.write_string("*1")
  }
  for _i = 0; _i < 130; _i = _i + 1 {
    mix_sb.write_string("+1")
  }
  mix_sb.write_string(").")
  let err_mix = try {
    ignore(validate_program(mix_sb.to_string()))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_mix, Some(Syntax))

  // 5. Boolean `||` and `&&` chains also bounded
  let or_sb = StringBuilder()
  or_sb.write_string("rel B(b: Bool). B(true")
  for _i = 0; _i < 260; _i = _i + 1 {
    or_sb.write_string("||false")
  }
  or_sb.write_string(").")
  let err_or = try {
    ignore(validate_program(or_sb.to_string()))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_or, Some(Syntax))

  // 6. Iterative `topo_sort_binds` handles 2,000 chained `let`s + rejects cycles identically
  let let_sb = StringBuilder()
  let_sb.write_string("rel A(x: Int). rel B(x: Int). B(v1999) :- A(v0)")
  for i = 1; i < 2000; i = i + 1 {
    let_sb.write_string(", let v\{i} = v\{i - 1} + 1")
  }
  let_sb.write_string(".")
  ignore(validate_program(let_sb.to_string()))

  let cyc_err = try {
    ignore(
      validate_program(
        "rel A(x: Int). rel B(x: Int). B(a) :- A(x), let a = b + 1, let b = a + x.",
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(cyc_err, Some(UnboundVariable))

  // 7. Iterative `tarjan_scc` handles 4,000-node DAG chain AND 2,000-node cycle
  let n_dag = 4000
  let adj_dag : Array[Array[Int32]] = Array::makei(n_dag, i => {
    if i + 1 < n_dag {
      [i + 1]
    } else {
      []
    }
  })
  let sccs_dag = tarjan_scc(n_dag, adj_dag)
  assert_eq(sccs_dag.length(), n_dag)
  assert_eq(sccs_dag[0], [n_dag - 1])
  assert_eq(sccs_dag[n_dag - 1], [0])

  let n_cyc = 2000
  let adj_cyc : Array[Array[Int32]] = Array::makei(n_cyc, i => [(i + 1) % n_cyc])
  let sccs_cyc = tarjan_scc(n_cyc, adj_cyc)
  assert_eq(sccs_cyc.length(), 1)
  assert_eq(sccs_cyc[0].length(), n_cyc)
  assert_eq(sccs_cyc[0][0], 0)
  assert_eq(sccs_cyc[0][n_cyc - 1], n_cyc - 1)
}

///|
test "hardening wb [P0-2]: ValTable set_tree_nodes, rollback/clone sync, and dual DAG guards" {
  // 1. Exact `set_tree_nodes` accounting + `rollback_to` & `clone` sync
  let vt = new_val_table(max_arena_cells=1000)
  assert_eq(vt.set_tree_nodes.length(), 1)
  assert_eq(vt.set_tree_nodes[0], 1) // slot 0 = set[]
  let snap = vt.snapshot()
  let s0 = vt.intern_set([pack_inline_int(0L)])
  assert_eq(vt.set_tree_nodes[s0.payload()], 2) // 1 + 1
  let s1 = vt.intern_set([s0, pack_inline_int(1L)])
  assert_eq(vt.set_tree_nodes[s1.payload()], 4) // 1 + 2 + 1
  let s2 = vt.intern_set([s0, s1])
  assert_eq(vt.set_tree_nodes[s2.payload()], 7) // 1 + 2 + 4

  let cloned = vt.clone()
  assert_eq(cloned.set_tree_nodes, vt.set_tree_nodes)
  vt.rollback_to(snap)
  assert_eq(vt.set_tree_nodes.length(), 1)
  assert_eq(cloned.set_tree_nodes.length(), 4) // fork isolation preserved!

  // 2. Pool-time O(1) interception stops 24-layer Set DAG DURING run() under tight AND default budgets
  let dsl_dag =
    #|rel Dag(i: Int, s: Set).
    #|Dag(0, set[0]).
    #|Dag(i + 1, set[prev, set[prev, i]]) :- Dag(i, prev), i < 24.
  let eng_tight = Engine::new(
    config=EngineConfig::new(
      max_facts=100,
      max_arena_cells=1000,
      max_string_bytes=1024,
      max_iterations=100,
    ),
  )
  eng_tight.load_program(dsl_dag)
  let err_tight = try {
    ignore(eng_tight.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_tight, Some(ResourceLimitExceeded))
  assert_true(eng_tight.is_aborted())

  let eng_def = Engine::new()
  eng_def.load_program(dsl_dag)
  let err_def = try {
    ignore(eng_def.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_def, Some(ResourceLimitExceeded))

  // 3. Defense-in-depth: shared MoonBit Value::Set DAG & Json::Array DAG blocked across all entry points
  let v_dag28 = hardening_build_shared_set_dag(28)
  let j_dag28 = hardening_build_shared_json_dag(28)

  let vt2 = new_val_table(max_arena_cells=1000)
  let snap2 = vt2.snapshot()
  let err_intern = try {
    ignore(vt2.intern_value(v_dag28))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_intern, Some(ResourceLimitExceeded))
  vt2.rollback_to(snap2)
  assert_eq(vt2.set_tree_nodes.length(), 1)

  let err_lookup = try {
    ignore(vt2.lookup_value(v_dag28))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_lookup, Some(ResourceLimitExceeded))

  let err_j_dec = try {
    ignore(decode_json_set_iter(j_dag28, vt2))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_j_dec, Some(ResourceLimitExceeded))

  let err_j_val = try {
    ignore(decode_json_set_to_value_iter(j_dag28))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_j_val, Some(ResourceLimitExceeded))

  let err_j_enc = try {
    ignore(encode_value_json(v_dag28, AsString))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_j_enc, Some(ResourceLimitExceeded))

  let err_const = try {
    validate_shred_const_value(v_dag28)
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_const, Some(ResourceLimitExceeded))
}

///|
test "hardening wb [P0-3 & P1-4]: ShredRule DAG cap, online budgets, and optional parent skips children" {
  let eng = Engine::new(config=EngineConfig::new(max_facts=10))
  eng.load_program("rel R(a: Int).")

  // 1. 28-layer shared ShredRule binary DAG rejected upfront with E015 DecodeError
  let mut r_dag = ShredRule::new()
  for _i = 0; _i < 28; _i = _i + 1 {
    r_dag = ShredRule::new(children=[r_dag, r_dag])
  }
  let err_dag = try {
    ignore(eng.load_json_shred(Json::object(Map([])), ShredSpec::new([r_dag])))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_dag, Some(DecodeError))

  // 2. Exact depth boundary: depth 64 accepted, depth 65 rejected with DecodeError
  let mut r64 = ShredRule::new()
  for _i = 0; _i < 64; _i = _i + 1 {
    r64 = ShredRule::new(children=[r64])
  }
  assert_eq(
    eng.load_json_shred(Json::object(Map([])), ShredSpec::new([r64])),
    0,
  )
  let r65 = ShredRule::new(children=[r64])
  let err_d65 = try {
    ignore(eng.load_json_shred(Json::object(Map([])), ShredSpec::new([r65])))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_d65, Some(DecodeError))

  // 3. Exact 4096/4097 node boundary + wide rule DAG stack-budget guard (sentinel leaf kills `- work.length()` mutant!)
  assert_eq(
    eng.load_json_shred(
      Json::object(Map([])),
      ShredSpec::new(Array::make(4096, ShredRule::new())),
    ),
    0,
  )
  let err_4097 = try {
    ignore(
      eng.load_json_shred(
        Json::object(Map([])),
        ShredSpec::new(Array::make(4097, ShredRule::new())),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_4097, Some(DecodeError))

  let sentinel_leaf = ShredRule::new(rel="R", cols=[Const(Float(0.0 / 0.0))])
  let mut r_wide = sentinel_leaf
  for _i = 0; _i < 2; _i = _i + 1 {
    r_wide = ShredRule::new(children=Array::make(4000, r_wide))
  }
  let err_wide = try {
    ignore(eng.load_json_shred(Json::object(Map([])), ShredSpec::new([r_wide])))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_wide, Some(DecodeError))

  // 4. Online max_facts breaker stops unique fan-out early while preserving duplicate collapsing
  let eng_dup = Engine::new(config=EngineConfig::new(max_facts=5))
  eng_dup.load_program("rel R(x: Int).")
  let row_arr = Array::make(40, Json::number(1.0))
  let mat = Json::array(Array::make(40, Json::array(row_arr)))
  let spec_dup = ShredSpec::new([
    ShredRule::new(path=[EachElem], children=[
      ShredRule::new(path=[EachElem], rel="R", cols=[SelfVal]),
    ]),
  ])
  assert_eq(eng_dup.load_json_shred(mat, spec_dup), 1)

  let eng_uniq = Engine::new(config=EngineConfig::new(max_facts=5))
  eng_uniq.load_program("rel R(a: Int, b: Int).")
  let spec_uniq = ShredSpec::new([
    ShredRule::new(path=[EachElemIndexed("i")], children=[
      ShredRule::new(path=[EachElemIndexed("j")], rel="R", cols=[
        Ctx("i"),
        Ctx("j"),
      ]),
    ]),
  ])
  let before_cells = eng_uniq.stats().arena_cells()
  let err_uniq = try {
    ignore(eng_uniq.load_json_shred(mat, spec_uniq))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_uniq, Some(ResourceLimitExceeded))
  assert_eq(eng_uniq.stats().arena_cells(), before_cells)

  // 5. [P1-4] optional=true parent skips children when parent row skipped (0 phantom child rows)
  let eng_opt = Engine::new()
  eng_opt.load_program(
    "rel Parent(idx: Int, a: Int). rel Child(idx: Int, tag: Str).",
  )
  let spec_opt = ShredSpec::new([
    ShredRule::new(
      path=[EachElemIndexed("i")],
      rel="Parent",
      cols=[Ctx("i"), Field("a")],
      optional=true,
      children=[
        ShredRule::new(rel="Child", cols=[Ctx("i"), Const(Str("emitted"))]),
      ],
    ),
  ])
  let loaded = eng_opt.load_json_str_shred("[null, {}, {\"a\": 7}]", spec_opt)
  assert_eq(loaded, 2)
  assert_eq(eng_opt.query("Parent"), [[Int(2L), Int(7L)]])
  assert_eq(eng_opt.query("Child"), [[Int(2L), Str("emitted")]])
}

///|
test "hardening wb [P0-4]: Tier-0 never hoists LitSet above preceding guards (Engine == RefOracle)" {
  let s64 = hardening_build_nested_set(64)
  for
    dsl in [
      "rel Data(k: Int, v: Int, s: Set). rel Out(k: Int). Out(k) :- Data(k, v, s), v < 10, let s2 = set[s].",
      "rel Data(k: Int, v: Int, s: Set). rel Out(k: Int). Out(k) :- Data(k, v, s), v < 10, set[s] == set[].",
    ] {
    // Rejected by `v < 10`: BOTH Engine and RefOracle MUST succeed with 0 rows!
    let eng = Engine::new()
    eng.load_program(dsl)
    ignore(eng.add_fact("Data", [Int(1L), Int(5000L), s64]))
    ignore(eng.run())
    assert_eq(eng.query("Out"), [])

    let oracle = new_ref_oracle()
    oracle.load_program(dsl)
    ignore(oracle.add_fact("Data", [Int(1L), Int(5000L), s64]))
    ignore(oracle.run())
    assert_eq(oracle.query("Out"), [])

    // Accepted by `v < 10`: Engine MUST still raise E017 MAX_SET_DEPTH!
    let eng_hit = Engine::new()
    eng_hit.load_program(dsl)
    ignore(eng_hit.add_fact("Data", [Int(1L), Int(5L), s64]))
    let err_hit = try {
      ignore(eng_hit.run())
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err_hit, Some(ResourceLimitExceeded))
  }
}

///|
test "hardening wb [P1-1]: safe_json_string sanitizes lone surrogates without panicking .stringify()" {
  // Unit tests for sanitize_json_str
  assert_eq(sanitize_json_str(""), "")
  assert_eq(sanitize_json_str("hello 😀 world"), "hello 😀 world")
  let lone_hi = "a😀b".unsafe_view(start=1, end=2).to_owned() // 0xD83D
  let lone_lo = "a😀b".unsafe_view(start=2, end=3).to_owned() // 0xDE00
  assert_eq(sanitize_json_str(lone_hi), "\u{FFFD}")
  assert_eq(sanitize_json_str(lone_lo), "\u{FFFD}")
  assert_eq(sanitize_json_str(lone_lo + lone_hi), "\u{FFFD}\u{FFFD}")
  assert_eq(
    sanitize_json_str(lone_hi + "😀" + lone_lo),
    "\u{FFFD}😀\u{FFFD}",
  )
  assert_eq(sanitize_json_str("\"" + lone_lo), "\"\u{FFFD}")

  // End-to-end query_json().stringify() & explain().stringify() never panic, while RowView/query() remain lossless
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Raw(s: Str).
      #|rel Bad(s: Str).
      #|Raw("a😀b").
      #|Bad(str_concat("\"", str_slice(s, 2, 3))) :- Raw(s).
    ),
  )
  ignore(eng.run())
  let qj = eng.query_json("Bad")
  let qj_str = qj.stringify()
  assert_true(qj_str.contains("\u{FFFD}"))
  // Verify output is 100% valid JSON parseable by @json.parse
  ignore(@json.parse(qj_str))

  let raw_rows = eng.query("Bad")
  assert_eq(raw_rows.length(), 1)
  guard raw_rows[0][0] is Str(raw_s) else { abort("expected Str") }
  assert_eq(raw_s.length(), 2)
  assert_eq(raw_s.unsafe_get(1), 0xDE00) // lossless in query()!

  let mut rv_u16 : UInt16 = 0
  eng.query_rows("Bad", rv => rv_u16 = rv.get_str(0).unsafe_get(1))
  assert_eq(rv_u16, 0xDE00) // lossless in RowView!

  let dag = eng.explain("Bad", [raw_rows[0][0]]).unwrap()
  let dag_str = dag.stringify()
  assert_true(dag_str.contains("\u{FFFD}"))
  ignore(@json.parse(dag_str))
}

///|
test "hardening wb [P1-2 & P1-3]: bidirectional Float(1.0) round-trip & repr=None 2^53 E014 guard" {
  // 1. [P1-2] Both in-memory AND stringified round-trips preserve Float(0.0/1.0/-5.0/2^53) vs Int(1)
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program("rel R(k: Any).")
  ignore(
    eng.load_json_str_rows(
      "R", "[{\"k\":0.0},{\"k\":1.0},{\"k\":-5.0},{\"k\":9007199254740992.0},{\"k\":1}]",
    ),
  )
  ignore(eng.run())
  let rows_json = eng.query_json("R", int_encoding=AsNumber)
  guard rows_json is Array(arr) else { abort("expected array") }
  assert_eq(arr.length(), 5)
  let text_json = rows_json.stringify()
  assert_true(text_json.contains("0.0"))
  assert_true(text_json.contains("1.0"))
  assert_true(text_json.contains("-5.0"))
  assert_true(text_json.contains("9007199254740992.0"))

  // In-memory explain_json + text explain_json_str on every single row
  for row in arr {
    assert_true(eng.explain_json("R", row) is Some(_))
    assert_true(eng.explain_json_str("R", row.stringify()) is Some(_))
  }

  // Idempotent load_json_rows (in-memory) & load_json_str_rows (text) -> 0 duplicates!
  assert_eq(eng.load_json_rows("R", rows_json), 0)
  assert_eq(eng.load_json_str_rows("R", text_json), 0)

  // In-memory retract_key_json & text retract_key_json_str on cloned engines
  let f_mem = eng.fork()
  let f_txt = eng.fork()
  for row in arr {
    assert_true(f_mem.retract_key_json("R", row))
    assert_true(f_txt.retract_key_json_str("R", row.stringify()))
  }
  assert_eq(f_mem.query("R"), [])
  assert_eq(f_txt.query("R"), [])

  // 2. [P1-3] Pre-parsed repr=None integer outside +-(2^53 - 1) raises E014 in Any, Set, and load_json_doc
  let bad_pos = Json::number(9007199254740992.0)
  let bad_neg = Json::number(-9007199254740992.0)
  let eng_p = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng_p.load_program("rel A(k: Any). rel S(s: Set). rel F(v: Float).")
  for bad_n in [bad_pos, bad_neg] {
    let m : Map[String, Json] = Map([])
    m["k"] = bad_n
    let err_a = try {
      ignore(eng_p.load_json_rows("A", Json::array([Json::object(m)])))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err_a, Some(JsonPrecisionError))

    let err_exp = try {
      ignore(eng_p.explain_json("A", Json::array([bad_n])))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err_exp, Some(JsonPrecisionError))

    let sm : Map[String, Json] = Map([])
    sm["s"] = Json::array([bad_n])
    let err_s = try {
      ignore(eng_p.load_json_rows("S", Json::array([Json::object(sm)])))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err_s, Some(JsonPrecisionError))

    let dm : Map[String, Json] = Map([])
    dm["id"] = bad_n
    let err_d = try {
      ignore(eng_p.load_json_doc(Json::object(dm)))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err_d, Some(JsonPrecisionError))
  }
  // Typed Float column still accepts 9007199254740992.0 (repr=None) cleanly
  let fm : Map[String, Json] = Map([])
  fm["v"] = bad_pos
  assert_eq(eng_p.load_json_rows("F", Json::array([Json::object(fm)])), 1)
}

///|
test "hardening wb [F1_B1, F3_2, F6_4d, F6_7a]: E006 Flat<Any>, no-op widening telemetry, lexer/parser" {
  // 1. [F1_B1] Same-SCC Mono(Flat(Any)) blocked in flat_add/sub/mul (including mixed Flat<Any>+Flat<Int>)
  for
    bad_prog in [
      "lat A(k: Int; v: Flat<Any>). lat C(k: Int; v: Flat<Int>). C(1; flat_mul(a, 0)) :- A(1; a). A(1; c) :- C(1; c).",
      "lat A(k: Int; v: Flat<Any>). A(1; flat_add(a, 1)) :- A(1; a).", "lat A(k: Int; v: Flat<Any>). A(1; flat_sub(a, 1)) :- A(1; a).",
      "lat A(k: Int; v: Flat<Any>). lat B(k: Int; v: Flat<Int>). B(1; flat_mul(a, b)) :- A(1; a), B(1; b). A(1; b) :- B(1; b).",
    ] {
    let err = try {
      ignore(validate_program(bad_prog))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err, Some(NonMonotoneLatticeRead))
  }
  // Cross-stratum Flat<Any> (discrete) and same-SCC Flat<Int>/Flat<Float> remain legal!
  ignore(
    validate_program(
      (
        #|lat A(k: Int; v: Flat<Any>).
        #|lat C(k: Int; v: Flat<Int>).
        #|C(1; flat_mul(a, 0)) :- A(1; a).
      ),
    ),
  )
  ignore(
    validate_program(
      (
        #|lat F(k: Int; v: Flat<Int>).
        #|lat G(k: Int; v: Flat<Float>).
        #|F(1; flat_add(a, 1)) :- F(1; a).
        #|G(1; flat_mul(a, 2.0)) :- G(1; a).
      ),
    ),
  )

  // 2. [P2 F3_2] No-op threshold widening reports widening_applied() == 0 (Engine == RefOracle)
  let dsl_noop =
    #|lat Loop(k: Str; r: Interval).
    #|Loop("i"; iv(0, 0)).
    #|Loop("i"; iv_add(iv_meet(r, iv_le(3)), iv(1, 1))) :- Loop("i"; r).
  let eng_w = Engine::new(
    config=EngineConfig::new(
      widen_delay=1,
      widen_thresholds=[2L, 3L, 4L],
      narrow_iterations=4,
      enable_provenance=true,
    ),
  )
  eng_w.load_program(dsl_noop)
  let st_w = eng_w.run()
  assert_eq(st_w.widening_applied(), 0)
  assert_eq(st_w.narrowing_applied(), 0)
  assert_eq(eng_w.query("Loop"), [
    [Str("i"), Interval(lo=Some(0L), hi=Some(4L))],
  ])

  let oracle_w = new_ref_oracle(
    widen_delay=1,
    widen_thresholds=[2L, 3L, 4L],
    narrow_iterations=4,
  )
  oracle_w.load_program(dsl_noop)
  let ost_w = oracle_w.run()
  assert_eq(ost_w.widening_applied, 0)

  // 3. [P3 F6_4d] Leading zeros before INT64_MIN
  let eng_lz = Engine::new()
  eng_lz.load_program(
    "rel A(k: Int, v: Int). A(1, -09223372036854775808). A(2, -00009223372036854775808). A(3, 0000).",
  )
  ignore(eng_lz.run())
  assert_eq(eng_lz.query("A"), [
    [Int(1L), Int(@int64.MIN_VALUE)],
    [Int(2L), Int(@int64.MIN_VALUE)],
    [Int(3L), Int(0L)],
  ])
  let err_pos_lz = try {
    ignore(validate_program("rel A(x: Int). A(09223372036854775808)."))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_pos_lz, Some(IntegerOverflow))

  // 4. [P3 F6_7a] Wildcard `_` rejected as relation name or column name
  for
    bad_u in [
      "rel _(x: Int).", "lat _(x: Int; v: Min<Int>).", "rel A(_: Int).", "lat A(k: Int; _: Min<Int>).",
      "rel A(x: Int). _(1).",
    ] {
    let err_u = try {
      ignore(validate_program(bad_u))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(err_u, Some(Syntax))
  }
  // Unnamed columns and pattern wildcards stay legal
  ignore(validate_program("rel A(Int, Str). rel B(x: Int). B(x) :- A(x, _)."))
}

///|
test "hardening wb [followup]: ShredSpec multiplicative DAG cap, monotone steps, single-pass lat/0-arity shred" {
  // 1. Multiplicative Coalesce x Const(Set) DAG blocked by shared Const NodeBudget (E017)
  let eng_dag = Engine::new()
  eng_dag.load_program("rel S(s: Set).")
  let big_set = hardening_build_shared_set_dag(11) // ~8k nodes <= 262_144
  let mut ce = ShredExpr::Const(big_set)
  for _i = 0; _i < 10; _i = _i + 1 {
    ce = Coalesce([ce, ce]) // 2047 nodes <= 4096, 1024 Const leaves => ~8M Set nodes!
  }
  let err_const_mul = try {
    ignore(
      eng_dag.load_json_shred(
        Json::object(Map([])),
        ShredSpec::new([ShredRule::new(rel="S", cols=[ce])]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_const_mul, Some(ResourceLimitExceeded))

  // 2. Multiplicative ShredRule x Coalesce DAG blocked by spec-wide expr cap (65,536 -> E015)
  let eng_r = Engine::new()
  eng_r.load_program("rel R(a: Int).")
  let mut expr_255 = ShredExpr::Const(Int(1L))
  for _i = 0; _i < 7; _i = _i + 1 {
    expr_255 = Coalesce([expr_255, expr_255]) // 255 expr nodes <= 4096
  }
  let mut rule_dag = ShredRule::new(rel="R", cols=[expr_255])
  for _i = 0; _i < 10; _i = _i + 1 {
    rule_dag = ShredRule::new(children=[rule_dag, rule_dag]) // 1024 leaves * 255 = 261,120 > 65,536!
  }
  let err_expr_mul = try {
    ignore(
      eng_r.load_json_shred(Json::object(Map([])), ShredSpec::new([rule_dag])),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_expr_mul, Some(DecodeError))

  // 3. Exact 65,536/65,537 spec-wide expr node boundary + stack-budget sentinel leaf
  let expr_4096 = ShredExpr::Coalesce(Array::make(4095, Const(Int(1L))))
  let rules_ok = Array::make(16, ShredRule::new(rel="R", cols=[expr_4096])) // 16 * 4096 = 65,536
  assert_eq(
    eng_r.load_json_shred(Json::object(Map([])), ShredSpec::new(rules_ok)),
    1,
  )
  let rules_over = Array::make(16, ShredRule::new(rel="R", cols=[expr_4096]))
  rules_over.push(ShredRule::new(rel="R", cols=[Const(Float(0.0 / 0.0))])) // 65,537th expr node!
  let err_spec_over = try {
    ignore(
      eng_r.load_json_shred(Json::object(Map([])), ShredSpec::new(rules_over)),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_spec_over, Some(DecodeError))

  // 4. Monotone shred_step_limit across boundaries (no cliff at 1_000_000, no overflow)
  let limits = [
    0, 100, 1024, 1025, 1_000_000, 1_000_001, 4_000_000, 500_000_000, 2_147_483_647,
  ]
  for i = 1; i < limits.length(); i = i + 1 {
    assert_true(shred_step_limit(limits[i]) >= shred_step_limit(limits[i - 1]))
  }
  assert_eq(shred_step_limit(1_000_000), 4_000_000)
  assert_eq(shred_step_limit(1_000_001), 4_000_004)
  let nulls = Json::array(Array::make(400_000, Json::null()))
  let spec_skip = ShredSpec::new([
    ShredRule::new(
      path=[EachElemIndexed("i")],
      rel="P",
      cols=[Ctx("i"), Field("a")],
      optional=true,
    ),
  ])
  for cap in [1_000_000, 1_000_001] {
    let eng_m = Engine::new(config=EngineConfig::new(max_arena_cells=cap))
    eng_m.load_program("rel P(i: Int, a: Int).")
    assert_eq(eng_m.load_json_shred(nulls, spec_skip), 0)
  }

  // 5. 0-arity relation shred under exact minimal budget (4 ValTable + 16 epoch = 20 cells) & idempotent reload of existing rows
  let eng0 = Engine::new(
    config=EngineConfig::new(max_arena_cells=20, max_facts=1),
  )
  eng0.load_program("rel Flag().")
  assert_eq(
    eng0.load_json_shred(
      Json::object(Map([])),
      ShredSpec::new([ShredRule::new(rel="Flag")]),
    ),
    1,
  )
  assert_eq(eng0.query("Flag"), [[]])
  assert_eq(
    eng0.load_json_shred(
      Json::object(Map([])),
      ShredSpec::new([ShredRule::new(rel="Flag")]),
    ),
    0,
  )
  assert_eq(eng0.stats().arena_cells(), 20)

  let eng_ex = Engine::new(
    config=EngineConfig::new(max_facts=51, max_arena_cells=55),
  )
  eng_ex.load_program(
    "rel X(v: Int). X(x) :- X(x). rel Flag(). Flag() :- Flag().",
  )
  eng_ex.clear_derived()
  let xs : Array[Json] = Array(capacity=50)
  for i = 0; i < 50; i = i + 1 {
    ignore(eng_ex.add_fact("X", [Int(i.to_int64())]))
    xs.push(Json::number(i.to_double()))
  }
  assert_eq(eng_ex.stats().arena_cells(), 54)
  let reload_spec = ShredSpec::new([
    ShredRule::new(path=[EachElem], rel="X", cols=[SelfVal]),
    ShredRule::new(rel="Flag"),
  ])
  assert_eq(eng_ex.load_json_shred(Json::array(xs), reload_spec), 1)
  assert_eq(eng_ex.stats().arena_cells(), 55)

  // 6. Tight max_facts=1 lat same-key multi-update merge (new key + existing key + 2nd key rejection)
  let eng_lat = Engine::new(
    config=EngineConfig::new(max_facts=1, enable_provenance=true),
  )
  eng_lat.load_program("lat Cost(k: Int; v: Min<Int>).")
  let lat_spec = ShredSpec::new([
    ShredRule::new(path=[EachElem], rel="Cost", cols=[Field("k"), Field("v")]),
  ])
  let n_lat = eng_lat.load_json_str_shred(
    "[{\"k\":1,\"v\":10},{\"k\":1,\"v\":5},{\"k\":1,\"v\":20},{\"k\":1,\"v\":5}]",
    lat_spec,
  )
  assert_eq(n_lat, 3)
  assert_eq(eng_lat.stats().total_facts(), 1)
  assert_eq(eng_lat.query("Cost"), [[Int(1L), Int(5L)]])
  assert_true(eng_lat.explain("Cost", [Int(1L)]) is Some(_))
  // Further updates to existing key k=1 under max_facts=1 still succeed
  assert_eq(
    eng_lat.load_json_str_shred(
      "[{\"k\":1,\"v\":3},{\"k\":1,\"v\":8}]", lat_spec,
    ),
    2,
  )
  assert_eq(eng_lat.query("Cost"), [[Int(1L), Int(3L)]])
  // Adding a 2nd distinct key k=2 trips max_facts=1 atomically
  let err_lat2 = try {
    ignore(eng_lat.load_json_str_shred("[{\"k\":2,\"v\":1}]", lat_spec))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_lat2, Some(ResourceLimitExceeded))
  assert_eq(eng_lat.stats().total_facts(), 1)
}

///|
test "hardening wb [followup]: float fast-path round-trip, rule_name lone surrogate, materialize limit & bounded_cap" {
  // 1. Fractional fast-path omits repr; 0.0 uses static "0.0"; exotic floats round-trip both ways
  assert_true(encode_float_json(0.25) is Number(0.25, repr=None))
  assert_true(encode_float_json(0.0) is Number(0.0, repr=Some("0.0")))
  assert_true(encode_float_json(-0.0) is Number(0.0, repr=Some("0.0")))
  assert_true(encode_float_json(1.0) is Number(1.0, repr=Some("1.0")))

  let eng_f = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng_f.load_program("rel R(k: Any).")
  let floats = [
    0.0, 1.0, -5.0, 0.25, -0.5, 1.0e-7, 5.0e-324, 4503599627370495.5, 9007199254740992.0,
    -9007199254740992.0, 1.0e20, 1.0e21, 1.7976931348623157e+308,
  ]
  for d in floats {
    assert_true(eng_f.add_fact("R", [Float(d)]))
  }
  ignore(eng_f.run())
  let qj = eng_f.query_json("R", int_encoding=AsNumber)
  guard qj is Array(rows) else { abort("expected array") }
  assert_eq(rows.length(), floats.length())
  let qj_txt = qj.stringify()
  assert_eq(eng_f.load_json_rows("R", qj), 0)
  assert_eq(eng_f.load_json_str_rows("R", qj_txt), 0)
  let f_mem = eng_f.fork()
  let f_txt = eng_f.fork()
  for r in rows {
    assert_true(eng_f.explain_json("R", r) is Some(_))
    assert_true(eng_f.explain_json_str("R", r.stringify()) is Some(_))
    assert_true(f_mem.retract_key_json("R", r))
    assert_true(f_txt.retract_key_json_str("R", r.stringify()))
  }
  assert_eq(f_mem.query("R"), [])
  assert_eq(f_txt.query("R"), [])

  // 2. Lone surrogate inside rule source text (rule_name in Proof DAG) sanitizes cleanly
  let lone_hi = "a😀b".unsafe_view(start=1, end=2).to_owned()
  let eng_rn = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng_rn.load_program(
    "rel In(s: Str). rel Out(s: Str). In(\"ok\"). Out(s) :- In(s), s != \"\{lone_hi}\".",
  )
  ignore(eng_rn.run())
  let dag_s = eng_rn.explain("Out", [Str("ok")]).unwrap().stringify()
  assert_true(dag_s.contains("\u{FFFD}"))
  ignore(@json.parse(dag_s))

  // 3. materialize_node_limit scales with max_arena_cells while multi-row near-limit Set still trips E017
  let vt_def = new_val_table()
  assert_eq(vt_def.materialize_node_limit(), MAX_MATERIALIZE_NODES)
  let vt_big = new_val_table(max_arena_cells=10_000_000)
  assert_eq(vt_big.materialize_node_limit(), 10_000_000)

  let eng_mr = Engine::new()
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
  // Dag(13) has ~49,151 tree nodes <= 262,144; 100 rows => ~4,915,200 > 4,000,000!
  for k = 0; k < 100; k = k + 1 {
    ignore(eng_mr.add_fact("Seed", [Int(k.to_int64())]))
  }
  ignore(eng_mr.run())
  let err_q = try {
    ignore(eng_mr.query("Big"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_q, Some(ResourceLimitExceeded))
  let err_qj = try {
    ignore(eng_mr.query_json("Big"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_qj, Some(ResourceLimitExceeded))
  // RowView scalar column projection works in O(1) without materializing the Set column
  let mut key_sum = 0L
  eng_mr.query_rows("Big", rv => key_sum += rv.get_int64(0))
  assert_eq(key_sum, 4950L)

  // 4. bounded_cap preserves left-to-right error precedence (NaN at index 0 -> FloatNonFinite)
  let vt_small = new_val_table(max_arena_cells=50)
  let nan_arr : Array[Value] = Array::make(1000, Int(0L))
  nan_arr[0] = Float(0.0 / 0.0)
  let err_nan = try {
    ignore(vt_small.lookup_value(Set(nan_arr)))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_nan, Some(FloatNonFinite))
}
