///|
/// v0.3.0 prep: standalone retract / DRedL / SetUnion semantic oracle suite.
///
/// Every case compares incremental `retract` / `retract_key` + `run()` against a
/// fresh clean `Engine` rebuilt from the remaining EDB facts. When
/// `enable_provenance=true`, surviving keys must still export a non-null
/// `explain()` DAG with no dangling reference to a retracted EDB fact.
///
/// Public `.mbti` only. Must pass on wasm-gc, wasm, js, and native.

///|
fn v030_cfg(
  prov : Bool,
  widen_delay~ : Int32 = 3,
  narrow_iterations~ : Int32 = 0,
  widen_thresholds~ : ArrayView[Int64] = [],
) -> @latticelog.EngineConfig {
  @latticelog.EngineConfig::new(
    enable_provenance=prov,
    widen_delay~,
    narrow_iterations~,
    widen_thresholds~,
  )
}

///|
fn v030_engine(
  prog : String,
  prov : Bool,
  widen_delay~ : Int32 = 3,
  narrow_iterations~ : Int32 = 0,
  widen_thresholds~ : ArrayView[Int64] = [],
) -> @latticelog.Engine raise @latticelog.DatalogError {
  let eng = @latticelog.Engine::new(
    config=v030_cfg(prov, widen_delay~, narrow_iterations~, widen_thresholds~),
  )
  eng.load_program(prog)
  ignore(eng.run())
  eng
}

///|
fn v030_key_prefix(
  row : Array[@latticelog.Value],
  key_arity : Int32,
) -> Array[@latticelog.Value] {
  let key : Array[@latticelog.Value] = []
  for i = 0; i < key_arity; i = i + 1 {
    key.push(row[i])
  }
  key
}

///|
fn v030_assert_queries_eq(
  inc : @latticelog.Engine,
  fresh : @latticelog.Engine,
  rels : Array[String],
) -> Unit raise {
  for rel in rels {
    assert_eq(inc.query(rel), fresh.query(rel))
  }
}

///|
fn v030_assert_explained(
  eng : @latticelog.Engine,
  rel : String,
  key_arity : Int32,
) -> Unit raise {
  let rows = eng.query(rel)
  for row in rows {
    match eng.explain(rel, v030_key_prefix(row, key_arity)) {
      Some(_) => ()
      None =>
        fail(
          "explain() returned None for live \{rel} row after incremental retract",
        )
    }
  }
}

///|
fn v030_assert_explain_consistency(
  inc : @latticelog.Engine,
  fresh : @latticelog.Engine,
  rel : String,
  key_arity : Int32,
) -> Unit raise {
  v030_assert_explained(inc, rel, key_arity)
  v030_assert_explained(fresh, rel, key_arity)
  let inc_rows = inc.query(rel)
  let fresh_rows = fresh.query(rel)
  assert_eq(inc_rows.length(), fresh_rows.length())
  for row in inc_rows {
    let key = v030_key_prefix(row, key_arity)
    match (inc.explain(rel, key), fresh.explain(rel, key)) {
      (Some(_), Some(_)) => ()
      _ =>
        fail(
          "explain() consistency failed for \{rel}: incremental and fresh Engine must both be non-null",
        )
    }
  }
}

///|
fn v030_assert_no_edb_fact(
  dag : Json,
  rel : String,
  key : Array[Json],
) -> Unit raise {
  guard dag is Object(top) else { fail("explain DAG must be a JSON object") }
  guard top.get("nodes") is Some(nodes_j) else {
    fail("explain DAG missing nodes")
  }
  guard nodes_j is Object(nodes) else {
    fail("explain DAG nodes must be an object")
  }
  let mut found = false
  nodes.each(fn(_id, node) {
    match node {
      Object(nobj) =>
        match (nobj.get("type"), nobj.get("rel"), nobj.get("key")) {
          (Some(String("EdbFact")), Some(String(r)), Some(Array(k))) =>
            if r == rel && k == key {
              found = true
            }
          _ => ()
        }
      _ => ()
    }
  })
  if found {
    fail("dangling EdbFact \{rel} still present in explain() DAG")
  }
}

