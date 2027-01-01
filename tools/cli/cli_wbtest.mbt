///|
/// Whitebox tests for `wehhew/latticelog_cli` arg parsing, ingestion, formatters,
/// SARIF 2.1.0, declarative test runner, and persistent `serve-jsonl` handle pool.

///|
test "parse_cli_args covers all subcommands and rejects invalid flags" {
  assert_true(parse_cli_args(["latticelog"]) is ShowHelp)
  assert_true(parse_cli_args(["latticelog", "--version"]) is ShowVersion)
  assert_true(parse_cli_args(["latticelog", "serve-jsonl"]) is CmdServeJsonl)
  assert_true(
    parse_cli_args(["latticelog", "serve-jsonl", "--extra"]) is CmdError(_),
  )
  match parse_cli_args(["latticelog", "check", "prog.dl", "--format", "json"]) {
    CmdCheck(c) => {
      assert_eq(c.file, "prog.dl")
      assert_eq(c.format, "json")
    }
    _ => fail("expected CmdCheck")
  }
  assert_true(
    parse_cli_args(["latticelog", "check", "prog.dl", "--format", "xml"])
    is CmdError(_),
  )
  match
    parse_cli_args([
      "latticelog", "eval", "a.dl", "--facts", "f.json", "--query", "R1", "--query",
      "R2", "--format", "sarif",
    ]) {
    CmdEval(e) => {
      assert_eq(e.file, "a.dl")
      assert_eq(e.facts_file, Some("f.json"))
      assert_eq(e.queries, ["R1", "R2"])
      assert_eq(e.format, "sarif")
    }
    _ => fail("expected CmdEval")
  }
  assert_true(
    parse_cli_args(["latticelog", "eval", "a.dl", "--shred", "s.json"])
    is CmdError(_),
  )
  assert_true(
    parse_cli_args(["latticelog", "gen", "a.dl", "--lang", "ts", "--check"])
    is CmdError(_),
  )
  match
    parse_cli_args([
      "latticelog", "gen", "a.dl", "--lang", "ts", "--out", "out.ts", "--check",
    ]) {
    CmdGen(g) => {
      assert_eq(g.file, "a.dl")
      assert_eq(g.lang, "ts")
      assert_eq(g.out_file, Some("out.ts"))
      assert_true(g.check)
    }
    _ => fail("expected CmdGen")
  }
  match
    parse_cli_args([
      "latticelog", "explain", "a.dl", "--rel", "Reach", "--key", "[\"a\",\"b\"]",
      "--format", "mermaid",
    ]) {
    CmdExplain(ex) => {
      assert_eq(ex.rel, "Reach")
      assert_eq(ex.format, "mermaid")
    }
    _ => fail("expected CmdExplain")
  }
}

///|
test "ingest_facts_into_engine supports JSON map, JSONL, and ShredSpec v1" {
  let dsl =
    #|rel Edge(src: Str, dst: Str).
    #|rel Reach(src: Str, dst: Str).
    #|Reach(x, y) :- Edge(x, y).
    #|Reach(x, z) :- Reach(x, y), Edge(y, z).
  let eng = @latticelog.Engine::new()
  eng.load_program(dsl)
  let def = @latticelog.EngineConfig::default()

  // JSONL stream
  let n1 = ingest_facts_into_engine(
    eng,
    "{\"rel\":\"Edge\",\"row\":[\"a\",\"b\"]}\n{\"rel\":\"Edge\",\"row\":{\"src\":\"b\",\"dst\":\"c\"}}\n",
    None,
    def.max_arena_cells(),
  )
  assert_eq(n1, 2)
  ignore(eng.run())
  assert_eq(eng.count_rows("Reach"), 3)

  // ShredSpec v1
  let eng2 = @latticelog.Engine::new()
  eng2.load_program(dsl)
  let spec =
    #|{"rules":[{"path":[{"op":"field","name":"edges"},{"op":"eachElem"}],"rel":"Edge","cols":[{"op":"field","name":"from"},{"op":"field","name":"to"}]}]}
  let doc =
    #|{"edges":[{"from":"x","to":"y"},{"from":"y","to":"z"}]}
  let n2 = ingest_facts_into_engine(eng2, doc, Some(spec), def.max_arena_cells())
  assert_eq(n2, 2)
  ignore(eng2.run())
  assert_eq(eng2.count_rows("Reach"), 3)
}

