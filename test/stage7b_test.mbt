///|
/// Blackbox Stage 7B (`v0.1.1`) ergonomics API test suite covering ONLY public `.mbti`:
/// - `version() == "0.1.1"`
/// - `Show for Value` + `Value::to_string()` (all 9 variants + `-0.0` + deep nested `Set`)
/// - `validate_program_with(...)` (custom lattices/fns, E006 monotone flag, validation errors)
/// - `Engine::explain_json` / `explain_json_str` (positional, named, `query_json` rows,
///   `strict_keys`, 0-key, 1-key `Set`, `Int64 > 2^53`, `Interval`, `Any`, error precedence,
///   and zero-budget read-only check)
/// - `Engine::retract_key_json` / `retract_key_json_str` (incl. recovery while `aborted`)
/// - `Engine::fork()` (What-If isolation, chained forks, empty engine, aborted E018)

///|
test "stage7b: version is 0.1.1 and Show for Value formats all 9 variants deterministically" {
  assert_eq(@latticelog.version(), "0.1.1")

  let v_int : @latticelog.Value = Int(42L)
  let v_min : @latticelog.Value = Int(-9223372036854775808L)
  let v_f0 : @latticelog.Value = Float(0.0)
  let v_fneg0 : @latticelog.Value = Float(-0.0)
  let v_f15 : @latticelog.Value = Float(1.5)
  let v_t : @latticelog.Value = Bool(true)
  let v_f : @latticelog.Value = Bool(false)
  let v_s : @latticelog.Value = Str("hi \"q\"\n")
  let v_set : @latticelog.Value = Set([Int(1L), Str("a"), Set([])])
  let v_ive : @latticelog.Value = IntervalEmpty
  let v_iv1 : @latticelog.Value = Interval(lo=None, hi=Some(10L))
  let v_iv2 : @latticelog.Value = Interval(lo=Some(-5L), hi=None)
  let v_iv3 : @latticelog.Value = Interval(lo=None, hi=None)
  let v_top : @latticelog.Value = Top
  let v_cus : @latticelog.Value = Custom(tag=7, payload=b"\x01\x02")

  assert_eq(v_int.to_string(), "42")
  assert_eq("\{v_min}", "-9223372036854775808")
  assert_eq(v_f0.to_string(), "0")
  assert_eq(v_fneg0.to_string(), "0")
  assert_eq(v_f15.to_string(), "1.5")
  assert_eq(v_t.to_string(), "true")
  assert_eq(v_f.to_string(), "false")
  assert_eq(v_s.to_string(), "\"hi \\\"q\\\"\\n\"")
  assert_eq(v_set.to_string(), "set[1, \"a\", set[]]")
  assert_eq(v_ive.to_string(), "IntervalEmpty")
  assert_eq(v_iv1.to_string(), "[-inf, 10]")
  assert_eq(v_iv2.to_string(), "[-5, +inf]")
  assert_eq(v_iv3.to_string(), "[-inf, +inf]")
  assert_eq(v_top.to_string(), "Top")
  assert_eq(v_cus.to_string(), "Custom(7, len=2)")

  // Deeply nested Value::Set (depth 200) must not overflow Wasm32 call stack
  let mut deep : @latticelog.Value = Int(1L)
  for _i = 0; _i < 200; _i = _i + 1 {
    deep = Set([deep])
  }
  let s_deep = deep.to_string()
  assert_true(s_deep.has_prefix("set[set[set["))
  assert_true(s_deep.has_suffix("1" + String::make(200, ']')))
}