///|
fn v030_assert_oracle(
  inc : @latticelog.Engine,
  fresh : @latticelog.Engine,
  rels : Array[(String, Int32)],
  prov : Bool,
) -> Unit raise {
  let names : Array[String] = []
  for pair in rels {
    names.push(pair.0)
  }
  v030_assert_queries_eq(inc, fresh, names)
  if prov {
    for pair in rels {
      v030_assert_explain_consistency(inc, fresh, pair.0, pair.1)
    }
  }
}

///|
fn v030_reach_schema() -> String {
  (
    #|rel Edge(u: Str, v: Str).
    #|rel Reach(u: Str, v: Str).
    #|Reach(u, v) :- Edge(u, v).
    #|Reach(u, w) :- Reach(u, v), Edge(v, w).
  )
}

///|
fn v030_load_str_edges(edges : Array[(String, String)]) -> String {
  let buf = StringBuilder()
  buf.write_string(v030_reach_schema())
  buf.write_char('\n')
  for e in edges {
    buf.write_string("Edge(\"\{e.0}\", \"\{e.1}\").\n")
  }
  buf.to_string()
}

///|
fn v030_diamond_edges() -> Array[(String, String)] {
  [("A", "B"), ("B", "D"), ("A", "C"), ("C", "D")]
}

///|
fn v030_cycle_edges() -> Array[(String, String)] {
  [("S", "A"), ("A", "B"), ("B", "C"), ("C", "A")]
}

///|
fn v030_drop_edge(
  edges : Array[(String, String)],
  u : String,
  v : String,
) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for e in edges {
    if e.0 != u || e.1 != v {
      out.push(e)
    }
  }
  out
}

///|
test "v0.3.0 prep: DRed diamond alternative derivation + explain surviving path" {
  for prov in [false, true] {
    let remaining_bd = v030_drop_edge(v030_diamond_edges(), "B", "D")
    let inc = v030_engine(v030_load_str_edges(v030_diamond_edges()), prov)
    assert_true(inc.retract("Edge", [Str("B"), Str("D")]))
    ignore(inc.run())
    let fresh_bd = v030_engine(v030_load_str_edges(remaining_bd), prov)
    v030_assert_oracle(inc, fresh_bd, [("Edge", 2), ("Reach", 2)], prov)
    assert_true(inc.query("Reach").contains([Str("A"), Str("D")]))
    if prov {
      match inc.explain("Reach", [Str("A"), Str("D")]) {
        Some(dag) => {
          v030_assert_no_edb_fact(dag, "Edge", [
            Json::string("B"),
            Json::string("D"),
          ])
          let s = dag.stringify()
          assert_true(s.contains("\"key\":[\"C\",\"D\"]"))
          assert_false(s.contains("\"key\":[\"B\",\"D\"]"))
        }
        None => fail("Reach(A, D) missing proof after retracting B->D")
      }
    }

    assert_true(inc.retract_key("Edge", [Str("C"), Str("D")]))
    ignore(inc.run())
    let remaining_cd = v030_drop_edge(remaining_bd, "C", "D")
    let fresh_cd = v030_engine(v030_load_str_edges(remaining_cd), prov)
    v030_assert_oracle(inc, fresh_cd, [("Edge", 2), ("Reach", 2)], prov)
    assert_false(inc.query("Reach").contains([Str("A"), Str("D")]))
    if prov {
      assert_true(inc.explain("Reach", [Str("A"), Str("D")]) is None)
      assert_true(fresh_cd.explain("Reach", [Str("A"), Str("D")]) is None)
    }
  }
}

///|
test "v0.3.0 prep: DRed self-supporting cycle trap after retracting entry edge" {
  for prov in [false, true] {
    let inc = v030_engine(v030_load_str_edges(v030_cycle_edges()), prov)
    assert_true(inc.query("Reach").contains([Str("S"), Str("A")]))
    assert_true(inc.query("Reach").contains([Str("S"), Str("B")]))
    assert_true(inc.query("Reach").contains([Str("S"), Str("C")]))
    assert_true(inc.retract("Edge", [Str("S"), Str("A")]))
    ignore(inc.run())
    let fresh = v030_engine(
      v030_load_str_edges(v030_drop_edge(v030_cycle_edges(), "S", "A")),
      prov,
    )
    v030_assert_oracle(inc, fresh, [("Edge", 2), ("Reach", 2)], prov)
    let reach = inc.query("Reach")
    assert_false(reach.contains([Str("S"), Str("A")]))
    assert_false(reach.contains([Str("S"), Str("B")]))
    assert_false(reach.contains([Str("S"), Str("C")]))
    assert_true(reach.contains([Str("A"), Str("B")]))
    assert_true(reach.contains([Str("A"), Str("C")]))
    if prov {
      assert_true(inc.explain("Reach", [Str("S"), Str("A")]) is None)
      assert_true(inc.explain("Reach", [Str("S"), Str("B")]) is None)
      assert_true(inc.explain("Reach", [Str("S"), Str("C")]) is None)
      match inc.explain("Reach", [Str("A"), Str("B")]) {
        Some(dag) =>
          v030_assert_no_edb_fact(dag, "Edge", [
            Json::string("S"),
            Json::string("A"),
          ])
        None => fail("internal cycle Reach(A, B) lost its proof")
      }
    }
  }
}