///|
test "formatters: table, Mermaid, DAG-safe tree, and OASIS SARIF 2.1.0" {
  let dsl =
    #|rel Edge(src: Str, dst: Str).
    #|rel Reach(src: Str, dst: Str).
    #|@rule("r_base") Reach(x, y) :- Edge(x, y).
    #|@rule("r_step") Reach(x, z) :- Reach(x, y), Edge(y, z).
    #|Edge("a", "b").
    #|Edge("b", "c").
  let cfg = @latticelog.EngineConfig::new(enable_provenance=true)
  let eng = @latticelog.Engine::new(config=cfg)
  eng.load_program(dsl)
  ignore(eng.run())

  let proof = eng.explain("Reach", [Str("a"), Str("c")]).unwrap()
  let mermaid = format_proof_mermaid("Reach", proof)
  assert_true(mermaid.contains("flowchart TD"))
  assert_true(mermaid.contains("r_step"))
  assert_true(mermaid.contains("-->"))

  let tree = format_proof_tree("Reach", proof)
  assert_true(tree.contains("r_step"))
  assert_true(tree.contains("EDB Edge"))

  let rows_j = eng.query_json("Reach")
  let rows = match rows_j {
    Array(a) => a
    _ => []
  }
  let tbl = format_relation_table("Reach", ["src", "dst"], rows)
  assert_true(tbl.contains("== Reach (3 row(s)) =="))
  assert_true(tbl.contains("src | dst"))

  let sarif = format_sarif_210("examples/graph.dl", [("Reach", rows)])
  let sarif_str = sarif.stringify()
  assert_true(sarif_str.contains("\"version\":\"2.1.0\""))
  assert_true(sarif_str.contains("\"ruleId\":\"Reach\""))
  assert_true(sarif_str.contains("examples/graph.dl"))
}

///|
test "evaluate_test_case verifies expect_rows, expect_absent, expect_explain, and expect_error" {
  let dsl =
    #|rel Edge(src: Str, dst: Str).
    #|rel Reach(src: Str, dst: Str).
    #|@rule("step") Reach(x, y) :- Edge(x, y).
    #|@rule("trans") Reach(x, z) :- Reach(x, y), Edge(y, z).
  let ok_case_j = parse_json_strict(
    (
      #|{
      #|  "provenance": true,
      #|  "facts": { "Edge": [["a", "b"], ["b", "c"]] },
      #|  "expect_rows": { "Reach": [{"src":"a","dst":"b"},{"src":"a","dst":"c"},{"src":"b","dst":"c"}] },
      #|  "expect_absent": [{"rel": "Reach", "key": ["c", "a"]}],
      #|  "expect_explain": [{"rel": "Reach", "key": ["a", "c"], "min_nodes": 3, "contains_rule": "trans"}]
      #|}
    ),
  )
  guard ok_case_j is Object(ok_m) else { fail("expected object") }
  let res_ok = evaluate_test_case("reach-ok", dsl, ok_m, None, None)
  assert_true(res_ok.passed)

  // Negative test: expecting wrong absent key fails
  let bad_abs_j = parse_json_strict(
    (
      #|{
      #|  "facts": { "Edge": [["a", "b"]] },
      #|  "expect_absent": [{"rel": "Reach", "key": ["a", "b"]}]
      #|}
    ),
  )
  guard bad_abs_j is Object(bad_m) else { fail("expected object") }
  let res_bad = evaluate_test_case("bad-absent", dsl, bad_m, None, None)
  assert_false(res_bad.passed)

  // Expected error code verification
  let err_case_j = parse_json_strict("{\"expect_error\":\"E006\"}")
  guard err_case_j is Object(err_m) else { fail("expected object") }
  let e006_dsl = "lat B(x: Int; v: Max<Int>). B(x; v) :- B(x; v), v == 1."
  let res_err = evaluate_test_case("e006", e006_dsl, err_m, None, None)
  assert_true(res_err.passed)
}