///|
test "stage7b: validate_program_with supports custom lattices/fns and enforces validation parity" {
  let rec_src =
    #|rel Edge(u: Str, v: Str).
    #|lat Flags(k: Str; m: BitOr).
    #|Flags(u; mk_flag(1)) :- Edge(u, _).
    #|Flags(v; step_flag(m)) :- Flags(u; m), Edge(u, v).
  // Monotone custom fn passes E006 inside same recursive SCC
  let plan = @latticelog.validate_program_with(
    rec_src,
    custom_lattices=["BitOr"],
    custom_fns=[("mk_flag", 1, false), ("step_flag", 1, true)],
  )
  assert_eq(plan.relations.length(), 2)
  assert_eq(plan.rule_count, 2)

  // Non-monotone custom fn inside same recursive SCC fails with E006
  let e006_hit = try {
    ignore(
      @latticelog.validate_program_with(rec_src, custom_lattices=["BitOr"], custom_fns=[
        ("mk_flag", 1, false),
        ("step_flag", 1, false),
      ]),
    )
    false
  } catch {
    e => e.kind() == NonMonotoneLatticeRead && e.code() == "E006"
  }
  assert_true(e006_hit)

  // Builtin lattice collision
  let dup_builtin_lat = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_lattices=[
        "Min",
      ]),
    )
    false
  } catch {
    e => e.kind() == DuplicateDeclaration
  }
  assert_true(dup_builtin_lat)

  // Duplicate custom lattice
  let dup_lat = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_lattices=[
        "BitOr", "BitOr",
      ]),
    )
    false
  } catch {
    e => e.kind() == DuplicateDeclaration
  }
  assert_true(dup_lat)

  // Empty custom lattice name
  let empty_lat = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_lattices=[""]),
    )
    false
  } catch {
    e => e.kind() == TypeMismatch
  }
  assert_true(empty_lat)

  // Empty custom function name
  let empty_fn = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_fns=[
        ("", 1, false),
      ]),
    )
    false
  } catch {
    e => e.kind() == TypeMismatch
  }
  assert_true(empty_fn)

  // Negative arity
  let neg_arity = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_fns=[
        ("f", -1, false),
      ]),
    )
    false
  } catch {
    e => e.kind() == TypeMismatch
  }
  assert_true(neg_arity)

  // Builtin function collision
  let builtin_fn = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_fns=[
        ("str_len", 1, false),
      ]),
    )
    false
  } catch {
    e => e.kind() == DuplicateDeclaration
  }
  assert_true(builtin_fn)

  // Duplicate custom function
  let dup_fn = try {
    ignore(
      @latticelog.validate_program_with("rel A(x: Int).", custom_fns=[
        ("my_f", 1, false),
        ("my_f", 2, true),
      ]),
    )
    false
  } catch {
    e => e.kind() == DuplicateDeclaration
  }
  assert_true(dup_fn)

  // Custom function colliding with relation name in program
  let rel_fn_clash = try {
    ignore(
      @latticelog.validate_program_with("rel MyRel(x: Int).", custom_fns=[
        ("MyRel", 1, false),
      ]),
    )
    false
  } catch {
    e => e.kind() == DuplicateDeclaration
  }
  assert_true(rel_fn_clash)

  // Equivalence with validate_program
  let base_src = "rel P(x: Int). P(1)."
  assert_eq(
    @latticelog.validate_program(base_src),
    @latticelog.validate_program_with(base_src),
  )
}