///|
fn v030_mixed_neg_prog(blocked_b : Bool) -> String {
  let buf = StringBuilder()
  buf.write_string(
    (
      #|rel Person(x: Str).
      #|rel Blocked(x: Str).
      #|rel Open(x: Str).
      #|rel OpenCount(n: Int).
      #|lat Cap(x: Str; c: Min<Int>).
      #|Person("a"). Person("b"). Person("c").
      #|Cap("a"; 10). Cap("b"; 20). Cap("c"; 30).
      #|Open(x) :- Person(x), not Blocked(x).
      #|OpenCount(n) :- let n = agg count() over Open(_).
      #|
    ),
  )
  if blocked_b {
    buf.write_string("Blocked(\"b\").\n")
  }
  buf.to_string()
}

///|
test "v0.3.0 prep: retract Blocked unlocks stratified not + aggregation" {
  for prov in [false, true] {
    let inc = v030_engine(v030_mixed_neg_prog(true), prov)
    assert_eq(inc.query("Open"), [[Str("a")], [Str("c")]])
    assert_eq(inc.query("OpenCount"), [[Int(2L)]])
    assert_true(inc.retract_key("Blocked", [Str("b")]))
    ignore(inc.run())
    let fresh = v030_engine(v030_mixed_neg_prog(false), prov)
    v030_assert_oracle(
      inc,
      fresh,
      [("Blocked", 1), ("Open", 1), ("OpenCount", 1), ("Cap", 1)],
      prov,
    )
    assert_eq(inc.query("Open"), [[Str("a")], [Str("b")], [Str("c")]])
    assert_eq(inc.query("OpenCount"), [[Int(3L)]])
    if prov {
      match inc.explain("Open", [Str("b")]) {
        Some(dag) => {
          let s = dag.stringify()
          assert_true(s.contains("\"reason\":\"absent_in_stratum\""))
          v030_assert_no_edb_fact(dag, "Blocked", [Json::string("b")])
        }
        None => fail("Open(b) missing proof after retracting Blocked(b)")
      }
    }
  }
}

///|
fn v030_sssp_prog(include_shortcut : Bool, include_backup : Bool) -> String {
  let buf = StringBuilder()
  buf.write_string(
    (
      #|rel Link(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; c: Min<Int>).
      #|Dist(u, v; w) :- Link(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Link(v, z, w).
      #|
    ),
  )
  if include_shortcut {
    buf.write_string("Link(\"s\", \"t\", 3).\n")
  }
  if include_backup {
    buf.write_string("Link(\"s\", \"a\", 5).\n")
    buf.write_string("Link(\"a\", \"t\", 5).\n")
  }
  buf.to_string()
}

