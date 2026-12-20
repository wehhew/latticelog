///|
test "eval_program: lossless 64-bit Int, nullary rel, negation, and count_distinct" {
  let dsl =
    #|rel Big(x: Int).
    #|Big(3000000000).
    #|Big(9007199254740993).
    #|rel BigPlus(x: Int).
    #|BigPlus(x + 2) :- Big(x).
    #|rel Flag().
    #|Flag() :- Big(3000000000).
    #|rel EmptyFlag().
    #|EmptyFlag() :- Big(0).
    #|rel Item(g: Str, k: Int, v: Int).
    #|Item("a", 1, 5).
    #|Item("a", 2, 5).
    #|Item("a", 3, -7).
    #|rel Grp(g: Str).
    #|Grp("a").
    #|Grp("b").
    #|rel Stats(g: Str, cnt: Int, cd: Int, total: Int).
    #|Stats(g, c, d, s) :-
    #|  Grp(g),
    #|  let c = agg count() over Item(g, k0, v0),
    #|  let d = agg count_distinct(v1) over Item(g, k1, v1),
    #|  let s = agg sum(v2) over Item(g, k2, v2).
  let req : Map[String, Json] = Map([])
  req["program"] = Json::string(dsl)
  req["outputs"] = Json::array([
    Json::string("BigPlus"),
    Json::string("Flag"),
    Json::string("EmptyFlag"),
    Json::string("Stats"),
  ])
  req["enable_provenance"] = Json::boolean(true)
  let raw = @souffle_diff.eval_program(Json::object(req).stringify())
  let parsed = @json.parse(raw)
  guard parsed is Object(top) else { fail("expected object") }
  assert_eq(top.get("ok"), Some(Json::boolean(true)))
  guard top.get("tables") is Some(Object(tbls)) else { fail("missing tables") }
  assert_eq(
    tbls.get("BigPlus"),
    Some(
      Json::array([
        Json::array([Json::string("3000000002")]),
        Json::array([Json::string("9007199254740995")]),
      ]),
    ),
  )
  assert_eq(tbls.get("Flag"), Some(Json::array([Json::array([])])))
  assert_eq(tbls.get("EmptyFlag"), Some(Json::array([])))
  assert_eq(
    tbls.get("Stats"),
    Some(
      Json::array([
        Json::array([
          Json::string("a"),
          Json::string("3"),
          Json::string("2"),
          Json::string("3"),
        ]),
        Json::array([
          Json::string("b"),
          Json::string("0"),
          Json::string("0"),
          Json::string("0"),
        ]),
      ]),
    ),
  )
}

///|
test "eval_program: returns structured error JSON on syntax/runtime error" {
  let req : Map[String, Json] = Map([])
  req["program"] = Json::string("rel A(x: Int). A(1) :- Missing(x).")
  req["outputs"] = Json::array([Json::string("A")])
  let raw = @souffle_diff.eval_program(Json::object(req).stringify())
  let parsed = @json.parse(raw)
  guard parsed is Object(top) else { fail("expected object") }
  assert_eq(top.get("ok"), Some(Json::boolean(false)))
  guard top.get("error") is Some(Object(err)) else { fail("missing error") }
  assert_eq(err.get("code"), Some(Json::string("E005")))
}

///|
test "eval_program: optional widen_delay, 64-bit widen_thresholds, narrow_iterations, and explain_queries" {
  let dsl =
    #|lat Loop(k: Str; r: Interval).
    #|Loop("i"; iv(0, 0)).
    #|Loop("i"; iv_add(iv_meet(r, iv_le(19)), iv(1, 1))) :- Loop("i"; r).
  let q_hit : Map[String, Json] = Map([])
  q_hit["rel"] = Json::string("Loop")
  q_hit["key"] = Json::array([Json::string("i")])
  let q_miss : Map[String, Json] = Map([])
  q_miss["rel"] = Json::string("Loop")
  q_miss["key"] = Json::array([Json::string("absent")])

  let req : Map[String, Json] = Map([])
  req["program"] = Json::string(dsl)
  req["outputs"] = Json::array([Json::string("Loop")])
  req["enable_provenance"] = Json::boolean(true)
  req["widen_delay"] = Json::number(2.0)
  req["widen_thresholds"] = Json::array([
    Json::string("-9223372036854775808"),
    Json::number(0.0),
    Json::string("10"),
    Json::string("100"),
    Json::string("9223372036854775807"),
  ])
  req["narrow_iterations"] = Json::number(4.0)
  req["explain_queries"] = Json::array([
    Json::object(q_hit),
    Json::object(q_miss),
  ])

  let raw = @souffle_diff.eval_program(Json::object(req).stringify())
  let parsed = @json.parse(raw)
  guard parsed is Object(top) else { fail("expected object") }
  assert_eq(top.get("ok"), Some(Json::boolean(true)))
  guard top.get("tables") is Some(Object(tbls)) else { fail("missing tables") }
  assert_eq(
    tbls.get("Loop"),
    Some(Json::array([Json::array([Json::string("i"), Json::string("[0, 20]")])])),
  )
  guard top.get("stats") is Some(Object(st)) else { fail("missing stats") }
  assert_true(
    match st.get("widening_applied") {
      Some(Number(d, ..)) => d >= 1.0
      _ => false
    },
  )
  assert_true(
    match st.get("narrowing_applied") {
      Some(Number(d, ..)) => d >= 1.0
      _ => false
    },
  )
  guard top.get("explanations") is Some(Array(exps)) else {
    fail("missing explanations")
  }
  assert_eq(exps.length(), 2)
  assert_true(exps[0] is Object(_))
  assert_true(exps[0].stringify().contains("\"Widened\""))
  assert_true(exps[0].stringify().contains("\"Narrowed\""))
  assert_eq(exps[1], Json::null())

  // Invalid optional field returns REQUEST_ERROR cleanly
  let bad_req : Map[String, Json] = Map([])
  bad_req["program"] = Json::string("rel A(x: Int).")
  bad_req["outputs"] = Json::array([Json::string("A")])
  bad_req["widen_thresholds"] = Json::array([Json::string("not_a_number")])
  let bad_raw = @souffle_diff.eval_program(Json::object(bad_req).stringify())
  assert_true(bad_raw.contains("REQUEST_ERROR"))
}
