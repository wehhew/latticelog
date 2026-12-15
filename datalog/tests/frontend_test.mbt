///|
fn expect_err(src : String) -> (@dl.ErrorKind, String) {
  try {
    ignore(@dl.validate_program(src))
    (@dl.ErrorKind::Syntax, "UNEXPECTED_OK")
  } catch {
    e => (e.kind(), e.format_diagnostic())
  }
}

///|
fn find_stratum(plan : @dl.PlanSummary, rel : String) -> Int32 {
  for s in plan.strata {
    for r in s.relations {
      if r == rel {
        return s.stratum
      }
    }
  }
  -1
}

///|
test "Stage 3 parser: rel, lat, 0-arity, 0-key, comments, set[], agg, INT64_MIN" {
  let src =
    #|// line comment
    #|/* block comment */
    #|rel Edge(src: Str, dst: Str, w: Int).
    #|rel HasCycle().
    #|lat Dist(src: Str, dst: Str; cost: Min<Int>).
    #|lat Alert(; flag: BoolOr).
    #|lat Reach(node: Str; members: SetUnion).
    #|lat Bounds(v: Str; iv: Interval).
    #|Edge("a", "b", 5).
    #|Edge("b", "c", -9223372036854775808).
    #|HasCycle().
    #|Alert(; true).
    #|Reach("a"; set["a", "b"]).
    #|Bounds("x"; IntervalEmpty).
    #|Dist(x, y; w) :- Edge(x, y, w).
    #|Dist(x, z; d1 + d2) :- Dist(x, y; d1), Edge(y, z, d2).
    #|Alert(; true) :- Dist(x, y; d), d <= 10.
  let summary = @dl.validate_program(src)
  assert_eq(summary.relations.length(), 6)
  assert_eq(summary.fact_count, 6)
  assert_eq(summary.rule_count, 3)
  let edge_s = find_stratum(summary, "Edge")
  let dist_s = find_stratum(summary, "Dist")
  let alert_s = find_stratum(summary, "Alert")
  assert_true(edge_s < dist_s)
  assert_true(dist_s < alert_s)
  assert_true(summary.strata[dist_s].is_recursive)
  assert_false(summary.strata[edge_s].is_recursive)
}

///|
test "Stage 3 syntax: rejects ~, T?, agg count(col), chained comparison, bad body atom expr" {
  let (k1, d1) = expect_err("rel A(x: Int). rel B(x: Int). B(x) :- ~A(x).")
  assert_eq(k1, Syntax)
  assert_true(d1.contains("not Atom(...)"))

  let (k2, d2) = expect_err("rel A(x: Int?).")
  assert_eq(k2, Syntax)
  assert_true(d2.contains("T?"))

  let (k3, d3) = expect_err(
    "rel E(x: Str). rel C(n: Int). C(n) :- let n = agg count(x) over E(x).",
  )
  assert_eq(k3, Syntax)
  assert_true(d3.contains("agg count()"))

  let (k4, _) = expect_err("lat Bad(x: Str, y: Int).")
  assert_eq(k4, Syntax)

  // Audit P1 #3 regression: chained comparison `a < b < c` must fail syntax
  let (k5, _) = expect_err(
    "rel T(a: Int, b: Int, c: Int). rel Out(a: Int). Out(a) :- T(a, b, c), a < b < c.",
  )
  assert_eq(k5, Syntax)

  // Audit P1 #3 regression: complex expression inside body atom reports Syntax, NOT UnknownFunction
  let (k6, d6) = expect_err(
    "rel Edge(a: Int, b: Int). rel Out(a: Int). Out(a) :- Edge(a, b), Edge(a, b + 1).",
  )
  assert_eq(k6, Syntax)
  assert_true(d6.contains("body atom `Edge(...)`"))
}