///|
test "v0.3.0 prep: Min<Int> SSSP retract falls back to second-shortest then vanishes" {
  for prov in [false, true] {
    let inc = v030_engine(v030_sssp_prog(true, true), prov)
    assert_eq(
      inc.query("Dist").filter(fn(r) { r[0] == Str("s") && r[1] == Str("t") }),
      [[Str("s"), Str("t"), Int(3L)]],
    )
    assert_true(inc.retract("Link", [Str("s"), Str("t"), Int(3L)]))
    ignore(inc.run())
    let fresh_fb = v030_engine(v030_sssp_prog(false, true), prov)
    v030_assert_oracle(inc, fresh_fb, [("Link", 3), ("Dist", 2)], prov)
    assert_eq(
      inc.query("Dist").filter(fn(r) { r[0] == Str("s") && r[1] == Str("t") }),
      [[Str("s"), Str("t"), Int(10L)]],
    )
    if prov {
      match inc.explain("Dist", [Str("s"), Str("t")]) {
        Some(dag) => {
          let s = dag.stringify()
          assert_true(s.contains("\"10\""))
          v030_assert_no_edb_fact(dag, "Link", [
            Json::string("s"),
            Json::string("t"),
            Json::string("3"),
          ])
        }
        None => fail("Dist(s, t) missing proof after retracting shortest edge")
      }
    }

    assert_true(inc.retract("Link", [Str("a"), Str("t"), Int(5L)]))
    ignore(inc.run())
    let buf = StringBuilder()
    buf.write_string(
      (
        #|rel Link(u: Str, v: Str, w: Int).
        #|lat Dist(u: Str, v: Str; c: Min<Int>).
        #|Dist(u, v; w) :- Link(u, v, w).
        #|Dist(u, z; d + w) :- Dist(u, v; d), Link(v, z, w).
        #|Link("s", "a", 5).
        #|
      ),
    )
    let fresh_cut = v030_engine(buf.to_string(), prov)
    v030_assert_oracle(inc, fresh_cut, [("Link", 3), ("Dist", 2)], prov)
    assert_false(inc.query("Dist").contains([Str("s"), Str("t"), Int(10L)]))
    if prov {
      assert_true(inc.explain("Dist", [Str("s"), Str("t")]) is None)
      assert_true(fresh_cut.explain("Dist", [Str("s"), Str("t")]) is None)
    }
  }
}

///|
fn v030_interval_prog(include_shortcut : Bool) -> String {
  let buf = StringBuilder()
  buf.write_string(
    (
      #|rel Edge(u: Int, v: Int).
      #|lat Bound(v: Int; r: Interval).
      #|Bound(0; iv(0, 0)).
      #|Bound(v; iv_add(iv_meet(r, iv_le(48)), iv(1, 2))) :- Bound(u; r), Edge(u, v).
      #|Edge(0, 1). Edge(1, 0). Edge(1, 2).
      #|
    ),
  )
  if include_shortcut {
    buf.write_string("Edge(0, 2).\n")
  }
  buf.to_string()
}

///|
test "v0.3.0 prep: Interval widen+narrow retract matches a fresh Engine" {
  let thresholds : Array[Int64] = [0L, 16L, 64L]
  for prov in [false, true] {
    let inc = v030_engine(
      v030_interval_prog(true),
      prov,
      widen_delay=2,
      narrow_iterations=4,
      widen_thresholds=thresholds,
    )
    let st0 = inc.stats()
    assert_true(st0.widening_applied() > 0)
    assert_true(st0.narrowing_applied() > 0)
    assert_eq(
      inc.query("Bound"),
      [
        [Int(0L), Interval(lo=Some(0L), hi=Some(50L))],
        [Int(1L), Interval(lo=Some(1L), hi=Some(50L))],
        [Int(2L), Interval(lo=Some(1L), hi=Some(50L))],
      ],
    )
    assert_true(inc.retract("Edge", [Int(0L), Int(2L)]))
    ignore(inc.run())
    let st1 = inc.stats()
    assert_true(st1.widening_applied() > 0)
    assert_true(st1.narrowing_applied() > 0)
    let fresh = v030_engine(
      v030_interval_prog(false),
      prov,
      widen_delay=2,
      narrow_iterations=4,
      widen_thresholds=thresholds,
    )
    v030_assert_oracle(inc, fresh, [("Edge", 2), ("Bound", 1)], prov)
    assert_eq(
      inc.query("Bound").filter(fn(r) { r[0] == Int(2L) }),
      [[Int(2L), Interval(lo=Some(2L), hi=Some(50L))]],
    )
    if prov {
      match inc.explain("Bound", [Int(2L)]) {
        Some(dag) => {
          let s = dag.stringify()
          assert_true(s.contains("\"type\":\"Widened\""))
          assert_true(s.contains("\"type\":\"Narrowed\""))
          v030_assert_no_edb_fact(dag, "Edge", [
            Json::string("0"),
            Json::string("2"),
          ])
        }
        None => fail("Bound(2) missing proof after retracting Edge(0, 2)")
      }
    }
  }
}

