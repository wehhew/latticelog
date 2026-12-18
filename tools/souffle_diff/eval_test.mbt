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