///|
test "Stage 3 E002 Range Restriction & E003 Stratification" {
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int, y: Int). B(x, y) :- A(x).").0,
    UnboundVariable,
  )
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int). B(x) :- A(x), y > 0.").0,
    UnboundVariable,
  )
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int). B(x) :- not A(x).").0,
    UnboundVariable,
  )
  assert_eq(
    expect_err(
      "rel E(dept: Str, sal: Int). rel S(dept: Str, total: Int). S(d, n) :- let n = agg sum(w) over E(d, w).",
    ).0,
    UnboundVariable,
  )
  assert_eq(
    expect_err(
      "rel D(d: Str). rel E(d: Str, w: Int). rel S(d: Str). S(d) :- D(d), let d = agg count() over E(d, _).",
    ).0,
    UnboundVariable,
  )

  let ok = @dl.validate_program(
    (
      #|rel Dept(d: Str).
      #|rel Emp(d: Str, sal: Int).
      #|rel DeptSum(d: Str, total: Int).
      #|rel TotalEmps(n: Int).
      #|DeptSum(d, s) :- Dept(d), let s = agg sum(w) over Emp(d, w).
      #|TotalEmps(n) :- let n = agg count() over Emp(_, _).
    ),
  )
  assert_eq(ok.rule_count, 2)

  let (k_neg, d_neg) = expect_err(
    (
      #|rel Node(x: Str).
      #|rel P(x: Str).
      #|rel Q(x: Str).
      #|P(x) :- Node(x), not Q(x).
      #|Q(x) :- P(x).
    ),
  )
  assert_eq(k_neg, StratificationCycle)
  assert_true(d_neg.contains("error[E003]"))

  let (k_agg, _) = expect_err(
    (
      #|rel A(x: Int).
      #|A(n) :- let n = agg count() over A(_).
    ),
  )
  assert_eq(k_agg, StratificationCycle)
}

///|
test "Stage 3 E006 Polarity Matrix: legal monotone, top-element, & cross-stratum programs pass" {
  let ok1 = @dl.validate_program(
    (
      #|rel Edge(a: Str, b: Str, w: Int).
      #|lat Dist(a: Str, b: Str; cost: Min<Int>).
      #|rel Far(a: Str, b: Str).
      #|rel HasDist(a: Str, b: Str).
      #|Dist(a, b; w) :- Edge(a, b, w).
      #|Dist(a, c; d1 + d2) :- Dist(a, b; d1), Dist(b, c; d2), d1 <= 100.
      #|Far(a, b) :- Dist(a, b; d), d >= 10.
      #|HasDist(a, b) :- Dist(a, b; _).
    ),
  )
  assert_true(find_stratum(ok1, "Dist") < find_stratum(ok1, "Far"))

  // Two-pass SCC: cross-stratum Min<Int> + Max<Int> does NOT false-positive E006
  let ok2 = @dl.validate_program(
    (
      #|rel E(x: Str, w: Int).
      #|lat Low(x: Str; c: Min<Int>).
      #|lat High(x: Str; c: Max<Int>).
      #|Low(x; w) :- E(x, w).
      #|High(x; w) :- E(x, w).
      #|High(x; a + b) :- Low(x; a), High(x; b), b >= 0.
    ),
  )
  assert_true(find_stratum(ok2, "Low") < find_stratum(ok2, "High"))

  // Valid top-element checks (`BoolOr == true`, `BoolAnd == false`, `Flat == Top`), Interval, SetUnion
  let ok3 = @dl.validate_program(
    (
      #|lat OrL(x: Str; b: BoolOr).
      #|lat AndL(x: Str; b: BoolAnd).
      #|lat ConstL(x: Str; f: Flat<Bool>).
      #|lat Iv(x: Str; v: Interval).
      #|lat Reach(x: Str; s: SetUnion).
      #|OrL(x; true) :- OrL(x; b), b == true.
      #|AndL(x; false) :- AndL(x; b), b == false.
      #|ConstL(x; Top) :- ConstL(x; f), f == Top.
      #|Iv(x; iv_add(a, iv(1, 1))) :- Iv(x; a), iv_lo(a) <= 0, iv_hi(a) >= 10.
      #|Reach(x; union(s, set["z"])) :- Reach(x; s), "a" in s, size(s) >= 3.
    ),
  )
  assert_eq(ok3.rule_count, 5)
}