///|
test "serve-jsonl CliHandlePool lifecycle, fork isolation, structured error, and shutdown" {
  let pool = CliHandlePool::new()
  let call = fn(raw : String) -> (Map[String, Json], Bool) {
    let j = @json.parse(raw, preserve_number_repr=true) catch { _ => Json::null() }
    let (resp, stop) = pool.handle_rpc(j)
    match resp {
      Object(m) => (m, stop)
      _ => (Map([]), stop)
    }
  }
  let (r1, stop1) = call(
    "{\"id\":1,\"method\":\"create\",\"params\":{\"config\":{\"enable_provenance\":true}}}",
  )
  assert_false(stop1)
  assert_eq(r1.get("ok"), Some(Json::boolean(true)))

  let (r2, _) = call(
    "{\"id\":2,\"method\":\"load_program\",\"params\":{\"handle\":1,\"program\":\"rel E(a: Str, b: Str). rel R(a: Str, b: Str). R(x,y) :- E(x,y). R(x,z) :- R(x,y), E(y,z).\"}}",
  )
  assert_eq(r2.get("ok"), Some(Json::boolean(true)))

  let (r3, _) = call(
    "{\"id\":3,\"method\":\"add_facts\",\"params\":{\"handle\":1,\"rel\":\"E\",\"rows\":[[\"a\",\"b\"]]}}",
  )
  assert_eq(r3.get("ok"), Some(Json::boolean(true)))

  // Fork handle 1 -> handle 2
  let (r4, _) = call("{\"id\":4,\"method\":\"fork\",\"params\":{\"handle\":1}}")
  assert_eq(r4.get("ok"), Some(Json::boolean(true)))

  let (r5, _) = call(
    "{\"id\":5,\"method\":\"add_fact\",\"params\":{\"handle\":2,\"rel\":\"E\",\"row\":[\"b\",\"c\"]}}",
  )
  assert_eq(r5.get("ok"), Some(Json::boolean(true)))

  let _ = call("{\"id\":6,\"method\":\"run\",\"params\":{\"handle\":1}}")
  let _ = call("{\"id\":7,\"method\":\"run\",\"params\":{\"handle\":2}}")

  let (r8, _) = call(
    "{\"id\":8,\"method\":\"count_rows\",\"params\":{\"handle\":1,\"rel\":\"R\"}}",
  )
  let (r9, _) = call(
    "{\"id\":9,\"method\":\"count_rows\",\"params\":{\"handle\":2,\"rel\":\"R\"}}",
  )
  assert_true(Json::object(r8).stringify().contains("\"count\":1"))
  assert_true(Json::object(r9).stringify().contains("\"count\":3"))

  // Structured DatalogError framing on unknown relation
  let (r_err, _) = call(
    "{\"id\":10,\"method\":\"query\",\"params\":{\"handle\":1,\"rel\":\"Missing\"}}",
  )
  assert_eq(r_err.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_err).stringify().contains("\"code\":\"E005\""))

  // Unknown method without handle must return E_METHOD_NOT_FOUND (not E015)
  let (r_unk, _) = call("{\"id\":10.5,\"method\":\"nonexistent_rpc\"}")
  assert_eq(r_unk.get("ok"), Some(Json::boolean(false)))
  assert_true(
    Json::object(r_unk).stringify().contains("\"code\":\"E_METHOD_NOT_FOUND\""),
  )

  // Shutdown flag
  let (r_end, stop_end) = call("{\"id\":11,\"method\":\"shutdown\"}")
  assert_eq(r_end.get("ok"), Some(Json::boolean(true)))
  assert_true(stop_end)
}