///|
fn v030_setunion_prog(include_seed2 : Bool, include_edge24 : Bool) -> String {
  let buf = StringBuilder()
  buf.write_string(
    (
      #|rel Edge(u: Int, v: Int).
      #|rel Seed(n: Int, tag: Int).
      #|lat Tags(n: Int; s: SetUnion).
      #|Tags(n; set[t]) :- Seed(n, t).
      #|Tags(v; s) :- Tags(u; s), Edge(u, v).
      #|Seed(0, 1). Seed(3, 3).
      #|Edge(0, 1). Edge(1, 4). Edge(3, 4).
      #|
    ),
  )
  if include_seed2 {
    buf.write_string("Seed(2, 2).\n")
  }
  if include_edge24 {
    buf.write_string("Edge(2, 4).\n")
  }
  buf.to_string()
}

///|
fn v030_tags_at(
  eng : @latticelog.Engine,
  n : Int64,
) -> Array[@latticelog.Value] raise {
  for row in eng.query("Tags") {
    if row[0] == Int(n) {
      return match row[1] {
        Set(xs) => xs
        other => fail("Tags value is not a Set: \{other}")
      }
    }
  }
  []
}

///|
test "v0.3.0 prep: SetUnion fan-in retract shrinks union without losing survivors" {
  for prov in [false, true] {
    let inc = v030_engine(v030_setunion_prog(true, true), prov)
    assert_eq(v030_tags_at(inc, 4L), [Int(1L), Int(2L), Int(3L)])
    assert_true(inc.retract("Seed", [Int(2L), Int(2L)]))
    ignore(inc.run())
    let fresh_seed = v030_engine(v030_setunion_prog(false, true), prov)
    v030_assert_oracle(
      inc,
      fresh_seed,
      [("Edge", 2), ("Seed", 2), ("Tags", 1)],
      prov,
    )
    assert_eq(v030_tags_at(inc, 4L), [Int(1L), Int(3L)])
    if prov {
      match inc.explain("Tags", [Int(4L)]) {
        Some(dag) =>
          v030_assert_no_edb_fact(dag, "Seed", [
            Json::string("2"),
            Json::string("2"),
          ])
        None => fail("Tags(4) missing proof after retracting Seed(2, 2)")
      }
    }

    let inc_e = v030_engine(v030_setunion_prog(true, true), prov)
    assert_true(inc_e.retract_key("Edge", [Int(2L), Int(4L)]))
    ignore(inc_e.run())
    let fresh_e = v030_engine(v030_setunion_prog(true, false), prov)
    v030_assert_oracle(
      inc_e,
      fresh_e,
      [("Edge", 2), ("Seed", 2), ("Tags", 1)],
      prov,
    )
    assert_eq(v030_tags_at(inc_e, 4L), [Int(1L), Int(3L)])
    assert_eq(v030_tags_at(inc_e, 2L), [Int(2L)])
    if prov {
      match inc_e.explain("Tags", [Int(4L)]) {
        Some(dag) =>
          v030_assert_no_edb_fact(dag, "Edge", [
            Json::string("2"),
            Json::string("4"),
          ])
        None => fail("Tags(4) missing proof after retracting Edge(2, 4)")
      }
    }
  }
}

///|
fn v030_stable_prog() -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int).\n")
  buf.write_string("rel Reach(u: Int, v: Int).\n")
  buf.write_string("lat Tags(u: Int; s: SetUnion).\n")
  buf.write_string("rel ReachCount(n: Int).\n")
  for i = 0; i < 8; i = i + 1 {
    buf.write_string("Edge(\{i}, \{(i + 1) % 8}).\n")
  }
  buf.write_string("Edge(0, 3).\n")
  buf.write_string("Tags(0; set[1]).\n")
  buf.write_string("Reach(u, v) :- Edge(u, v).\n")
  buf.write_string("Reach(u, w) :- Reach(u, v), Edge(v, w).\n")
  buf.write_string("Tags(v; s) :- Tags(u; s), Edge(u, v).\n")
  buf.write_string("ReachCount(n) :- let n = agg count() over Reach(_, _).\n")
  buf.to_string()
}

///|
fn v030_batch_edges() -> Array[(Int64, Int64)] {
  [
    (0L, 2L),
    (0L, 4L),
    (1L, 3L),
    (1L, 5L),
    (2L, 4L),
    (2L, 6L),
    (3L, 5L),
    (3L, 7L),
    (4L, 6L),
    (5L, 7L),
  ]
}