///|
test "Stage 3 E006 Polarity Matrix & Audit P0 regressions" {
  // Audit P0 #1 regression: Flat<Bool> `v == true` MUST be rejected as E006!
  let (k_flat_bool, _) = expect_err(
    (
      #|lat F(k: Str; v: Flat<Bool>).
      #|F(k; Top) :- F(k; v), v == true.
    ),
  )
  assert_eq(k_flat_bool, NonMonotoneLatticeRead)

  // Audit P0 #1 regression: BoolOr `b == false` and BoolAnd `b == true` MUST be E006!
  assert_eq(
    expect_err("lat B(k: Str; v: BoolOr). B(k; true) :- B(k; v), v == false.").0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err("lat B(k: Str; v: BoolAnd). B(k; false) :- B(k; v), v == true.").0,
    NonMonotoneLatticeRead,
  )

  // Audit P0 #2 regression: out-of-order `not Foo(k)` BEFORE `let k = d + 1` MUST be E006!
  let (k_order_neg, _) = expect_err(
    (
      #|rel Foo(x: Int).
      #|lat Dist(a: Str; d: Min<Int>).
      #|Dist(a; d) :- Dist(a; d), not Foo(k), let k = d + 1.
    ),
  )
  assert_eq(k_order_neg, NonMonotoneLatticeRead)

  // Audit P0 #2 regression: `AggBind.atom.lat_val` referencing active lattice var MUST be E006!
  let (k_agg_lat, _) = expect_err(
    (
      #|lat Other(x: Str; c: Min<Int>).
      #|lat Dist(a: Str; d: Min<Int>).
      #|Dist(a; d) :- Dist(a; d), let n = agg count() over Other(a; d), n >= 0.
    ),
  )
  assert_eq(k_agg_lat, NonMonotoneLatticeRead)

  // Core E006 negative matrix
  assert_eq(
    expect_err(
      "rel Edge(a: Str, b: Str, w: Int). lat Dist(a: Str, b: Str; cost: Min<Int>). Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "rel Edge(a: Str, b: Str, w: Int). lat Longest(a: Str, b: Str; cost: Max<Int>). Longest(a, c; d + w) :- Longest(a, b; d), Edge(b, c, w), d <= 10.",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err("lat Dist(a: Str; cost: Min<Int>). Dist(a; -d) :- Dist(a; d).").0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Dist(a: Str; cost: Min<Int>). Dist(a; 100 - d) :- Dist(a; d).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "rel Edge(a: Str, b: Str, w: Int). lat Dist(a: Str; cost: Min<Int>). Dist(b; d * w) :- Dist(a; d), Edge(a, b, w).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Dist(a: Str; cost: Min<Int>). Dist(a; d / 2) :- Dist(a; d).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Dist(a: Str; cost: Min<Int>). Dist(a; d % 2) :- Dist(a; d).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err("lat Dist(a: Int; cost: Min<Int>). Dist(d; d) :- Dist(a; d).").0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "rel Lookup(k: Int, b: Str). lat Dist(a: Str; cost: Min<Int>). Dist(b; d + 1) :- Dist(a; d), Lookup(d, b).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err("lat Dist(a: Str; cost: Min<Int>). Dist(a; 4) :- Dist(a; 5).").0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat A(x: Str; c: Min<Int>). lat B(x: Str; c: Min<Int>). A(x; d) :- A(x; d), B(x; d). B(x; d) :- A(x; d).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Lo(x: Str; c: Min<Int>). lat Hi(x: Str; c: Max<Int>). Lo(x; a + b) :- Lo(x; a), Hi(x; b). Hi(x; b + 1) :- Lo(x; _), Hi(x; b).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Lo(x: Str; c: Min<Int>). lat Hi(x: Str; c: Max<Int>). Hi(x; a) :- Lo(x; a). Lo(x; b) :- Hi(x; b).",
    ).0,
    NonMonotoneLatticeRead,
  )
}

///|
test "Stage 3 Audit P1 #4 regression: static ColType checks on facts and rule heads" {
  // Ground fact key type mismatch
  assert_eq(
    expect_err(
      "rel Edge(a: Str, b: Str, w: Int). Edge(\"a\", \"b\", \"oops\").",
    ).0,
    TypeMismatch,
  )
  // Ground fact lattice value type mismatch
  assert_eq(
    expect_err("lat Dist(a: Str; c: Min<Int>). Dist(\"a\"; \"oops\").").0,
    TypeMismatch,
  )
  // `Top` only valid on `Flat<T>`
  assert_eq(
    expect_err("lat Dist(a: Str; c: Min<Int>). Dist(\"a\"; Top).").0,
    TypeMismatch,
  )
  // Rule head column type mismatch
  assert_eq(
    expect_err("rel Src(s: Str). rel Dst(n: Int). Dst(s) :- Src(s).").0,
    TypeMismatch,
  )
  // `Any` column accepts any type
  let ok = @dl.validate_program(
    "rel Bag(k: Str, v: Any). Bag(\"a\", 1). Bag(\"b\", \"two\").",
  )
  assert_eq(ok.fact_count, 2)
}

///|
test "Stage 3 diagnostics & Unicode surrogate pair escape" {
  let (k1, d1) = expect_err("rel Edge(a: Str, b: Str). Edgs(\"a\", \"b\").")
  assert_eq(k1, UnknownRelation)
  assert_true(d1.contains("did you mean `Edge`?"))

  let (k2, d2) = expect_err(
    "rel A(x: Int). rel B(x: Int). B(y) :- A(x), let y = abss(x).",
  )
  assert_eq(k2, UnknownFunction)
  assert_true(d2.contains("did you mean `abs`?"))

  // Audit P2 regression: UTF-16 surrogate pair escape `\uD83D\uDE00` in DSL string
  let ok = @dl.validate_program("rel Tag(s: Str). Tag(\"\\uD83D\\uDE00\").")
  assert_eq(ok.fact_count, 1)
}
