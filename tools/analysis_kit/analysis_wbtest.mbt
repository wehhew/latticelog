///|
fn assert_validate_clean(
  summary : @latticelog.PlanSummary,
  program : String,
) -> Unit raise {
  let direct = @latticelog.validate_program(program)
  assert_eq(summary, direct)
  assert_true(summary.rule_count >= 1)
  assert_true(summary.strata.length() >= 1)
}

///|
fn values_to_json_array(vals : Array[@latticelog.Value]) -> Json {
  let items : Array[Json] = []
  for v in vals {
    match v {
      Str(s) => items.push(Json::string(s))
      Int(i) => items.push(Json::number(i.to_double()))
      _ => items.push(Json::string(v.to_string()))
    }
  }
  Json::array(items)
}

///|
fn assert_proof_dag(
  eng : @latticelog.Engine,
  rel : String,
  key : Array[@latticelog.Value],
) -> Unit raise {
  match eng.explain(rel, key) {
    Some(dag) => {
      let text = dag.stringify()
      assert_true(text.contains("\"nodes\""))
      assert_true(text.length() > 32)
      match dag {
        Object(m) =>
          match m.get("nodes") {
            Some(Object(nodes)) => assert_true(nodes.length() > 0)
            Some(Array(nodes)) => assert_true(nodes.length() > 0)
            _ => fail("explain() DAG missing nodes for \{rel}")
          }
        _ => fail("explain() DAG is not a JSON object for \{rel}")
      }
      match eng.explain_json(rel, values_to_json_array(key)) {
        Some(via_json) =>
          assert_true(via_json.stringify().contains("\"nodes\""))
        None => fail("explain_json() returned None for \{rel}")
      }
    }
    None => fail("explain() returned None for \{rel}")
  }
}

///|
fn query_has(
  eng : @latticelog.Engine,
  rel : String,
  row : Array[@latticelog.Value],
) -> Bool raise {
  eng.query(rel).contains(row)
}

///|
test "all four templates pass validate_program with 0 errors" {
  assert_validate_clean(validate_taint_analysis(), taint_analysis_program())
  assert_validate_clean(validate_const_prop(), const_prop_program())
  assert_validate_clean(validate_interval_bounds(), interval_bounds_program())
  assert_validate_clean(
    validate_resource_lifecycle(),
    resource_lifecycle_program(),
  )
}

///|
test "taint: unsanitized Assign/CallArg flow raises TaintAlert with explain_json DAG" {
  // Explicit JSON IR ingestion through load_json_str_rows.
  let eng = @latticelog.Engine::new(config=provenance_config())
  eng.load_program(taint_analysis_program())
  ignore(
    eng.load_json_str_rows(
      "Source",
      "[{\"var\":\"user\",\"label\":\"untrusted\"}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "Assign",
      "[{\"dst\":\"tmp\",\"src\":\"user\"}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "CallArg",
      "[{\"callee_param\":\"cmd\",\"arg\":\"tmp\"}]",
      strict_keys=true,
    ),
  )
  ignore(eng.load_json_str_rows("Sanitized", "[]", strict_keys=true))
  ignore(
    eng.load_json_str_rows(
      "Sink",
      "[{\"sink\":\"exec\",\"var\":\"cmd\"}]",
      strict_keys=true,
    ),
  )
  ignore(eng.run())
  assert_true(query_has(eng, "TaintAlert", [Str("exec"), Str("cmd")]))
  assert_proof_dag(eng, "TaintAlert", [Str("exec"), Str("cmd")])

  // Same fixture through the provenance runner.
  let facts =
    #|{
    #|  "Source": [{"var":"user","label":"untrusted"}],
    #|  "Assign": [{"dst":"tmp","src":"user"}],
    #|  "CallArg": [{"callee_param":"cmd","arg":"tmp"}],
    #|  "Sink": [{"sink":"exec","var":"cmd"}]
    #|}
  let ran = run_taint_analysis(facts)
  assert_eq(ran.query("TaintAlert"), [[Str("exec"), Str("cmd")]])
}

///|
test "taint: sanitized flow produces 0 false TaintAlert rows" {
  let facts =
    #|{
    #|  "Source": [{"var":"user","label":"untrusted"}],
    #|  "Assign": [{"dst":"clean","src":"user"},{"dst":"out","src":"clean"}],
    #|  "Sanitized": [{"var":"clean"}],
    #|  "Sink": [{"sink":"exec","var":"out"},{"sink":"exec","var":"clean"}]
    #|}
  let eng = run_taint_analysis(facts)
  assert_eq(eng.query("TaintAlert"), [])
}