///|
fn v030_run_stability(prov : Bool) -> Unit raise {
  let fresh = v030_engine(v030_stable_prog(), prov)
  let base_reach = fresh.query("Reach")
  let base_tags = fresh.query("Tags")
  let base_count = fresh.query("ReachCount")
  let base_facts = fresh.stats().total_facts()

  let eng = v030_engine(v030_stable_prog(), prov)
  let batch = v030_batch_edges()
  let mut round0_proof = -1
  let mut round0_index = -1
  let mut max_proof = 0
  let mut max_index = 0
  for round = 0; round < 50; round = round + 1 {
    for e in batch {
      assert_true(eng.add_fact("Edge", [Int(e.0), Int(e.1)]))
    }
    ignore(eng.run())
    for e in batch {
      assert_true(eng.retract("Edge", [Int(e.0), Int(e.1)]))
    }
    let st = eng.run()
    assert_eq(eng.query("Reach"), base_reach)
    assert_eq(eng.query("Tags"), base_tags)
    assert_eq(eng.query("ReachCount"), base_count)
    assert_eq(st.total_facts(), base_facts)
    if prov {
      assert_true(st.proof_nodes() > 0)
      v030_assert_explained(eng, "Reach", 2)
      v030_assert_explained(eng, "Tags", 1)
    } else {
      assert_eq(st.proof_nodes(), 0)
    }
    if st.proof_nodes() > max_proof {
      max_proof = st.proof_nodes()
    }
    if st.index_entries() > max_index {
      max_index = st.index_entries()
    }
    if round == 0 {
      round0_proof = st.proof_nodes()
      round0_index = st.index_entries()
    } else {
      assert_true(st.proof_nodes() <= round0_proof)
      assert_true(st.index_entries() <= round0_index)
    }
  }
  assert_true(max_proof <= round0_proof)
  assert_true(max_index <= round0_index)
  v030_assert_oracle(
    eng,
    fresh,
    [("Edge", 2), ("Reach", 2), ("Tags", 1), ("ReachCount", 1)],
    prov,
  )
}

///|
test "v0.3.0 prep: 50-round add/retract stability with provenance off" {
  v030_run_stability(false)
}

///|
test "v0.3.0 prep: 50-round add/retract stability with provenance on" {
  v030_run_stability(true)
}

///|
test "v0.3.0 prep (#96): 1000-round flat-memory soak with compact_values (S1 strings, S2b SetUnion, S3 Custom)" {
  let cfg = @latticelog.EngineConfig::new(
    max_arena_cells=25_000,
    max_string_bytes=64_000,
    enable_provenance=true,
  )
  let eng = @latticelog.Engine::new(config=cfg)
  eng.register_lattice(
    "LastBlob",
    @latticelog.LatticeOps::new(join=(a, b) => {
      match (a, b) {
        (Custom(tag=t1, ..), Custom(tag=t2, ..)) => if t2 >= t1 { b } else { a }
        _ => b
      }
    }),
  )
  eng.load_program(
    (
      #|rel S1(k: Str, v: Str).
      #|rel S1Out(k: Str, msg: Str).
      #|lat S2(k: Int; s: SetUnion).
      #|lat S3(k: Int; b: LastBlob).
      #|S1Out(k, str_concat(v, "!")) :- S1(k, v).
    ),
  )
  let mut baseline_cells = 0
  let mut baseline_bytes = 0
  for r = 0; r < 1000; r = r + 1 {
    let k = "k_\{r}"
    let v = "payload_string_round_\{r}_0123456789abcdef"
    assert_true(eng.add_fact("S1", [Str(k), Str(v)]))
    assert_true(
      eng.add_fact("S2", [
        Int(1L),
        Set([Str("tag_\{r}"), Int(r.to_int64())]),
      ]),
    )
    assert_true(
      eng.add_fact("S3", [
        Int(1L),
        Custom(tag=r, payload=Bytes::make(48, (r % 251).to_byte())),
      ]),
    )
    ignore(eng.run())
    assert_eq(eng.query("S1Out"), [[Str(k), Str("\{v}!")]])
    assert_true(eng.retract("S1", [Str(k), Str(v)]))
    assert_true(eng.retract_key("S2", [Int(1L)]))
    assert_true(eng.retract_key("S3", [Int(1L)]))
    ignore(eng.run())
    if r % 20 == 19 {
      eng.compact_values()
      let st = eng.stats()
      if r == 19 {
        baseline_cells = st.arena_cells()
        baseline_bytes = st.string_bytes()
      } else {
        assert_eq(st.arena_cells(), baseline_cells)
        assert_eq(st.string_bytes(), baseline_bytes)
      }
    }
  }
  assert_eq(eng.query("S1Out").length(), 0)
  assert_eq(eng.query("S2").length(), 0)
  assert_eq(eng.query("S3").length(), 0)
}

