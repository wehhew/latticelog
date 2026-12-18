///|
/// Blackbox Stage 10 (`v0.2.0` Issue #23) end-to-end tests consuming ONLY public `.mbti`:
/// - `#non_exhaustive` on `AggOp`, `ColType`, `LatticeKind`, `ShredStep`, `ShredExpr`
///   vs exhaustive `Value` (9 variants) & `JsonIntEncoding` (2 variants)
/// - Independent algebraic laws for `is_subset` (100+ randomized sets, zero `RefOracle` reliance)
/// - E006 dual polarity matrix for `is_subset` + discrete-only string/conversion built-ins
/// - 4-target deterministic `to_str` (incl. `Float` `-0.0 -> "0"`, all 9 `Value` variants)
/// - `ShredExpr::Coalesce` end-to-end SBOM/config fallback + error non-swallowing
/// - `agg count_distinct(col)` & `agg collect_set(col)` end-to-end + `explain()` + stratification
/// - All 11 new built-in functions in a realistic string/set normalization pipeline

///|
fn match_value_exhaustive(v : @latticelog.Value) -> Int32 {
  // MUST compile WITHOUT `_ =>` (proving `Value` stayed 9-variant exhaustive!)
  match v {
    Int(_) => 1
    Float(_) => 2
    Bool(_) => 3
    Str(_) => 4
    Set(_) => 5
    IntervalEmpty => 6
    Interval(_) => 7
    Top => 8
    Custom(_) => 9
  }
}

///|
fn match_int_enc_exhaustive(e : @latticelog.JsonIntEncoding) -> Int32 {
  // MUST compile WITHOUT `_ =>` (proving `JsonIntEncoding` stayed exhaustive!)
  match e {
    AsString => 1
    AsNumber => 2
  }
}

///|
fn match_non_exhaustive_enums(
  op : @latticelog.AggOp,
  ty : @latticelog.ColType,
  lk : @latticelog.LatticeKind,
  st : @latticelog.ShredStep,
  ex : @latticelog.ShredExpr,
) -> Int32 {
  let a = match op {
    Count => 1
    CountDistinct => 2
    CollectSet => 3
    _ => 0
  }
  let b = match ty {
    Int => 1
    Set => 2
    _ => 0
  }
  let c = match lk {
    SetUnion => 1
    Interval => 2
    _ => 0
  }
  let d = match st {
    Field(_) => 1
    EachElem => 2
    _ => 0
  }
  let e = match ex {
    Coalesce(_) => 1
    SelfVal => 2
    _ => 0
  }
  a + b + c + d + e
}

///|
test "stage10 blackbox: #non_exhaustive enum surface vs exhaustive Value & JsonIntEncoding" {
  assert_eq(match_value_exhaustive(Int(1L)), 1)
  assert_eq(match_value_exhaustive(Top), 8)
  assert_eq(match_int_enc_exhaustive(AsString), 1)
  assert_eq(match_int_enc_exhaustive(AsNumber), 2)
  assert_eq(
    match_non_exhaustive_enums(
      CountDistinct,
      Set,
      SetUnion,
      EachElem,
      Coalesce([SelfVal]),
    ),
    8,
  )
}