///|
test "const_prop: conflicting branch defs join to Top and raise ConstConflict" {
  let eng = @latticelog.Engine::new(config=provenance_config())
  eng.load_program(const_prop_program())
  ignore(
    eng.load_json_str_rows(
      "ConstDef",
      "[{\"var\":\"x\",\"k\":1},{\"var\":\"x\",\"k\":2}]",
      strict_keys=true,
    ),
  )
  ignore(eng.load_json_str_rows("Copy", "[]", strict_keys=true))
  ignore(eng.load_json_str_rows("Add", "[]", strict_keys=true))
  ignore(eng.run())
  assert_eq(eng.query("Val"), [[Str("x"), Top]])
  assert_eq(eng.query("ConstConflict"), [[Str("x")]])
  assert_eq(eng.query("Folded"), [])
  assert_proof_dag(eng, "ConstConflict", [Str("x")])
}

///|
test "const_prop: non-conflicting ConstDef/Copy/Add produce 0 ConstConflict" {
  let facts =
    #|{
    #|  "ConstDef": [{"var":"x","k":10},{"var":"y","k":20}],
    #|  "Copy": [{"dst":"z","src":"sum"}],
    #|  "Add": [{"dst":"sum","lhs":"x","rhs":"y"}]
    #|}
  let eng = run_const_prop(facts)
  assert_eq(eng.query("ConstConflict"), [])
  let folded = eng.query("Folded")
  assert_true(folded.contains([Str("x"), Int(10L)]))
  assert_true(folded.contains([Str("y"), Int(20L)]))
  assert_true(folded.contains([Str("sum"), Int(30L)]))
  assert_true(folded.contains([Str("z"), Int(30L)]))
}

///|
test "interval: undersized ArrayLen raises OutOfBoundsAlert with proof DAG" {
  let facts =
    #|{
    #|  "LoopInit": [{"var":"i","start":0}],
    #|  "LoopBound": [{"var":"i","limit":99}],
    #|  "LoopStep": [{"var":"i","delta":1}],
    #|  "ArrayLen": [{"site":"buf","max_idx":50}],
    #|  "ArrayAccess": [{"site":"buf","var":"i"}]
    #|}
  let eng = run_interval_bounds(facts)
  assert_eq(eng.query("Bound"), [
    [Str("i"), Interval(lo=Some(0L), hi=Some(100L))],
  ])
  assert_eq(eng.query("OutOfBoundsAlert"), [[Str("buf"), Str("i")]])
  assert_proof_dag(eng, "OutOfBoundsAlert", [Str("buf"), Str("i")])
  let st = eng.stats()
  assert_true(st.widening_applied() >= 1)
  assert_true(st.narrowing_applied() >= 1)
}