///|
test "v0.3.0 prep (#96): public max_join_steps, join_steps telemetry, resource_limit_i64 & fork-safe compact_values" {
  let cfg = @latticelog.EngineConfig::new(enable_provenance=true).with_max_join_steps(
    200L,
  )
  assert_eq(cfg.max_join_steps(), 200L)
  let eng = @latticelog.Engine::new(config=cfg)
  eng.load_program(
    (
      #|rel A(x: Int).
      #|rel B(y: Int).
      #|rel Hit(x: Int, y: Int).
      #|Hit(x, y) :- A(x), B(y), x + y == -999.
    ),
  )
  for i = 0; i < 30; i = i + 1 {
    ignore(eng.add_fact("A", [Int(i.to_int64())]))
    ignore(eng.add_fact("B", [Int(i.to_int64())]))
  }
  let tripped = try {
    ignore(eng.run())
    false
  } catch {
    err => {
      assert_eq(err.kind(), ResourceLimitExceeded)
      assert_eq(err.code(), "E017")
      true
    }
  }
  assert_true(tripped)
  assert_true(eng.is_aborted())
  assert_true(eng.stats().join_steps() > 200L)
  eng.clear_derived()
  assert_false(eng.is_aborted())

  let e64 = @latticelog.DatalogError::resource_limit_i64(
    "max_join_steps", 123_456_789_012L,
  )
  assert_eq(e64.code(), "E017")
  assert_true(e64.message().contains("123456789012"))

  // Fork + escaped RowView + compact_values public contract
  let live = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  live.load_program(
    (
      #|rel Msg(k: Str, s: Str).
      #|rel Tagged(k: Str, out: Str).
      #|Tagged(k, str_concat(s, "_v1")) :- Msg(k, s), s != "skip_me".
    ),
  )
  for i = 0; i < 30; i = i + 1 {
    ignore(live.add_fact("Msg", [Str("tmp_\{i}"), Str("dead_str_\{i}")]))
  }
  ignore(live.add_fact("Msg", [Str("ok"), Str("hello")]))
  ignore(live.run())
  for i = 0; i < 30; i = i + 1 {
    ignore(live.retract("Msg", [Str("tmp_\{i}"), Str("dead_str_\{i}")]))
  }
  ignore(live.run())
  let before_exp = live.explain("Tagged", [Str("ok"), Str("hello_v1")])
  let forked = live.fork()
  let saved : Array[@latticelog.RowView] = []
  live.query_rows("Tagged", rv => saved.push(rv))
  let before_bytes = live.stats().string_bytes()
  live.compact_values()
  assert_true(live.stats().string_bytes() < before_bytes)
  assert_eq(live.explain("Tagged", [Str("ok"), Str("hello_v1")]), before_exp)
  assert_eq(saved[0].get_str(1), "hello_v1")
  assert_eq(forked.explain("Tagged", [Str("ok"), Str("hello_v1")]), before_exp)
  assert_true(forked.add_fact("Msg", [Str("ok2"), Str("world")]))
  ignore(forked.run())
  assert_true(forked.query("Tagged").contains([Str("ok2"), Str("world_v1")]))
  assert_false(live.query("Tagged").contains([Str("ok2"), Str("world_v1")]))
}