///|
test "stage10 blackbox: independent algebraic laws for is_subset over 120 randomized triples" {
  // Deterministic LCG generating random subsets of {0, 1, 2, 3, 4} (32 possible sets)
  let mut state : UInt64 = 0x1234_5678_9ABC_DEF1UL
  let next_mask = fn() -> Int32 {
    state = state * 6364136223846793005UL + 1442695040888963407UL
    ((state >> 32) & 31UL).to_int()
  }
  let mask_to_set = fn(m : Int32) -> @latticelog.Value {
    let elems : Array[@latticelog.Value] = []
    for b = 0; b < 5; b = b + 1 {
      if (m & (1 << b)) != 0 {
        elems.push(Int(b.to_int64()))
      }
    }
    Set(elems)
  }

  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Triple(id: Int, a: Set, b: Set, c: Set).
      #|rel LawViolation(id: Int, law: Str).
      #|// 1. Reflexivity: A <= A
      #|LawViolation(id, "refl") :- Triple(id, a, _, _), !is_subset(a, a).
      #|// 2. Empty bottom: set[] <= A
      #|LawViolation(id, "empty") :- Triple(id, a, _, _), !is_subset(set[], a).
      #|// 3. Antisymmetry: (A <= B && B <= A) <=> (A == B)
      #|LawViolation(id, "antisym1") :- Triple(id, a, b, _), is_subset(a, b), is_subset(b, a), a != b.
      #|LawViolation(id, "antisym2") :- Triple(id, a, b, _), a == b, !is_subset(a, b).
      #|// 4. Transitivity: (A <= B && B <= C) => A <= C
      #|LawViolation(id, "trans") :- Triple(id, a, b, c), is_subset(a, b), is_subset(b, c), !is_subset(a, c).
      #|// 5. Union characterization: (A <= B) <=> (union(A, B) == B)
      #|LawViolation(id, "union_char") :- Triple(id, a, b, _), is_subset(a, b) != (union(a, b) == b).
      #|// 6. Intersect characterization: (A <= B) <=> (intersect(A, B) == A)
      #|LawViolation(id, "inter_char") :- Triple(id, a, b, _), is_subset(a, b) != (intersect(a, b) == a).
      #|// 7. Diff characterization: (A <= B) <=> (size(diff(A, B)) == 0)
      #|LawViolation(id, "diff_char") :- Triple(id, a, b, _), is_subset(a, b) != (size(diff(a, b)) == 0).
      #|// 8. Cardinality monotonicity: (A <= B) => (size(A) <= size(B))
      #|LawViolation(id, "card") :- Triple(id, a, b, _), is_subset(a, b), size(a) > size(b).
      #|// 9. Exact bitmask oracle check via `is_subset` vs hand-verified ground truth
      #|rel Check(id: Int, res: Bool).
      #|Check(id, is_subset(a, b)) :- Triple(id, a, b, _).
    ),
  )
  let expected : Map[Int64, Bool] = Map([])
  for id = 0; id < 120; id = id + 1 {
    let ma = next_mask()
    let mb = next_mask()
    let mc = next_mask()
    ignore(
      eng.add_fact("Triple", [
        Int(id.to_int64()),
        mask_to_set(ma),
        mask_to_set(mb),
        mask_to_set(mc),
      ]),
    )
    // Independent bitmask subset ground truth: (ma & mb) == ma
    expected[id.to_int64()] = (ma & mb) == ma
  }
  ignore(eng.run())
  assert_eq(eng.query("LawViolation"), [])
  for row in eng.query("Check") {
    match (row[0], row[1]) {
      (Int(id), Bool(actual)) => assert_eq(actual, expected[id])
      _ => abort("unexpected Check row")
    }
  }

  // Validate BOTH args are Set BEFORE short-circuit (set[] <= "bad" and 1 <= 1 MUST raise TypeMismatch)
  for bad_call in ["is_subset(set[], x)", "is_subset(x, x)", "is_subset(x, set[])"] {
    let e_tm = @latticelog.Engine::new()
    let bad_prog =
      $|rel Bad(x: Any).
      $|rel Out(b: Bool).
      $|Bad("not_a_set").
      $|Out(\{bad_call}) :- Bad(x).
    e_tm.load_program(bad_prog)
    let k = try {
      ignore(e_tm.run())
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(k, Some(TypeMismatch))
  }
}

