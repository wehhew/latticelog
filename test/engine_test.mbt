///|
/// Stage 4 Blackbox Public API Test Suite (`test/engine_test.mbt`).
/// Strictly exercises only exported symbols from `wehhew/latticelog`'s frozen `.mbti`.

///|
#derive(Eq, @debug.Debug)
struct TypedRecord {
  id : Int32
  big_id : Int64
  score : Double
  active : Bool
  label : String
  is_top : Bool
}

///|
impl @latticelog.FromRow for TypedRecord with fn from_row(rv) {
  {
    id: rv.get_int32(0),
    big_id: rv.get_int64(1),
    score: rv.get_float(2),
    active: rv.get_bool(3),
    label: rv.get_str(4),
    is_top: rv.is_top(5),
  }
}

///|
/// Verifies all 8 approved Golden Samples end-to-end through the public `Engine` API.
test "Blackbox Golden 1-8 end-to-end via public Engine API" {
  // Golden 1: Cyclic SSSP (Min<Int>) + Multi-hop
  let g1 = @latticelog.Engine::new()
  g1.load_program(
    (
      #|rel Edge(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; c: Min<Int>).
      #|Edge("a", "b", 4). Edge("b", "c", 2). Edge("a", "c", 10). Edge("c", "a", 1).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
    ),
  )
  let s1 = g1.run()
  assert_true(s1.iterations() >= 2)
  assert_eq(g1.query("Dist"), [
    [Str("a"), Str("a"), Int(7L)],
    [Str("a"), Str("b"), Int(4L)],
    [Str("a"), Str("c"), Int(6L)],
    [Str("b"), Str("a"), Int(3L)],
    [Str("b"), Str("b"), Int(7L)],
    [Str("b"), Str("c"), Int(2L)],
    [Str("c"), Str("a"), Int(1L)],
    [Str("c"), Str("b"), Int(5L)],
    [Str("c"), Str("c"), Int(7L)],
  ])

  // Golden 2: Stratified negation + chained aggregates (`Node(4)` produces Isolated(4))
  let g2 = @latticelog.Engine::new()
  g2.load_program(
    (
      #|rel Node(x: Int).
      #|rel Edge(u: Int, v: Int).
      #|rel Isolated(x: Int).
      #|rel DegChain(x: Int, d: Int, d2: Int).
      #|Node(1). Node(2). Node(3). Node(4).
      #|Edge(1, 2). Edge(1, 3). Edge(2, 3).
      #|Isolated(x) :- Node(x), not Edge(x, _), not Edge(_, x).
      #|DegChain(x, d, d2) :- Node(x), let d = agg count() over Edge(x, _), let d2 = agg count() over Edge(d, _).
    ),
  )
  ignore(g2.run())
  assert_eq(g2.query("Isolated"), [[Int(4L)]])
  assert_eq(g2.query("DegChain"), [
    [Int(1L), Int(2L), Int(1L)],
    [Int(2L), Int(1L), Int(2L)],
    [Int(3L), Int(0L), Int(0L)],
    [Int(4L), Int(0L), Int(0L)],
  ])

  // Golden 3: Interval widening (widen_delay = 2)
  let g3 = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=2),
  )
  g3.load_program(
    (
      #|lat Iv(k: Str; r: Interval).
      #|Iv("x"; iv(0, 0)).
      #|Iv("x"; iv_add(r, iv(1, 1))) :- Iv("x"; r).
    ),
  )
  let s3 = g3.run()
  assert_true(s3.widening_applied() > 0)
  assert_eq(g3.query("Iv"), [[Str("x"), Interval(lo=Some(0L), hi=None)]])

  // Golden 4: Flat<Int> constant propagation + `flat_mul(Top, 0) == 0` + `flat_unwrap`
  let g4 = @latticelog.Engine::new()
  g4.load_program(
    (
      #|lat C(v: Str; c: Flat<Int>).
      #|rel Known(v: Str, n: Int).
      #|C("a"; 7). C("b"; 1). C("b"; 2).
      #|C("z"; flat_mul(cb, 0)) :- C("b"; cb).
      #|C("p"; flat_mul(cb, 3)) :- C("b"; cb).
      #|Known(v, flat_unwrap(c)) :- C(v; c).
    ),
  )
  ignore(g4.run())
  assert_eq(g4.query("C"), [
    [Str("a"), Int(7L)],
    [Str("b"), Top],
    [Str("p"), Top],
    [Str("z"), Int(0L)],
  ])
  assert_eq(g4.query("Known"), [[Str("a"), Int(7L)], [Str("z"), Int(0L)]])

  // Golden 5: Kleene 3VL `Skip` (`Skip || true == true`, `!Skip == Skip`, `FactStmt` `Skip`)
  let g5 = @latticelog.Engine::new()
  g5.load_program(
    (
      #|lat F(k: Str; v: Flat<Int>).
      #|lat G(k: Str; v: Flat<Int>).
      #|rel OrKeep(k: Str).
      #|rel NotDrop(k: Str).
      #|rel FactSkip(k: Str, n: Int).
      #|F("k1"; Top). G("k1"; 20).
      #|F("k2"; 20). G("k2"; Top).
      #|F("k3"; Top). G("k3"; 5).
      #|FactSkip("dropped", flat_unwrap(Top)).
      #|FactSkip("kept", 42).
      #|OrKeep(k) :- F(k; f), G(k; g), (flat_unwrap(f) > 10 || flat_unwrap(g) > 10).
      #|NotDrop(k) :- F(k; f), !(flat_unwrap(f) == 5).
    ),
  )
  ignore(g5.run())
  assert_eq(g5.query("OrKeep"), [[Str("k1")], [Str("k2")]])
  assert_eq(g5.query("NotDrop"), [[Str("k2")]])
  assert_eq(g5.query("FactSkip"), [[Str("kept"), Int(42L)]])

  // Golden 6: `ColType::Any` empty `agg sum` (`Int(0)`) + 128-bit `[MIN,MIN,MAX,MAX] -> -2L`
  let g6 = @latticelog.Engine::new()
  g6.load_program(
    (
      #|rel Group(g: Str).
      #|rel Raw(g: Str, v: Any).
      #|rel Big(k: Int, v: Int).
      #|rel AnySum(g: Str, s: Any).
      #|rel ExactSum(s: Int).
      #|Group("empty"). Group("nums").
      #|Raw("nums", 10). Raw("nums", 20).
      #|Big(1, -9223372036854775808). Big(2, -9223372036854775808).
      #|Big(3, 9223372036854775807). Big(4, 9223372036854775807).
      #|AnySum(g, s) :- Group(g), let s = agg sum(v) over Raw(g, v).
      #|ExactSum(s) :- let s = agg sum(v) over Big(_, v).
    ),
  )
  ignore(g6.run())
  assert_eq(g6.query("AnySum"), [
    [Str("empty"), Int(0L)],
    [Str("nums"), Int(30L)],
  ])
  assert_eq(g6.query("ExactSum"), [[Int(-2L)]])

  // Golden 7: `LatTable` exact `(key, val)` retract + 0-arity `rel` & 0-key `lat`
  let g7 = @latticelog.Engine::new()
  g7.load_program(
    (
      #|rel HasAlert().
      #|lat Alert(; flag: BoolOr).
      #|lat Cost(k: Str; c: Min<Int>).
      #|Alert(; false).
      #|Alert(; true) :- Cost(_; c), c <= 5.
      #|HasAlert() :- Alert(; true).
    ),
  )
  assert_true(g7.add_fact("Cost", [Str("a"), Int(10L)]))
  assert_true(g7.add_fact("Cost", [Str("a"), Int(5L)]))
  ignore(g7.run())
  assert_eq(g7.query("Cost"), [[Str("a"), Int(5L)]])
  assert_eq(g7.query("HasAlert"), [[]])
  assert_true(g7.retract("Cost", [Str("a"), Int(5L)]))
  ignore(g7.run())
  assert_eq(g7.query("Cost"), [[Str("a"), Int(10L)]])
  assert_eq(g7.query("HasAlert"), [])
  assert_eq(g7.query("Alert"), [[Bool(false)]])

  // Golden 8: Custom threshold-widening lattice + UTF-16 `str_len("😀") == 2`
  let g8 = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=1),
  )
  let to_iv = fn(
    v : @latticelog.Value,
  ) -> @lattice.Interval raise @latticelog.DatalogError {
    match v {
      IntervalEmpty => @lattice.Interval::empty()
      Interval(lo~, hi~) => @lattice.Interval::range(lo~, hi~)
      _ => raise @latticelog.DatalogError::type_mismatch("expected Interval")
    }
  }
  let from_iv = fn(iv : @lattice.Interval) -> @latticelog.Value {
    match iv {
      Bottom | Empty => IntervalEmpty
      Range(lo~, hi~) => Interval(lo~, hi~)
    }
  }
  g8.register_lattice(
    "ThreshIv",
    @latticelog.LatticeOps::new(
      join=(a, b) => from_iv(@lattice.Lattice::join(to_iv(a), to_iv(b))),
      widen=(old, joined) => {
        match joined {
          Interval(lo=Some(l), hi=Some(h)) if h - l > 10L =>
            Interval(lo=None, hi=None)
          _ =>
            from_iv(@lattice.WideningLattice::widen(to_iv(old), to_iv(joined)))
        }
      },
    ),
  )
  g8.register_fn("thresh_iv", 2, args => {
    match (args[0], args[1]) {
      (Int(lo), Int(hi)) => Interval(lo=Some(lo), hi=Some(hi))
      _ => raise @latticelog.DatalogError::type_mismatch("int")
    }
  })
  g8.register_fn("thresh_add", 2, is_monotone=true, args => {
    match args[1] {
      Int(d) => from_iv(to_iv(args[0]).add(@lattice.Interval::point(d)))
      _ => raise @latticelog.DatalogError::type_mismatch("int")
    }
  })
  g8.load_program(
    (
      #|rel Txt(s: Str).
      #|rel Len(s: Str, n: Int).
      #|lat T(k: Str; v: ThreshIv).
      #|Txt("😀"). Txt("abc").
      #|Len(s, str_len(s)) :- Txt(s).
      #|T("x"; thresh_iv(0, 4)).
      #|T("x"; thresh_add(v, 4)) :- T("x"; v).
    ),
  )
  ignore(g8.run())
  assert_eq(g8.query("T"), [[Str("x"), Interval(lo=None, hi=None)]])
  assert_eq(g8.query("Len"), [[Str("abc"), Int(3L)], [Str("😀"), Int(2L)]])
}