///|
test "interval: in-bounds narrowed loop [0, 100] produces 0 OutOfBoundsAlert" {
  let eng = @latticelog.Engine::new(config=interval_bounds_config())
  eng.load_program(interval_bounds_program())
  ignore(
    eng.load_json_str_rows(
      "LoopInit",
      "[{\"var\":\"i\",\"start\":0}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "LoopBound",
      "[{\"var\":\"i\",\"limit\":99}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "LoopStep",
      "[{\"var\":\"i\",\"delta\":1}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "ArrayLen",
      "[{\"site\":\"buf\",\"max_idx\":100}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "ArrayAccess",
      "[{\"site\":\"buf\",\"var\":\"i\"}]",
      strict_keys=true,
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("Bound"), [
    [Str("i"), Interval(lo=Some(0L), hi=Some(100L))],
  ])
  assert_eq(eng.query("OutOfBoundsAlert"), [])
}

///|
test "resource: use-after-release, double-release, and may-leak each yield a Proof DAG" {
  let uaf =
    #|{
    #|  "CfgEdge": [
    #|    {"from":"acq","to":"rel"},
    #|    {"from":"rel","to":"use"},
    #|    {"from":"use","to":"exit"}
    #|  ],
    #|  "Acquire": [{"node":"acq","res":"fd"}],
    #|  "Release": [{"node":"rel","res":"fd"}],
    #|  "Use": [{"node":"use","res":"fd"}],
    #|  "FuncExit": [{"node":"exit"}]
    #|}
  let uaf_eng = run_resource_lifecycle(uaf)
  assert_eq(uaf_eng.query("UseAfterRelease"), [[Str("use"), Str("fd")]])
  assert_eq(uaf_eng.query("DoubleRelease"), [])
  assert_eq(uaf_eng.query("MayLeak"), [])
  assert_proof_dag(uaf_eng, "UseAfterRelease", [Str("use"), Str("fd")])

  let dbl =
    #|{
    #|  "CfgEdge": [
    #|    {"from":"acq","to":"rel1"},
    #|    {"from":"rel1","to":"rel2"},
    #|    {"from":"rel2","to":"exit"}
    #|  ],
    #|  "Acquire": [{"node":"acq","res":"fd"}],
    #|  "Release": [{"node":"rel1","res":"fd"},{"node":"rel2","res":"fd"}],
    #|  "FuncExit": [{"node":"exit"}]
    #|}
  let dbl_eng = run_resource_lifecycle(dbl)
  assert_eq(dbl_eng.query("DoubleRelease"), [[Str("rel2"), Str("fd")]])
  assert_eq(dbl_eng.query("UseAfterRelease"), [])
  assert_eq(dbl_eng.query("MayLeak"), [])
  assert_proof_dag(dbl_eng, "DoubleRelease", [Str("rel2"), Str("fd")])

  let leak =
    #|{
    #|  "CfgEdge": [
    #|    {"from":"acq","to":"use"},
    #|    {"from":"use","to":"exit"}
    #|  ],
    #|  "Acquire": [{"node":"acq","res":"fd"}],
    #|  "Use": [{"node":"use","res":"fd"}],
    #|  "FuncExit": [{"node":"exit"}]
    #|}
  let leak_eng = run_resource_lifecycle(leak)
  assert_eq(leak_eng.query("MayLeak"), [[Str("exit"), Str("fd")]])
  assert_eq(leak_eng.query("UseAfterRelease"), [])
  assert_eq(leak_eng.query("DoubleRelease"), [])
  assert_proof_dag(leak_eng, "MayLeak", [Str("exit"), Str("fd")])
}

///|
test "resource: acquire-use-release-exit produces 0 false lifecycle alerts" {
  let eng = @latticelog.Engine::new(config=provenance_config())
  eng.load_program(resource_lifecycle_program())
  ignore(
    eng.load_json_str_rows(
      "CfgEdge",
      "[{\"from\":\"acq\",\"to\":\"use\"},{\"from\":\"use\",\"to\":\"rel\"},{\"from\":\"rel\",\"to\":\"exit\"}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "Acquire",
      "[{\"node\":\"acq\",\"res\":\"fd\"}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "Use",
      "[{\"node\":\"use\",\"res\":\"fd\"}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "Release",
      "[{\"node\":\"rel\",\"res\":\"fd\"}]",
      strict_keys=true,
    ),
  )
  ignore(
    eng.load_json_str_rows(
      "FuncExit",
      "[{\"node\":\"exit\"}]",
      strict_keys=true,
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("UseAfterRelease"), [])
  assert_eq(eng.query("DoubleRelease"), [])
  assert_eq(eng.query("MayLeak"), [])
}

///|
test "ir loader rejects unknown table keys instead of silently reporting 0 alerts" {
  let typo_json =
    #|{
    #|  "Soruce": [{"var":"user","label":"untrusted"}],
    #|  "Sink": [{"sink":"exec","var":"user"}]
    #|}
  let code = try {
    ignore(run_taint_analysis(typo_json))
    "UNEXPECTED_OK"
  } catch {
    e => e.code()
  }
  assert_eq(code, "E013")
}

///|
test "resource: release then re-acquire produces 0 false alerts and attributes leak only to live acquire" {
  let reacquire_ok =
    #|{
    #|  "CfgEdge": [
    #|    {"from":"acq1","to":"rel1"},
    #|    {"from":"rel1","to":"acq2"},
    #|    {"from":"acq2","to":"use"},
    #|    {"from":"use","to":"rel2"},
    #|    {"from":"rel2","to":"exit"}
    #|  ],
    #|  "Acquire": [{"node":"acq1","res":"fd"},{"node":"acq2","res":"fd"}],
    #|  "Release": [{"node":"rel1","res":"fd"},{"node":"rel2","res":"fd"}],
    #|  "Use": [{"node":"use","res":"fd"}],
    #|  "FuncExit": [{"node":"exit"}]
    #|}
  let ok_eng = run_resource_lifecycle(reacquire_ok)
  assert_eq(ok_eng.query("UseAfterRelease"), [])
  assert_eq(ok_eng.query("DoubleRelease"), [])
  assert_eq(ok_eng.query("MayLeak"), [])

  let reacquire_leak =
    #|{
    #|  "CfgEdge": [
    #|    {"from":"acq1","to":"rel1"},
    #|    {"from":"rel1","to":"acq2"},
    #|    {"from":"acq2","to":"exit"}
    #|  ],
    #|  "Acquire": [{"node":"acq1","res":"fd"},{"node":"acq2","res":"fd"}],
    #|  "Release": [{"node":"rel1","res":"fd"}],
    #|  "FuncExit": [{"node":"exit"}]
    #|}
  let leak_eng = run_resource_lifecycle(reacquire_leak)
  assert_eq(leak_eng.query("MayLeak"), [[Str("exit"), Str("fd")]])
  match leak_eng.explain("MayLeak", [Str("exit"), Str("fd")]) {
    Some(dag) => {
      let text = dag.stringify()
      assert_true(text.contains("\"acq2\""))
      assert_false(text.contains("\"acq1\""))
    }
    None => fail("MayLeak proof missing for re-acquired leak")
  }
}
