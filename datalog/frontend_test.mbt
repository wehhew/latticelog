///|
fn expect_err(src : String) -> (@latticelog.ErrorKind, String) {
  try {
    ignore(@latticelog.validate_program(src))
    (Syntax, "UNEXPECTED_OK")
  } catch {
    e => (e.kind(), e.format_diagnostic())
  }
}

///|
fn find_stratum(plan : @latticelog.PlanSummary, rel : String) -> Int32 {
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
  let summary = @latticelog.validate_program(src)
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
test "Stage 3 syntax & Phase A parser hardening: ~, T?, agg count(col), not vs !, depth, INT64_MIN+" {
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

  assert_eq(expect_err("lat Bad(x: Str, y: Int).").0, Syntax)
  assert_eq(
    expect_err(
      "rel T(a: Int, b: Int, c: Int). rel Out(a: Int). Out(a) :- T(a, b, c), a < b < c.",
    ).0,
    Syntax,
  )
  let (k6, d6) = expect_err(
    "rel Edge(a: Int, b: Int). rel Out(a: Int). Out(a) :- Edge(a, b), Edge(a, b + 1).",
  )
  assert_eq(k6, Syntax)
  assert_true(d6.contains("body atom `Edge(...)`"))

  // Phase A: `not` cannot enter expressions / `||`, and `not (...)` is rejected
  assert_eq(
    expect_err(
      "rel A(x: Int). rel B(x: Int). B(x) :- A(x), (not A(x) || x > 0).",
    ).0,
    Syntax,
  )
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int). B(x) :- A(x), not (x > 0).").0,
    Syntax,
  )
  // `not builtin_fn(...)` gives explicit hint to use `!`
  let (k_neg_fn, d_neg_fn) = expect_err(
    "lat F(x: Str; v: Flat<Int>). rel Out(x: Str). Out(x) :- F(x; v), not is_top(v).",
  )
  assert_eq(k_neg_fn, UnknownRelation)
  assert_true(d_neg_fn.contains("!is_top"))

  // Phase A: positive 9223372036854775808 in atom pattern raises IntegerOverflow
  assert_eq(
    expect_err(
      "rel A(x: Int). rel B(x: Int). B(x) :- A(x), A(9223372036854775808).",
    ).0,
    IntegerOverflow,
  )

  // Phase A: parse_unary depth guard prevents stack overflow on long unary chains
  let minuses = String::make(300, '-')
  assert_eq(expect_err("rel A(x: Int). A(\{minuses}1).").0, Syntax)
}

///|
test "Stage 3.5 declarations: duplicate columns & built-in function name collisions rejected" {
  assert_eq(expect_err("rel Dup(a: Int, a: Str).").0, DuplicateDeclaration)
  assert_eq(expect_err("lat Dup(v: Int; v: Min<Int>).").0, DuplicateDeclaration)
  assert_eq(expect_err("rel abs(x: Int).").0, DuplicateDeclaration)
  assert_eq(
    expect_err("lat iv_lo_le(x: Int; v: BoolOr).").0,
    DuplicateDeclaration,
  )
}

///|
test "Stage 3.5 E002 Range Restriction, acyclic let DAG, let-as-agg-group-by, & E003" {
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

  // Phase A: acyclic `let` DAG resolves in reverse order; cyclic `let` rejected
  let ok_dag = @latticelog.validate_program(
    (
      #|rel A(x: Int).
      #|rel Out(x: Int, z: Int).
      #|Out(x, c) :- A(x), let c = b + 1, let b = a * 2, let a = x + 3.
    ),
  )
  assert_eq(ok_dag.rule_count, 1)

  assert_eq(
    expect_err(
      "rel A(x: Int). rel Out(x: Int). Out(a) :- A(x), let a = b + 1, let b = a + 1.",
    ).0,
    UnboundVariable,
  )

  // Phase A: Discrete `let` unified with PosAtom (CheckLetEq) & `let`-bound var as AggBind group-by key
  let ok_let_agg = @latticelog.validate_program(
    (
      #|rel Node(x: Int).
      #|rel Edge(a: Int, b: Int).
      #|rel Out(x: Int, n: Int).
      #|Out(x, n) :- Node(x), let y = x + 1, Edge(x, y), let n = agg count() over Edge(y, _), let m = n + 1, m > 0.
    ),
  )
  assert_eq(ok_let_agg.rule_count, 1)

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

  assert_eq(
    expect_err("rel A(x: Int). A(n) :- let n = agg count() over A(_).").0,
    StratificationCycle,
  )
}