///|
/// Verifies `RowView`, `FromRow` mixed Int32/Int64 typed decoding, `DecodeError` range guards,
/// and escape safety across `clear_derived()` & `reset()`.
test "Blackbox RowView + FromRow typed querying & escape safety" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|lat Rec(id: Int, big: Int, score: Float, active: Bool, label: Str; flat_v: Flat<Int>).
      #|Rec(42, 5000000000, 3.25, true, "alpha"; 1).
      #|Rec(42, 5000000000, 3.25, true, "alpha"; 2).
      #|Rec(7, -9000000000, 0.5, false, "beta"; 99).
    ),
  )
  ignore(eng.run())
  let typed : Array[TypedRecord] = eng.query_typed_rows("Rec")
  assert_eq(typed, [
    {
      id: 7,
      big_id: -9000000000L,
      score: 0.5,
      active: false,
      label: "beta",
      is_top: false,
    },
    {
      id: 42,
      big_id: 5000000000L,
      score: 3.25,
      active: true,
      label: "alpha",
      is_top: true,
    },
  ])

  // Inspect col_index, get_int32 overflow guard, out-of-bounds DecodeError, & escape safety
  let saved : Array[@latticelog.RowView] = []
  eng.query_rows("Rec", rv => saved.push(rv))
  assert_eq(saved.length(), 2)
  assert_eq(saved[0].len(), 6)
  assert_eq(saved[0].col_index("big"), Some(1))
  assert_eq(saved[0].col_index("flat_v"), Some(5))
  assert_eq(saved[0].col_index("missing"), None)

  let i32_ov = try {
    ignore(saved[1].get_int32(1)) // 5_000_000_000L > INT32_MAX
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(i32_ov, Some(DecodeError))

  let oob = try {
    ignore(saved[0].get_value(99))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(oob, Some(DecodeError))

  eng.clear_derived()
  assert_eq(saved[1].get_str(4), "alpha")
  assert_eq(saved[1].get_int64(1), 5000000000L)
  assert_eq(saved[1].to_values().length(), 6)

  eng.reset()
  assert_eq(saved[0].get_str(4), "beta")
  assert_eq(saved[0].get_value(5), Int(99L))
}

///|
/// Deterministic 4-target bit-identity snapshot checking both queried outputs AND `RunStats`
/// (`iterations`, `total_facts`, `widening_applied`, `strata_evaluated`) identically across
/// `wasm-gc`, `wasm`, `js`, and `native`.
test "Blackbox 4-target deterministic output & RunStats snapshot" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=2),
  )
  eng.load_program(
    (
      #|rel Edge(u: Int, v: Int, w: Int).
      #|lat Dist(u: Int, v: Int; c: Min<Int>).
      #|lat Iv(u: Int; r: Interval).
      #|rel Summary(u: Int, deg: Int, is_bnd: Bool).
      #|Edge(0, 1, 2). Edge(1, 2, 3). Edge(2, 0, 4). Edge(0, 2, 10).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
      #|Iv(0; iv(0, 0)).
      #|Iv(v; iv_add(r, iv(1, 2))) :- Iv(u; r), Edge(u, v, _).
      #|Summary(u, deg, iv_is_bounded(r)) :- Iv(u; r), let deg = agg count() over Dist(u, _; _).
    ),
  )
  let st = eng.run()
  assert_eq(st.total_facts(), 19) // 4 Edge + 9 Dist + 3 Iv + 3 Summary
  // Iv(0) and Iv(2) undergo strict widening (`final != joined`); Iv(1) inherits [1, +inf] via join (no-op widen)
  assert_eq(st.widening_applied(), 2)
  assert_eq(st.strata_evaluated(), 3) // Dist, Iv, Summary
  assert_eq(st.iterations(), 11)
  assert_eq(eng.query("Summary"), [
    [Int(0L), Int(3L), Bool(false)],
    [Int(1L), Int(3L), Bool(false)],
    [Int(2L), Int(3L), Bool(false)],
  ])
  assert_eq(eng.query("Dist")[2], [Int(0L), Int(2L), Int(5L)])
}