///|
test "stage10 blackbox: E006 dual polarity matrix for is_subset and 10 string/conversion builtins" {
  // Positive same-SCC: is_subset(discrete, Mono(SetUnion)) -> Mono(BoolOr) in filter AND BoolOr head!
  let ok_src =
    #|rel Edge(u: Str, v: Str).
    #|lat Caps(u: Str; s: SetUnion).
    #|lat Admin(u: Str; ok: BoolOr).
    #|Edge("a", "b").
    #|Caps("a"; set["read"]).
    #|Caps("b"; set["write"]).
    #|Caps(v; s) :- Caps(u; s), Edge(u, v).
    #|Caps(u; set["audit"]) :- Caps(u; s), is_subset(set["read", "write"], s).
    #|Admin(u; is_subset(set["read", "write"], s)) :- Caps(u; s).
  let eng = @latticelog.Engine::new()
  eng.load_program(ok_src)
  ignore(eng.run())
  assert_true(eng.query("Admin").contains([Str("a"), Bool(false)]))
  assert_true(eng.query("Admin").contains([Str("b"), Bool(true)]))
  assert_true(
    eng
    .query("Caps")
    .contains([Str("b"), Set([Str("audit"), Str("read"), Str("write")])]),
  )

  // Negative same-SCC for is_subset:
  // (1) first arg Mono(SetUnion) -> anti-monotone E006!
  // (2) both args Mono(SetUnion) -> E006!
  // (3) negated !is_subset(discrete, Mono(SetUnion)) -> anti-monotone E006!
  let bad_subset_rules = [
    "Caps(u; set[\"x\"]) :- Caps(u; s), is_subset(s, set[\"read\"]).",
    "Caps(u; set[\"x\"]) :- Caps(u; s), Caps(v; t), Edge(u, v), is_subset(s, t).",
    "Caps(u; set[\"x\"]) :- Caps(u; s), !is_subset(set[\"read\"], s).",
  ]
  for rule in bad_subset_rules {
    let prog =
      $|rel Edge(u: Str, v: Str).
      $|lat Caps(u: Str; s: SetUnion).
      $|\{rule}
    let k = try {
      ignore(@latticelog.validate_program(prog))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(k, Some(NonMonotoneLatticeRead))
  }

  // Negative same-SCC for ALL 10 string/conversion builtins (all strictly discrete-only).
  // Use a direct monotone custom function `mono_id` (returning Scalar(Any) with tone Mono(MaxInt))
  // so NO builtin is masked by `to_str(s)`; test `to_str(s)` directly on `Mono(SetUnion)`.
  let mono_ok =
    #|lat M(k: Str; n: Max<Int>).
    #|M(k; mono_id(n)) :- M(k; n).
  assert_eq(
    @latticelog.validate_program_with(
      mono_ok,
      custom_fns=[("mono_id", 1, true)],
    ).rule_count,
    1,
  )
  let to_str_bad = try {
    ignore(
      @latticelog.validate_program(
        (
          #|lat S(k: Str; s: SetUnion).
          #|S(k; set["x"]) :- S(k; s), str_len(to_str(s)) > 0.
        ),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(to_str_bad, Some(NonMonotoneLatticeRead))

  let bad_str_rules = [
    "M(k; n) :- M(k; n), str_ends_with(mono_id(n), \"x\").",
    "M(k; n) :- M(k; n), str_ends_with(\"x\", mono_id(n)).",
    "M(k; n) :- M(k; n), str_lower(mono_id(n)) == \"x\".",
    "M(k; n) :- M(k; n), str_upper(mono_id(n)) == \"X\".",
    "M(k; n) :- M(k; n), str_trim(mono_id(n)) == \"x\".",
    "M(k; n) :- M(k; n), str_index_of(mono_id(n), \"x\") >= 0.",
    "M(k; n) :- M(k; n), str_last_index_of(mono_id(n), \"x\") >= 0.",
    "M(k; n) :- M(k; n), str_slice(\"abc\", n, 2) == \"a\".",
    "M(k; n) :- M(k; n), str_slice(\"abc\", 0, n) == \"a\".",
    "M(k; n) :- M(k; n), str_slice(mono_id(n), 0, 1) == \"x\".",
    "M(k; n) :- M(k; n), size(str_split_set(mono_id(n), \",\")) > 0.",
    "M(k; n) :- M(k; n), parse_int(mono_id(n)) > 0.",
  ]
  for rule in bad_str_rules {
    let prog =
      $|lat M(k: Str; n: Max<Int>).
      $|\{rule}
    let k = try {
      ignore(
        @latticelog.validate_program_with(
          prog,
          custom_fns=[("mono_id", 1, true)],
        ),
      )
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(k, Some(NonMonotoneLatticeRead))
  }
}

///|
test "stage10 blackbox: 4-target deterministic to_str on all 9 Value variants & Float -0.0" {
  let eng = @latticelog.Engine::new()
  eng.register_lattice(
    "TagLat",
    @latticelog.LatticeOps::new(join=(a, _b) => a),
  )
  eng.load_program(
    (
      #|rel Box(k: Str, v: Any).
      #|lat FVal(k: Str; v: Flat<Int>).
      #|lat CVal(k: Str; v: TagLat).
      #|rel Out(k: Str, s: Str).
      #|Out(k, to_str(v)) :- Box(k, v).
      #|Out(k, to_str(v)) :- FVal(k; v).
      #|Out(k, to_str(v)) :- CVal(k; v).
    ),
  )
  ignore(eng.add_fact("Box", [Str("int"), Int(42L)]))
  ignore(eng.add_fact("Box", [Str("int_min"), Int(@int64.MIN_VALUE)]))
  ignore(eng.add_fact("Box", [Str("int_max"), Int(@int64.MAX_VALUE)]))
  ignore(eng.add_fact("Box", [Str("f_pos0"), Float(0.0)]))
  ignore(eng.add_fact("Box", [Str("f_neg0"), Float(-0.0)]))
  ignore(eng.add_fact("Box", [Str("f_frac"), Float(1.5)]))
  ignore(eng.add_fact("Box", [Str("f_neg"), Float(-2.25)]))
  ignore(eng.add_fact("Box", [Str("f_eighth"), Float(0.125)]))
  ignore(eng.add_fact("Box", [Str("f_sub"), Float(5.0e-324)]))
  ignore(eng.add_fact("Box", [Str("f_nsub"), Float(-5.0e-324)]))
  ignore(eng.add_fact("Box", [Str("f_min_norm"), Float(2.2250738585072014e-308)]))
  ignore(eng.add_fact("Box", [Str("f_max"), Float(1.7976931348623157e308)]))
  ignore(eng.add_fact("Box", [Str("f_e20"), Float(1.0e20)]))
  ignore(eng.add_fact("Box", [Str("f_e21"), Float(1.0e21)]))
  ignore(eng.add_fact("Box", [Str("f_e_6"), Float(1.0e-6)]))
  ignore(eng.add_fact("Box", [Str("f_e_7"), Float(1.0e-7)]))
  ignore(eng.add_fact("Box", [Str("f_pt3"), Float(0.1 + 0.2)]))
  ignore(eng.add_fact("Box", [Str("bool_t"), Bool(true)]))
  ignore(eng.add_fact("Box", [Str("bool_f"), Bool(false)]))
  ignore(eng.add_fact("Box", [Str("str_plain"), Str("hello \"world\"")]))
  ignore(eng.add_fact("Box", [Str("set_empty"), Set([])]))
  ignore(
    eng.add_fact("Box", [
      Str("set_nested"),
      Set([Int(2L), Str("a\nb"), Set([Bool(true)])]),
    ]),
  )
  ignore(eng.add_fact("Box", [Str("iv_empty"), IntervalEmpty]))
  ignore(eng.add_fact("Box", [Str("iv_range"), Interval(lo=None, hi=Some(99L))]))
  ignore(eng.add_fact("FVal", [Str("flat_top"), Top]))
  ignore(
    eng.add_fact("CVal", [
      Str("custom"),
      Custom(tag=7, payload=b"\xDE\xAD\xBE"),
    ]),
  )
  ignore(eng.run())

  let got : Map[String, String] = Map([])
  for row in eng.query("Out") {
    match (row[0], row[1]) {
      (Str(k), Str(s)) => got[k] = s
      _ => abort("unexpected Out row")
    }
  }
  assert_eq(got["int"], "42")
  assert_eq(got["int_min"], "-9223372036854775808")
  assert_eq(got["int_max"], "9223372036854775807")
  assert_eq(got["f_pos0"], "0")
  assert_eq(got["f_neg0"], "0")
  assert_eq(got["f_frac"], "1.5")
  assert_eq(got["f_neg"], "-2.25")
  assert_eq(got["f_eighth"], "0.125")
  assert_eq(got["f_sub"], "5e-324")
  assert_eq(got["f_nsub"], "-5e-324")
  assert_eq(got["f_min_norm"], "2.2250738585072014e-308")
  assert_eq(got["f_max"], "1.7976931348623157e+308")
  assert_eq(got["f_e20"], "100000000000000000000")
  assert_eq(got["f_e21"], "1e+21")
  assert_eq(got["f_e_6"], "0.000001")
  assert_eq(got["f_e_7"], "1e-7")
  assert_eq(got["f_pt3"], "0.30000000000000004")
  assert_eq(got["bool_t"], "true")
  assert_eq(got["bool_f"], "false")
  // Top-level Str is unquoted identity!
  assert_eq(got["str_plain"], "hello \"world\"")
  assert_eq(got["set_empty"], "set[]")
  assert_eq(got["set_nested"], "set[2, \"a\\nb\", set[true]]")
  assert_eq(got["iv_empty"], "IntervalEmpty")
  assert_eq(got["iv_range"], "[-inf, 99]")
  assert_eq(got["flat_top"], "Top")
  assert_eq(got["custom"], "Custom(7, len=3)")

  // Direct `Show for Value` MUST normalize raw `-0.0 -> "0"` across all 4 targets
  // (even when bypassing `ValTable::intern_float`'s `canon_float`).
  assert_eq(@latticelog.Value::Float(-0.0).to_string(), "0")
  assert_eq(@latticelog.Value::Set([Float(-0.0)]).to_string(), "set[0]")

  // Runtime `TypeMismatch` on `ColType::Any` for all remaining Stage 10 string built-ins
  let bad_any_exprs : Array[String] = [
    "str_lower(x)",
    "str_upper(x)",
    "str_trim(x)",
    "str_index_of(x, \"a\")",
    "str_index_of(\"a\", x)",
    "str_last_index_of(x, \"a\")",
    "str_last_index_of(\"a\", x)",
    "str_slice(x, 0, 1)",
    "str_slice(\"abc\", s, 1)",
    "str_slice(\"abc\", 0, s)",
    "str_split_set(x, \",\")",
    "str_split_set(\"a,b\", x)",
  ]
  for expr in bad_any_exprs {
    let e_any = @latticelog.Engine::new()
    let prog =
      $|rel In(x: Any, s: Any).
      $|rel Out(v: Any).
      $|In(123, "not_int").
      $|Out(\{expr}) :- In(x, s).
    e_any.load_program(prog)
    let k = try {
      ignore(e_any.run())
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(k, Some(TypeMismatch))
  }
}

///|
test "stage10 blackbox: end-to-end SBOM ShredExpr::Coalesce, string builtins & new aggs" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Comp(pkg: Str, lic: Str, tags_raw: Str, port_raw: Str).
      #|rel CompTag(pkg: Str, tag: Str).
      #|rel CompPort(pkg: Str, port: Int).
      #|rel LicReport(lic: Str, pkg_count: Int, pkgs: Set, summary: Str).
      #|CompTag(pkg, str_lower(str_trim(tok))) :-
      #|  Comp(pkg, _, raw, _),
      #|  let parts = str_split_set(raw, ","),
      #|  let tok = to_str(parts),
      #|  str_len(tok) > 0.
      #|CompPort(pkg, parse_int(str_trim(p))) :- Comp(pkg, _, _, p).
      #|LicReport(lic, cd, cs, str_concat(lic, str_concat(":", to_str(cd)))) :-
      #|  Comp(_, lic, _, _),
      #|  let cd = agg count_distinct(p) over Comp(p, lic, _, _),
      #|  let cs = agg collect_set(p) over Comp(p, lic, _, _).
    ),
  )

  let sbom =
    #|{
    #|  "components": [
    #|    { "name": "auth-svc", "license": { "id": "Apache-2.0" }, "tags": "prod, edge, prod", "port": " 8080 " },
    #|    { "name": "pay-svc",  "license": { "name": "Apache-2.0" }, "tags": "prod", "port": "9090" },
    #|    { "name": "legacy",   "license": null, "tags": "deprecated", "port": "n/a" },
    #|    null
    #|  ]
    #|}
  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("components"), EachElem],
      rel="Comp",
      cols=[
        Field("name"),
        Coalesce([
          Path(["license", "id"]),
          Path(["license", "name"]),
          Const(Str("NOASSERTION")),
        ]),
        Coalesce([Field("tags"), Const(Str(""))]),
        Coalesce([Field("port"), Const(Str(""))]),
      ],
      optional=true,
    ),
  ])
  // The trailing `null` component is skipped (SkipRule), NOT turned into fabricated defaults!
  assert_eq(eng.load_json_str_shred(sbom, spec), 3)
  ignore(eng.run())

  assert_eq(
    eng.query("CompPort"),
    [[Str("auth-svc"), Int(8080L)], [Str("pay-svc"), Int(9090L)]],
  )
  assert_eq(
    eng.query("LicReport"),
    [
      [
        Str("Apache-2.0"),
        Int(2L),
        Set([Str("auth-svc"), Str("pay-svc")]),
        Str("Apache-2.0:2"),
      ],
      [
        Str("NOASSERTION"),
        Int(1L),
        Set([Str("legacy")]),
        Str("NOASSERTION:1"),
      ],
    ],
  )
  let dag = eng.explain_json_str(
    "LicReport",
    "[\"Apache-2.0\", \"2\", [\"auth-svc\", \"pay-svc\"], \"Apache-2.0:2\"]",
  )
  assert_true(dag is Some(_))
  let dag_s = dag.unwrap().stringify()
  assert_true(dag_s.contains("\"op\":\"count_distinct\""))
  assert_true(dag_s.contains("\"op\":\"collect_set\""))
}