///|
test "Stage 3.5 E006 ValTone: legal monotone, BoolAnd !b, Interval predicates, Flat lifting" {
  let ok1 = @latticelog.validate_program(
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
  let ok2 = @latticelog.validate_program(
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

  // Same-SCC valid: BoolOr (`b`, `b == true`), BoolAnd (`!b`, `b == false`),
  // Flat (`f == Top`, `is_top(f)`, implicit Scalar->Flat lifting in head/fact/flat_add),
  // Interval (`iv_lo_le`, `iv_hi_ge`, `iv_contains`, `iv_not_empty`, `iv_add`),
  // SetUnion (`x in s`, `size(s) >= 3`).
  let ok3 = @latticelog.validate_program(
    (
      #|lat OrL(x: Str; b: BoolOr).
      #|lat AndL(x: Str; b: BoolAnd).
      #|lat ConstB(x: Str; f: Flat<Bool>).
      #|lat ConstI(x: Str; f: Flat<Int>).
      #|lat Iv(x: Str; v: Interval).
      #|lat Reach(x: Str; s: SetUnion).
      #|ConstI("x"; 42).
      #|OrL(x; true) :- OrL(x; b), b.
      #|AndL(x; false) :- AndL(x; b), !b.
      #|AndL(x; false) :- AndL(x; b), b == false.
      #|ConstB(x; Top) :- ConstB(x; f), f == Top.
      #|ConstI(x; flat_add(f, 1)) :- ConstI(x; f).
      #|Iv(x; iv_add(a, iv(1, 1))) :- Iv(x; a), iv_lo_le(a, 0), iv_hi_ge(a, 10), iv_contains(a, 5), iv_not_empty(a).
      #|Reach(x; union(s, set["z"])) :- Reach(x; s), "a" in s, size(s) >= 3.
    ),
  )
  assert_eq(ok3.rule_count, 7)

  // Cross-stratum Discrete-only built-ins: iv_lo, iv_hi, iv_is_empty, iv_is_bounded, flat, flat_unwrap
  let ok4 = @latticelog.validate_program(
    (
      #|lat Iv(x: Str; v: Interval).
      #|lat ConstI(x: Str; f: Flat<Int>).
      #|rel Summary(x: Str, lo: Int, hi: Int).
      #|rel Exact(x: Str, v: Int).
      #|lat ReFlat(x: Str; f: Flat<Int>).
      #|Summary(x, iv_lo(a), iv_hi(a)) :- Iv(x; a), !iv_is_empty(a), iv_is_bounded(a).
      #|Exact(x, flat_unwrap(f)) :- ConstI(x; f).
      #|ReFlat(x; flat(v)) :- Exact(x, v).
    ),
  )
  assert_true(find_stratum(ok4, "Iv") < find_stratum(ok4, "Summary"))
  assert_true(find_stratum(ok4, "ConstI") < find_stratum(ok4, "Exact"))
}

///|
test "Stage 3.5 E006 ValTone negative matrix: bare BoolAnd, iv_lo/hi/is_empty/flat_unwrap, lat_val let escape" {
  // Bare BoolAnd filter MUST be rejected as E006!
  assert_eq(
    expect_err("lat B(k: Str; v: BoolAnd). B(k; false) :- B(k; v), v.").0,
    NonMonotoneLatticeRead,
  )
  // Flat<Bool> `v == true` rejected
  assert_eq(
    expect_err("lat F(k: Str; v: Flat<Bool>). F(k; Top) :- F(k; v), v == true.").0,
    NonMonotoneLatticeRead,
  )
  // Discrete-only interval/flat fns inside same SCC MUST be E006
  assert_eq(
    expect_err(
      "lat Iv(x: Str; v: Interval). Iv(x; a) :- Iv(x; a), iv_lo(a) <= 0.",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Iv(x: Str; v: Interval). Iv(x; a) :- Iv(x; a), iv_hi(a) >= 10.",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Iv(x: Str; v: Interval). Iv(x; a) :- Iv(x; a), iv_is_empty(a).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Iv(x: Str; v: Interval). Iv(x; a) :- Iv(x; a), iv_is_bounded(a).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat F(x: Str; v: Flat<Int>). F(x; flat(flat_unwrap(v))) :- F(x; v).",
    ).0,
    NonMonotoneLatticeRead,
  )
  // check.mbt:906 fix: `let`-aliased non-discrete var matched in another atom's `lat_val` -> E006!
  assert_eq(
    expect_err(
      "lat Dist(a: Str; d: Min<Int>). Dist(a; d) :- Dist(a; d), let k = d + 1, Dist(a; k).",
    ).0,
    NonMonotoneLatticeRead,
  )
  // Out-of-order `not Foo(k)` before `let k = d + 1` -> E006
  assert_eq(
    expect_err(
      "rel Foo(x: Int). lat Dist(a: Str; d: Min<Int>). Dist(a; d) :- Dist(a; d), not Foo(k), let k = d + 1.",
    ).0,
    NonMonotoneLatticeRead,
  )
  // AggBind `atom.lat_val` referencing active lattice var -> E006
  assert_eq(
    expect_err(
      "lat Other(x: Str; c: Min<Int>). lat Dist(a: Str; d: Min<Int>). Dist(a; d) :- Dist(a; d), let n = agg count() over Other(a; d), n >= 0.",
    ).0,
    NonMonotoneLatticeRead,
  )
  // Core E006 negative checks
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
    expect_err(
      "lat Lo(x: Str; c: Min<Int>). lat Hi(x: Str; c: Max<Int>). Lo(x; a + b) :- Lo(x; a), Hi(x; b). Hi(x; b + 1) :- Lo(x; _), Hi(x; b).",
    ).0,
    NonMonotoneLatticeRead,
  )
}

///|
test "Stage 3.5 order-independent two-pass type unification & polymorphic numeric fns" {
  // Body pattern literal mismatch
  assert_eq(
    expect_err(
      "rel Edge(a: Str, b: Str, w: Int). rel Out(a: Str). Out(a) :- Edge(a, 123, _).",
    ).0,
    TypeMismatch,
  )
  // Cross-atom join variable mismatch (Int vs Str)
  assert_eq(
    expect_err(
      "rel A(x: Int). rel B(x: Str). rel C(x: Int). C(x) :- A(x), B(x).",
    ).0,
    TypeMismatch,
  )
  // Operator mismatch (Int + Float) & non-Bool filter
  assert_eq(
    expect_err(
      "rel A(x: Int, y: Float). rel B(x: Int). B(x) :- A(x, y), x + y > 0.",
    ).0,
    TypeMismatch,
  )
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int). B(x) :- A(x), x + 1.").0,
    TypeMismatch,
  )
  // Built-in argument mismatch
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int). B(size(x)) :- A(x).").0,
    TypeMismatch,
  )
  // `Top` compared with non-Flat Int -> TypeMismatch
  assert_eq(
    expect_err("rel A(x: Int). rel B(x: Int). B(x) :- A(x), x == Top.").0,
    TypeMismatch,
  )
  // Ground fact & head mismatches
  assert_eq(
    expect_err(
      "rel Edge(a: Str, b: Str, w: Int). Edge(\"a\", \"b\", \"oops\").",
    ).0,
    TypeMismatch,
  )
  assert_eq(
    expect_err("lat Dist(a: Str; c: Min<Int>). Dist(\"a\"; Top).").0,
    TypeMismatch,
  )
  // Polymorphic abs / min_val / max_val on both Int and Float
  let ok_poly = @latticelog.validate_program(
    (
      #|rel I(a: Int, b: Int).
      #|rel F(a: Float, b: Float).
      #|rel OutI(x: Int).
      #|rel OutF(x: Float).
      #|OutI(min_val(abs(a), max_val(a, b))) :- I(a, b).
      #|OutF(min_val(abs(a), max_val(a, b))) :- F(a, b).
    ),
  )
  assert_eq(ok_poly.rule_count, 2)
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

  let ok = @latticelog.validate_program(
    "rel Tag(s: Str). Tag(\"\\uD83D\\uDE00\").",
  )
  assert_eq(ok.fact_count, 1)
}
