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

///|
test "SARIF URI normalization, strict line extraction, and Mermaid escaping" {
  // Windows drive + dot-segments + spaces + percent -> RFC 3986 relative URI with uppercase hex
  assert_eq(
    encode_sarif_uri_opt("C:\\repo\\a/../src/my file%20#1.dl"),
    Some("repo/src/my%20file%2520%231.dl"),
  )
  // Leading parent segments and empty/root paths collapse safely
  assert_eq(encode_sarif_uri_opt("../../../etc/passwd"), Some("etc/passwd"))
  assert_eq(encode_sarif_uri_opt("   /./..   "), None)
  assert_eq(encode_sarif_uri_opt("C:\\"), None)

  // Empty/dot-only row file falls back to program fallback URI; non-integer lines are ignored
  let rows = [
    parse_json_strict(
      "{\"file\":\"   \",\"line\":3.5,\"msg\":\"bad line and blank file\"}",
    ),
    parse_json_strict(
      "{\"file\":\"./sub/../src/a b.ts\",\"line\":42,\"msg\":\"ok\"}",
    ),
  ]
  let sarif = format_sarif_210("fallback/prog.dl", [("Finding", rows)])
  let sarif_str = sarif.stringify()
  assert_true(sarif_str.contains("\"uri\":\"fallback/prog.dl\""))
  assert_true(sarif_str.contains("\"uri\":\"src/a%20b.ts\""))
  assert_true(sarif_str.contains("\"startLine\":42"))
  assert_false(sarif_str.contains("\"startLine\":3"))

  // Mermaid escaping neutralizes brackets, HTML/entities, backticks, quotes, and newlines
  let esc = escape_mermaid_label("a&b#c\"d<e>f[g]`h`\ni\rj")
  assert_false(esc.contains("["))
  assert_false(esc.contains("]"))
  assert_false(esc.contains("\""))
  assert_false(esc.contains("<"))
  assert_false(esc.contains(">"))
  assert_false(esc.contains("`"))
  assert_false(esc.contains("\n"))
  assert_false(esc.contains("\r"))
  assert_true(esc.contains("&amp;"))
  assert_true(esc.contains("&#35;"))
  assert_true(esc.contains("&#91;"))
  assert_true(esc.contains("&#93;"))
  assert_true(esc.contains("&#96;"))
}

///|
test "evaluate_test_case rejects malformed fields and normalizes numeric JSON representations" {
  let dsl =
    #|rel Edge(src: Str, dst: Str).
    #|rel Reach(src: Str, dst: Str).
    #|rel Score(k: Str, v: Float).
    #|Reach(x, y) :- Edge(x, y).
  // Malformed field types must FAIL, never silently pass
  let bad_specs = [
    "{\"expect_rows\": [1, 2]}",
    "{\"expect_absent\": {\"rel\": \"Reach\", \"key\": [\"a\", \"b\"]}}",
    "{\"expect_explain\": \"Reach\"}",
    "{\"expect_error\": 123}",
    "{\"facts\": [[\"a\", \"b\"]]}",
    "{\"provenance\": \"yes\"}",
    "{\"int_encoding\": 42}",
    "{\"shred_data\": {\"a\": 1}}",
    "{\"shred_spec\": {\"rules\": []}}",
    "{\"facts\": {\"Edge\": [[\"a\", \"b\"]]}, \"expect_explain\": [{\"rel\": \"Reach\", \"key\": [\"a\", \"b\"], \"min_nodes\": \"three\"}]}",
    "{\"facts\": {\"Edge\": [[\"a\", \"b\"]]}, \"expect_explain\": [{\"rel\": \"Reach\", \"key\": [\"a\", \"b\"], \"contains_rule\": 99}]}",
  ]
  for i = 0; i < bad_specs.length(); i = i + 1 {
    let j = parse_json_strict(bad_specs[i])
    guard j is Object(m) else { fail("expected object") }
    let out = evaluate_test_case("bad_\{i}", dsl, m, None, None)
    assert_false(out.passed)
  }

  // shred_file without facts_file must fail
  let empty_m : Map[String, Json] = Map([])
  let no_facts = evaluate_test_case("shred-only", dsl, empty_m, None, Some("{}"))
  assert_false(no_facts.passed)

  // Float / number representation normalization: 1 vs 1.0 and 1.50 vs 1.5
  let num_j = parse_json_strict(
    (
      #|{
      #|  "facts": { "Score": [["a", 1.0], ["b", 1.5]] },
      #|  "expect_rows": { "Score": [{"k": "a", "v": 1}, {"k": "b", "v": 1.50}] }
      #|}
    ),
  )
  guard num_j is Object(num_m) else { fail("expected object") }
  let res_num = evaluate_test_case("float-canon", dsl, num_m, None, None)
  assert_true(res_num.passed)

  // Windows drive-relative paths must not be prefixed with base_dir
  assert_true(is_abs_path("C:foo.dl"))
  assert_eq(join_rel_path("suites", "C:foo.dl"), "C:foo.dl")

  // Multi-line JSONL rejects unknown extra keys (consistent with single-line JSONL)
  let eng = @latticelog.Engine::new()
  eng.load_program(dsl)
  let def = @latticelog.EngineConfig::default()
  let bad_jsonl : Result[Int32, @latticelog.DatalogError] = try {
    Ok(
      ingest_facts_into_engine(
        eng,
        "{\"rel\":\"Edge\",\"row\":[\"a\",\"b\"]}\n{\"rel\":\"Edge\",\"row\":[\"b\",\"c\"],\"extra\":1}\n",
        None,
        def.max_arena_cells(),
      ),
    )
  } catch {
    e => Err(e)
  }
  assert_true(bad_jsonl is Err(_))
}