///|
test "stage10 blackbox: agg count_distinct/collect_set stratification E003 & unbound E002" {
  // E003: recursive count_distinct in same stratum rejected
  let rec_cd =
    #|rel A(x: Int, n: Int).
    #|A(x, n) :- A(x, _), let n = agg count_distinct(y) over A(x, y).
  let e_cd = try {
    ignore(@latticelog.validate_program(rec_cd))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_cd, Some(StratificationCycle))

  // E003: recursive collect_set in same stratum rejected
  let rec_cs =
    #|rel A(x: Int, s: Set).
    #|A(x, s) :- A(x, _), let s = agg collect_set(y) over A(x, y).
  let e_cs = try {
    ignore(@latticelog.validate_program(rec_cs))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_cs, Some(StratificationCycle))

  // E002: unbound column variable in count_distinct / collect_set rejected
  for op in ["count_distinct(z)", "collect_set(z)"] {
    let bad_col =
      $|rel A(x: Int, y: Int).
      $|rel B(x: Int, r: Any).
      $|B(x, r) :- A(x, _), let r = agg \{op} over A(x, _).
    let k = try {
      ignore(@latticelog.validate_program(bad_col))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(k, Some(UnboundVariable))
  }

  // E001: 0-arg count_distinct() / collect_set() rejected by parser
  for op in ["count_distinct()", "collect_set()"] {
    let bad_syn =
      $|rel A(x: Int, y: Int).
      $|rel B(x: Int, r: Any).
      $|B(x, r) :- A(x, _), let r = agg \{op} over A(x, _).
    let k = try {
      ignore(@latticelog.validate_program(bad_syn))
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(k, Some(Syntax))
  }
}