///|
test "stage7b: explain_json and explain_json_str cover positional, query_json rows, strict_keys, special schemas, and error order" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; cost: Min<Int>).
      #|rel Flag().
      #|lat Alert(; on: BoolOr).
      #|rel TagSet(tags: Set).
      #|rel BigKey(id: Int, iv: Interval, v: Any).
      #|Edge("a", "b", 4). Edge("b", "c", 5).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
      #|Flag().
      #|Alert(; true).
      #|TagSet(set["a", "b"]).
      #|BigKey(9007199254740993, iv(1, 5), 1.0).
      #|BigKey(9007199254740994, IntervalEmpty, 1).
    ),
  )
  ignore(eng.run())

  // 1. Positional array & named object match explain() byte-for-byte
  let ref_dag = eng.explain("Dist", [Str("a"), Str("c")]).unwrap()
  let pos_dag = eng.explain_json_str("Dist", "[\"a\", \"c\"]").unwrap()
  let obj_dag = eng
    .explain_json_str("Dist", "{\"u\": \"a\", \"v\": \"c\"}")
    .unwrap()
  assert_eq(pos_dag.stringify(), ref_dag.stringify())
  assert_eq(obj_dag.stringify(), ref_dag.stringify())

  // 2. Direct pipe from query_json row (contains lattice col `cost`) works with default strict_keys=false
  let rows_json = eng.query_json("Dist")
  guard rows_json is Array(rows_arr) else { fail("expected JSON array") }
  for row in rows_arr {
    assert_true(eng.explain_json("Dist", row) is Some(_))
  }

  // 3. strict_keys=true rejects lattice col `cost` with specific hint, and typos with `did you mean`
  let lat_col_err = try {
    ignore(
      eng.explain_json_str(
        "Dist",
        "{\"u\": \"a\", \"v\": \"c\", \"cost\": \"9\"}",
        strict_keys=true,
      ),
    )
    None
  } catch {
    e => Some(e)
  }
  match lat_col_err {
    Some(e) => {
      assert_eq(e.kind(), InvalidJson)
      assert_true(e.hint().unwrap_or("").contains("strict_keys=false"))
    }
    None =>
      fail("expected InvalidJson for lattice column under strict_keys=true")
  }

  // Deterministic bad-key selection: `"z_bad"` vs `"a_bad"` picks `"a_bad"` lexicographically
  let det_err = try {
    ignore(
      eng.explain_json_str(
        "Dist",
        "{\"u\": \"a\", \"v\": \"c\", \"z_bad\": 1, \"a_bad\": 2}",
        strict_keys=true,
      ),
    )
    None
  } catch {
    e => Some(e)
  }
  match det_err {
    Some(e) => {
      assert_eq(e.kind(), InvalidJson)
      assert_true(e.message().contains("`a_bad`"))
    }
    None => fail("expected InvalidJson")
  }

  // 4. 0-key rel and 0-key lat
  assert_true(eng.explain_json_str("Flag", "[]") is Some(_))
  assert_true(eng.explain_json_str("Flag", "{}") is Some(_))
  assert_true(eng.explain_json_str("Alert", "[]") is Some(_))
  assert_true(eng.explain_json_str("Alert", "{\"on\": true}") is Some(_))
  let alert_strict = try {
    ignore(eng.explain_json_str("Alert", "{\"on\": true}", strict_keys=true))
    false
  } catch {
    e => e.kind() == InvalidJson
  }
  assert_true(alert_strict)

  // 5. 1-key Set relation (unsorted/duplicate JSON array matches canonical stored Set)
  assert_true(
    eng.explain_json_str("TagSet", "[[\"b\", \"a\", \"a\"]]") is Some(_),
  )
  assert_true(
    eng.explain_json_str("TagSet", "{\"tags\": [\"a\", \"b\"]}") is Some(_),
  )

  // 6. Int64 > 2^53 (number + decimal string), Interval (incl. lo > hi -> IntervalEmpty), Float vs Int in Any
  assert_true(
    eng.explain_json_str(
      "BigKey", "[9007199254740993, {\"$interval\": {\"lo\": 1, \"hi\": 5}}, 1.0]",
    )
    is Some(_),
  )
  assert_true(
    eng.explain_json_str(
      "BigKey", "[\"9007199254740994\", {\"$interval\": {\"lo\": 9, \"hi\": 2}}, 1]",
    )
    is Some(_),
  )
  // Int(1) does NOT match Float(1.0) in Any column
  assert_true(
    eng.explain_json_str(
      "BigKey", "[9007199254740993, {\"$interval\": {\"lo\": 1, \"hi\": 5}}, 1]",
    )
    is None,
  )

  // 7. Positional array arity mismatch -> TypeMismatch; non-array/non-object -> InvalidJson
  let arity_err = try {
    ignore(eng.explain_json_str("Dist", "[\"a\"]"))
    false
  } catch {
    e => e.kind() == TypeMismatch
  }
  assert_true(arity_err)

  let scalar_err = try {
    ignore(eng.explain_json_str("Dist", "\"a\""))
    false
  } catch {
    e => e.kind() == InvalidJson
  }
  assert_true(scalar_err)

  // 8. Non-finite float string is NOT swallowed as None
  eng.load_program("rel FRel(x: Float). FRel(1.0).")
  let float_nan_err = try {
    ignore(eng.explain_json_str("FRel", "[\"NaN\"]"))
    false
  } catch {
    e => e.kind() == FloatNonFinite
  }
  assert_true(float_nan_err)

  // 9. Error precedence: ProvenanceDisabled checked BEFORE JSON parse in explain_json_str
  let no_prov = @latticelog.Engine::new()
  no_prov.load_program("rel R(x: Int). R(1).")
  let prov_err = try {
    ignore(no_prov.explain_json_str("R", "{malformed"))
    false
  } catch {
    e => e.kind() == ProvenanceDisabled && e.code() == "E019"
  }
  assert_true(prov_err)

  // 10. Read-only guarantee under tight max_string_bytes budget (huge unseen key does NOT trip budget)
  let tight = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_string_bytes=16,
      enable_provenance=true,
    ),
  )
  tight.load_program("rel S(k: Str). S(\"ok\").")
  ignore(tight.run())
  let huge_key = "[\"" + String::make(128, 'z') + "\"]"
  assert_true(tight.explain_json_str("S", huge_key) is None)
  assert_false(tight.retract_key_json_str("S", huge_key))
  assert_true(tight.explain_json_str("S", "[\"ok\"]") is Some(_))
}