///|
test "serve-jsonl enforces strict config keys, typed params, object rows, and aborted guard" {
  let pool = CliHandlePool::new()
  let call = fn(raw : String) -> Map[String, Json] {
    let j = @json.parse(raw, preserve_number_repr=true) catch { _ => Json::null() }
    let (resp, _) = pool.handle_rpc(j)
    match resp {
      Object(m) => m
      _ => Map([])
    }
  }

  // Unknown config key typo must fail with E013
  let r_typo = call(
    "{\"id\":1,\"method\":\"create\",\"params\":{\"config\":{\"enable_prov\":true}}}",
  )
  assert_eq(r_typo.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_typo).stringify().contains("\"code\":\"E013\""))

  // Create engine with tiny max_iterations so we can force EngineAborted (E018)
  let r_c = call(
    "{\"id\":2,\"method\":\"create\",\"params\":{\"config\":{\"max_iterations\":1}}}",
  )
  assert_eq(r_c.get("ok"), Some(Json::boolean(true)))
  let _ = call(
    "{\"id\":3,\"method\":\"load_program\",\"params\":{\"handle\":1,\"program\":\"rel N(x: Int). N(0). N(x + 1) :- N(x).\"}}",
  )

  // Non-boolean strict_keys and non-string int_encoding / prefix must fail with E013
  let r_bad_sk = call(
    "{\"id\":4,\"method\":\"load_json_rows\",\"params\":{\"handle\":1,\"rel\":\"N\",\"rows\":[{\"x\":1}],\"strict_keys\":\"true\"}}",
  )
  assert_eq(r_bad_sk.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_bad_sk).stringify().contains("\"code\":\"E013\""))

  // Non-object row in load_json_rows must fail with E013
  let r_bad_row = call(
    "{\"id\":5,\"method\":\"load_json_rows\",\"params\":{\"handle\":1,\"rel\":\"N\",\"rows\":[[1]]}}",
  )
  assert_eq(r_bad_row.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_bad_row).stringify().contains("\"code\":\"E013\""))

  let r_bad_enc = call(
    "{\"id\":6,\"method\":\"query\",\"params\":{\"handle\":1,\"rel\":\"N\",\"int_encoding\":123}}",
  )
  assert_eq(r_bad_enc.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_bad_enc).stringify().contains("\"code\":\"E013\""))

  // Trigger E017 -> aborted state, then verify subsequent ops return E018 even for unknown rel
  let r_run = call("{\"id\":7,\"method\":\"run\",\"params\":{\"handle\":1}}")
  assert_eq(r_run.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_run).stringify().contains("\"code\":\"E017\""))

  let r_aborted = call(
    "{\"id\":8,\"method\":\"query\",\"params\":{\"handle\":1,\"rel\":\"NoSuchRel\"}}",
  )
  assert_eq(r_aborted.get("ok"), Some(Json::boolean(false)))
  assert_true(Json::object(r_aborted).stringify().contains("\"code\":\"E018\""))

  // reset() still succeeds on an aborted engine
  let r_reset = call("{\"id\":9,\"method\":\"reset\",\"params\":{\"handle\":1}}")
  assert_eq(r_reset.get("ok"), Some(Json::boolean(true)))
}