///|
test "issue97 public API: O(1) point lookups, atomic add_facts, needs_run, RowView & empty-name E004" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )

  // C1: empty-name E004 parity with validate_program_with
  let bad_lat : Result[Unit, @latticelog.DatalogError] = try
    Ok(eng.register_lattice("", @latticelog.LatticeOps::new(join=(a, _b) => a)))
  catch {
    e => Err(e)
  }
  assert_eq(bad_lat.unwrap_err().code(), "E004")

  let bad_fn : Result[Unit, @latticelog.DatalogError] = try
    Ok(eng.register_fn("", 1, _args => Int(0L)))
  catch {
    e => Err(e)
  }
  assert_eq(bad_fn.unwrap_err().code(), "E004")

  eng.register_lattice(
    "KeepFirst",
    @latticelog.LatticeOps::new(join=(a, _b) => a),
  )
  assert_false(eng.needs_run())

  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str).
      #|rel Reach(u: Str, v: Str).
      #|lat Tags(k: Str; s: SetUnion).
      #|lat Win(k: Str; r: Interval).
      #|lat Blob(k: Str; b: KeepFirst).
      #|Reach(u, v) :- Edge(u, v).
      #|Reach(u, w) :- Reach(u, v), Edge(v, w).
      #|Win(k; iv_add(iv_meet(r, iv_le(5)), iv(1, 1))) :- Win(k; r).
    ),
  )
  assert_true(eng.needs_run())

  // Atomic batch add_facts + rollback on bad row
  let added = eng.add_facts("Edge", [
    [Str("a"), Str("b")],
    [Str("b"), Str("c")],
    [Str("a"), Str("b")],
  ])
  assert_eq(added, 2)
  assert_eq(eng.count_rows("Edge"), 2)

  let cells_before = eng.stats().arena_cells()
  let bad_batch : Result[Int32, @latticelog.DatalogError] = try
    Ok(
      eng.add_facts("Edge", [
        [Str("c"), Str("d")],
        [Str("bad_type"), Int(1L)],
      ]),
    )
  catch {
    e => Err(e)
  }
  assert_eq(bad_batch.unwrap_err().code(), "E004")
  assert_eq(eng.count_rows("Edge"), 2)
  assert_eq(eng.stats().arena_cells(), cells_before)
  assert_false(eng.is_aborted())

  ignore(eng.add_fact("Tags", [Str("k1"), Set([Str("y"), Str("x")])]))
  ignore(eng.add_fact("Blob", [Str("b1"), Custom(tag=42, payload=b"\xAB\xCD")]))
  ignore(eng.run())
  assert_false(eng.needs_run())
  assert_eq(eng.count_rows("Reach"), 3)

  // Zero-alloc point lookup verification via public Engine::stats()
  let st0 = eng.stats()
  assert_true(eng.contains_key("Reach", [Str("a"), Str("c")]))
  assert_false(eng.contains_key("Reach", [Str("never_seen_u"), Str("never_seen_v")]))
  assert_eq(
    eng.query_key("Tags", [Str("k1")]),
    Some([Str("k1"), Set([Str("x"), Str("y")])]),
  )
  assert_eq(eng.query_key("Tags", [Str("never_seen_tag_key")]), None)
  assert_true(eng.query_key_row("Reach", [Str("never_seen_1"), Str("never_seen_2")]) is None)
  let st1 = eng.stats()
  assert_eq(st1.arena_cells(), st0.arena_cells())
  assert_eq(st1.string_bytes(), st0.string_bytes())

  // C3: widenable recursive Interval staged visibility + needs_run()
  assert_true(eng.add_fact("Win", [Str("w1"), Interval(lo=Some(0L), hi=Some(0L))]))
  assert_false(eng.contains_key("Win", [Str("w1")]))
  assert_true(eng.needs_run())
  ignore(eng.run())
  assert_false(eng.needs_run())
  let rv_win = eng.query_key_row("Win", [Str("w1")]).unwrap()
  assert_eq(rv_win.col_name(0), Some("k"))
  assert_eq(rv_win.col_name(1), Some("r"))
  assert_eq(rv_win.col_name(2), None)
  assert_eq(rv_win.col_names(), ["k", "r"])
  assert_true(rv_win.get_interval(1) is Some(_))

  let rv_tags = eng.query_key_row("Tags", [Str("k1")]).unwrap()
  assert_eq(rv_tags.get_set(1), [Str("x"), Str("y")])
  assert_eq(rv_tags.to_values(), [Str("k1"), Set([Str("x"), Str("y")])])

  let rv_blob = eng.query_key_row("Blob", [Str("b1")]).unwrap()
  assert_eq(rv_blob.get_custom(1), (42, b"\xAB\xCD"))
}