///|
test "stage7b: retract_key_json works on positional/named/aborted engines and enables crash recovery" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str).
      #|lat Cost(u: Str; c: Min<Int>).
      #|rel SafeDiv(k: Str, d: Int).
      #|rel Out(k: Str, q: Int).
      #|Edge("a", "b"). Edge("b", "c").
      #|Cost("x"; 10). Cost("x"; 5).
      #|SafeDiv("ok", 2).
      #|Out(k, 100 / d) :- SafeDiv(k, d).
    ),
  )
  ignore(eng.run())

  // Retract via named object carrying extra lattice col (`strict_keys=false`)
  assert_true(eng.retract_key_json_str("Cost", "{\"u\": \"x\", \"c\": \"5\"}"))
  assert_false(eng.retract_key_json_str("Cost", "[\"x\"]"))

  // strict_keys=true rejects lattice col
  let strict_err = try {
    ignore(
      eng.retract_key_json_str(
        "Cost",
        "{\"u\": \"x\", \"c\": \"5\"}",
        strict_keys=true,
      ),
    )
    false
  } catch {
    e => e.kind() == InvalidJson
  }
  assert_true(strict_err)

  // Trigger runtime abort via / 0, verify explain_json fails with E018 BEFORE E013,
  // while retract_key_json_str SUCCEEDS in aborted state and enables clean recovery!
  ignore(eng.add_fact("SafeDiv", [Str("boom"), Int(0L)]))
  let div0 = try {
    ignore(eng.run())
    false
  } catch {
    e => e.kind() == DivisionByZero
  }
  assert_true(div0)
  assert_true(eng.is_aborted())

  let exp_aborted = try {
    ignore(eng.explain_json_str("Out", "{malformed"))
    false
  } catch {
    e => e.kind() == EngineAborted && e.code() == "E018"
  }
  assert_true(exp_aborted)

  assert_true(
    eng.retract_key_json_str("SafeDiv", "{\"k\": \"boom\", \"d\": 0}"),
  )
  eng.clear_derived()
  assert_false(eng.is_aborted())
  ignore(eng.run())
  assert_eq(eng.query("Out"), [[Str("ok"), Int(50L)]])
}

///|
test "stage7b: Engine::fork blackbox What-If simulation, chained forks, and empty engine" {
  // Empty engine fork
  let empty = @latticelog.Engine::new()
  let empty_f = empty.fork()
  empty_f.load_program("rel A(x: Int). A(1).")
  assert_eq(empty_f.query("A"), [[Int(1L)]])
  assert_eq(empty.explain_plan().relations.length(), 0)

  // What-If shortest path + explain_json + chained fork
  let base = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  base.load_program(
    (
      #|rel Link(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; cost: Min<Int>).
      #|Link("api", "auth", 5).
      #|Link("auth", "db", 4).
      #|Link("api", "db", 20).
      #|Dist(u, v; w) :- Link(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Link(v, z, w).
    ),
  )
  ignore(base.run())
  assert_true(base.query("Dist").contains([Str("api"), Str("db"), Int(9L)]))

  let sim1 = base.fork()
  assert_true(sim1.retract_key_json_str("Link", "[\"auth\", \"db\", 4]"))
  ignore(sim1.run())
  assert_true(sim1.query("Dist").contains([Str("api"), Str("db"), Int(20L)]))
  assert_true(
    sim1.explain_json_str("Dist", "{\"u\": \"api\", \"v\": \"db\"}") is Some(_),
  )

  // Chained fork from sim1 adds a fast bypass
  let sim2 = sim1.fork()
  ignore(sim2.add_fact("Link", [Str("api"), Str("db"), Int(3L)]))
  ignore(sim2.run())
  assert_true(sim2.query("Dist").contains([Str("api"), Str("db"), Int(3L)]))

  // Base and sim1 remain completely unaffected
  assert_true(base.query("Dist").contains([Str("api"), Str("db"), Int(9L)]))
  assert_true(sim1.query("Dist").contains([Str("api"), Str("db"), Int(20L)]))
}
