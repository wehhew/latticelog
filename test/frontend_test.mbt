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
  assert_true(d1.contains("operator `~` is not supported"))
  assert_false(d1.contains("v0.1"))

  let (k2, d2) = expect_err("rel A(x: Int?).")
  assert_eq(k2, Syntax)
  assert_true(d2.contains("T?"))
  assert_true(d2.contains("nullable types (`T?`) are not supported"))
  assert_false(d2.contains("v0.1"))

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

///|
test "Issue #1 P0: `let d = <discrete>` unified with same-SCC lattice var rejected across all lattice families" {
  // 1) Same-SCC Min<Int> discrete CheckLetEq
  assert_eq(
    expect_err(
      "lat Dist(k: Str; d: Min<Int>). Dist(k; 0) :- Dist(k; d), let d = 10.",
    ).0,
    NonMonotoneLatticeRead,
  )
  // 2) Full tone-wipeout repro (Pass B / C / D bypass)
  assert_eq(
    expect_err(
      (
        #|rel Keys(x: Int).
        #|lat Dist(k: Str; d: Min<Int>).
        #|Dist(k; -d) :- Dist(k; d), Keys(d), not Keys(d), d >= 10, let d = 5.
      ),
    ).0,
    NonMonotoneLatticeRead,
  )
  // 3) Cross-relation mutual recursion must label Strict E006 edge
  assert_eq(
    expect_err(
      (
        #|lat Dist(k: Str; d: Min<Int>).
        #|rel Out(k: Str).
        #|Out(k) :- Dist(k; d), let d = 5.
        #|Dist(k; 1) :- Out(k).
      ),
    ).0,
    NonMonotoneLatticeRead,
  )
  // 4) All remaining lattice families: BoolOr, SetUnion, Flat<Int>, Interval
  assert_eq(
    expect_err(
      "lat B(k: Str; b: BoolOr). B(k; true) :- B(k; b), let b = false.",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat S(k: Str; s: SetUnion). S(k; set[\"x\"]) :- S(k; s), let s = set[].",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat F(k: Str; f: Flat<Int>). F(k; flat(flat_unwrap(f))) :- F(k; f), let f = Top.",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Iv(k: Str; a: Interval). Iv(k; iv_point(iv_lo(a))) :- Iv(k; a), let a = iv(0, 10).",
    ).0,
    NonMonotoneLatticeRead,
  )
  // Positive control: cross-stratum CheckLetEq on lattice var (no back-edge) stays valid
  let ok = @latticelog.validate_program(
    (
      #|lat Dist(k: Str; d: Min<Int>).
      #|rel Out(k: Str).
      #|Out(k) :- Dist(k; d), let d = 5.
    ),
  )
  assert_true(find_stratum(ok, "Dist") < find_stratum(ok, "Out"))
}

///|
test "Issue #1 P1 #2: `0 * <NonMono>` rejected as E006 while `0 * Mono` stays Mono" {
  assert_eq(
    expect_err(
      "lat F(k: Str; f: Flat<Int>). F(k; 0 * flat_unwrap(f)) :- F(k; f).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Iv(k: Str; a: Interval). Iv(k; iv_point(0 * iv_lo(a))) :- Iv(k; a).",
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      "lat Dist(k: Str; d: Min<Int>). Dist(k; 0 * (1 / d)) :- Dist(k; d).",
    ).0,
    NonMonotoneLatticeRead,
  )
  // `0 * d` must NOT degrade to Discrete and escape into key column
  assert_eq(
    expect_err("lat Dist(k: Int; d: Min<Int>). Dist(0 * d; d) :- Dist(k; d).").0,
    NonMonotoneLatticeRead,
  )
  // `0 * (d + 1)` preserves Mono(MinInt) and stays legal in a Min<Int> head
  let ok = @latticelog.validate_program(
    "lat Dist(k: Str; d: Min<Int>). Dist(k; 0 * (d + 1)) :- Dist(k; d).",
  )
  assert_eq(ok.rule_count, 1)
}

///|
test "Issue #1 P1 #3 & #4 + P2 #3: AggBind repeated-var unification, chained agg/let DAG, and Top symmetry" {
  // P1 #3: Repeated inner variable type mismatches inside AggBind
  assert_eq(
    expect_err(
      "rel E(a: Str, b: Int). rel Out(s: Int). Out(s) :- let s = agg sum(w) over E(w, w).",
    ).0,
    TypeMismatch,
  )
  assert_eq(
    expect_err(
      "rel E2(a: Int, b: Str). rel Out2(n: Int). Out2(n) :- let n = agg count() over E2(w, w).",
    ).0,
    TypeMismatch,
  )
  assert_eq(
    expect_err(
      "lat L(a: Int; v: Flat<Int>). rel Out3(n: Int). Out3(n) :- let n = agg count() over L(w; w).",
    ).0,
    TypeMismatch,
  )
  assert_eq(
    expect_err(
      "lat L2(a: Any; v: Flat<Int>). rel Out4(s: Int). Out4(s) :- let s = agg sum(w) over L2(w; w).",
    ).0,
    TypeMismatch,
  )
  let ok_rep = @latticelog.validate_program(
    "rel E(a: Int, b: Int). rel Out(s: Int). Out(s) :- let s = agg sum(w) over E(w, w).",
  )
  assert_eq(ok_rep.rule_count, 1)

  // P1 #4: Chained AggBind, agg -> let -> agg, reversed order, self-named sum, post-agg CheckLetEq
  let ok_chain = @latticelog.validate_program(
    (
      #|rel A(x: Int).
      #|rel E(a: Int, b: Int).
      #|rel Out1(x: Int, m: Int).
      #|rel Out2(x: Int, m: Int).
      #|rel Out3(x: Int, m: Int).
      #|rel Out4(x: Int, n: Int).
      #|rel Out5(x: Int, y: Int).
      #|Out1(x, m) :- A(x), let n = agg count() over E(x, _), let m = agg count() over E(n, _).
      #|Out2(x, m) :- A(x), let n = agg count() over E(x, _), let y = n + 1, let m = agg count() over E(y, _).
      #|Out3(x, m) :- A(x), let m = agg count() over E(y, _), let y = n + 1, let n = agg count() over E(x, _).
      #|Out4(x, n) :- A(x), let n = agg sum(n) over E(x, n).
      #|Out5(x, y) :- A(x), E(x, y), let n = agg count() over E(x, _), let y = n + 1.
    ),
  )
  assert_eq(ok_chain.rule_count, 5)

  // P1 #4: Cycles between agg and let / agg and agg rejected as E002
  assert_eq(
    expect_err(
      (
        #|rel A(x: Int).
        #|rel E(a: Int, b: Int).
        #|rel Out(x: Int, y: Int).
        #|Out(x, y) :- A(x), let n = agg count() over E(y, _), let y = n + 1.
      ),
    ).0,
    UnboundVariable,
  )
  assert_eq(
    expect_err(
      (
        #|rel A(x: Int).
        #|rel E(a: Int, b: Int).
        #|rel Out(x: Int, m: Int).
        #|Out(x, m) :- A(x), let n = agg count() over E(m, _), let m = agg count() over E(n, _).
      ),
    ).0,
    UnboundVariable,
  )

  // P2 #3: Top equality symmetry (`x == Top` and `let t = Top, x == t` behave identically)
  assert_eq(
    expect_err(
      "rel A(x: Int). rel B(x: Int). B(x) :- A(x), let t = Top, x == t.",
    ).0,
    TypeMismatch,
  )
  assert_eq(
    expect_err(
      "lat Dist(k: Str; d: Min<Int>). Dist(k; t) :- Dist(k; _), let t = Top.",
    ).0,
    TypeMismatch,
  )
  let ok_top = @latticelog.validate_program(
    (
      #|rel Raw(v: Any).
      #|lat ConstI(k: Str; f: Flat<Int>).
      #|rel Out(v: Any).
      #|Out(v) :- Raw(v), v == Top.
      #|Out(v) :- Raw(v), let t = Top, v == t.
      #|ConstI("a"; t) :- Raw(_), let t = Top.
    ),
  )
  assert_eq(ok_top.rule_count, 3)
}

///|
test "Contract audit regressions: unused NonMono let, Kleene Skip E006, and canonical parser types" {
  // 1. Unused NonMono `let` (`flat_unwrap` / `iv_lo`) inside same SCC MUST trigger E006!
  assert_eq(
    expect_err(
      (
        #|lat F(k: Str; c: Flat<Int>).
        #|lat G(k: Str; ok: BoolOr).
        #|G(k; true) :- F(k; c), let unused = flat_unwrap(c).
        #|F(k; Top) :- G(k; b), b == true.
      ),
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      (
        #|lat Iv(k: Str; a: Interval).
        #|Iv(k; iv_add(a, iv(1, 1))) :- Iv(k; a), let unused = iv_lo(a).
      ),
    ).0,
    NonMonotoneLatticeRead,
  )
  // Cross-stratum unused `flat_unwrap` remains legal (marks edge Strict across strata)
  let ok_cross_unused = @latticelog.validate_program(
    (
      #|lat F(k: Str; c: Flat<Int>).
      #|rel Out(k: Str).
      #|Out(k) :- F(k; c), let unused = flat_unwrap(c).
    ),
  )
  assert_eq(ok_cross_unused.strata.length(), 2)

  // 2. Kleene 3VL Skip-capable operands break lifted BoolOr `&&` and lifted BoolAnd `||`!
  assert_eq(
    expect_err(
      (
        #|lat F(k: Str; f: Flat<Int>).
        #|lat B(k: Str; b: BoolOr).
        #|B("y"; (flat_unwrap(f) == 0) && b) :- F("x"; f), B("x"; b).
      ),
    ).0,
    NonMonotoneLatticeRead,
  )
  assert_eq(
    expect_err(
      (
        #|lat F(k: Str; f: Flat<Int>).
        #|lat BA(k: Str; b: BoolAnd).
        #|BA("y"; (flat_unwrap(f) == 0) || b) :- F("x"; f), BA("x"; b).
      ),
    ).0,
    NonMonotoneLatticeRead,
  )
  // Monotone counterparts (`Skip || BoolOr` and `Skip && BoolAnd`) remain legal!
  let ok_kleene_mono = @latticelog.validate_program(
    (
      #|lat F(k: Str; f: Flat<Int>).
      #|lat B(k: Str; b: BoolOr).
      #|lat BA(k: Str; b: BoolAnd).
      #|B("y"; (flat_unwrap(f) == 0) || b) :- F("x"; f), B("x"; b).
      #|BA("y"; (flat_unwrap(f) == 0) && b) :- F("x"; f), BA("x"; b).
    ),
  )
  assert_eq(ok_kleene_mono.rule_count, 2)

  // 3. Canonical parser grammar: undocumented aliases rejected cleanly
  let (k_str, d_str) = expect_err("rel R(x: String).")
  assert_eq(k_str, Syntax)
  assert_true(d_str.contains("use `Str`, not `String`"))
  let (k_bool, d_bool) = expect_err("rel R(x: Boolean).")
  assert_eq(k_bool, Syntax)
  assert_true(d_bool.contains("use `Bool`, not `Boolean`"))
  let (k_i64, d_i64) = expect_err("rel R(x: Int64).")
  assert_eq(k_i64, Syntax)
  assert_true(d_i64.contains("use `Int`, not `Int64`"))
  let (k_text, d_text) = expect_err("rel R(x: Text).")
  assert_eq(k_text, Syntax)
  assert_true(d_text.contains("valid column types are Int, Float, Bool, Str, Set, Interval, Any"))
  assert_false(d_text.contains("not `String`"))
  assert_eq(expect_err("rel R(x: set).").0, Syntax)
  assert_eq(expect_err("lat L(k: Str; v: Flat).").0, Syntax)
  // Unaliased names (`MinInt`, `Set`) parse as Custom lattices (not hijacking user custom names)
  assert_eq(expect_err("lat L(k: Str; v: MinInt).").0, UnknownLattice)
  assert_eq(expect_err("lat L(k: Str; v: Set).").0, UnknownLattice)
}

///|
test "Stage 7A: E006 diagnostics have no duplicate E006: prefix" {
  let cases : Array[String] = [
    (
      #|rel Edge(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; c: Min<Int>).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w), d > 10.
    ),
    (
      #|rel Edge(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; c: Min<Int>).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, v; d) :- Dist(u, v; d), Dist(v, u; d).
    ),
    (
      #|lat Dist(u: Int; c: Min<Int>).
      #|Dist(c; c) :- Dist(u; c).
    ),
    (
      #|lat Dist(u: Str; c: Min<Int>).
      #|Dist(u; c) :- Dist(u; d), let c = 10 - d.
    ),
  ]
  for src in cases {
    let err_opt : @latticelog.DatalogError? = try {
      ignore(@latticelog.validate_program(src))
      None
    } catch {
      e => Some(e)
    }
    match err_opt {
      None => fail("expected E006 error for:\n\{src}")
      Some(err) => {
        assert_eq(err.kind(), NonMonotoneLatticeRead)
        assert_eq(err.code(), "E006")
        assert_false(err.message().has_prefix("E006:"))
        let diag = err.format_diagnostic()
        assert_true(diag.contains("error[E006]: "))
        assert_false(diag.contains("error[E006]: E006:"))
        assert_false(diag.contains("E006]: E006:"))
      }
    }
  }
}

///|
test "Issue #94: v0.1 strings gone, BFS cycle witnesses, contextual E006, newcomer hints" {
  let (k_lat, d_lat) = expect_err("lat L(k: Str; a: Min<Int>, b: Min<Int>).")
  assert_eq(k_lat, Syntax)
  assert_true(
    d_lat.contains(
      "only one lattice value column after `;`",
    ),
  )
  assert_false(d_lat.contains("v0.1"))

  // Self-loop E003 renders `A` -> `A` with no duplicated third node
  let (k_e003_loop, d_e003_loop) = expect_err(
    (
      #|rel N(x: Int).
      #|rel A(x: Int).
      #|A(x) :- N(x), not A(x).
    ),
  )
  assert_eq(k_e003_loop, StratificationCycle)
  assert_true(d_e003_loop.contains("`A` -> `A`"))
  assert_false(d_e003_loop.contains("`A` -> `A` -> `A`"))

  // 3-node E003 prints the exact cycle, not a fabricated 2-hop shortcut
  let (k_e003_3, d_e003_3) = expect_err(
    (
      #|rel N(x: Int).
      #|rel A(x: Int).
      #|rel B(x: Int).
      #|rel C(x: Int).
      #|A(x) :- B(x).
      #|B(x) :- C(x).
      #|C(x) :- N(x), not A(x).
    ),
  )
  assert_eq(k_e003_3, StratificationCycle)
  assert_true(d_e003_3.contains("`A` -> `C` -> `B` -> `A`"))
  assert_false(d_e003_3.contains("`A` -> `C` -> `A`"))

  // Self-loop E006
  let (k_e006_loop, d_e006_loop) = expect_err(
    (
      #|rel Edge(a: Str, b: Str, w: Int).
      #|lat Dist(a: Str, b: Str; cost: Min<Int>).
      #|Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
    ),
  )
  assert_eq(k_e006_loop, NonMonotoneLatticeRead)
  assert_true(d_e006_loop.contains("`Dist` -> `Dist`"))
  assert_false(d_e006_loop.contains("cycle between"))
  assert_true(d_e006_loop.contains("`d`"))
  assert_true(d_e006_loop.contains("Min<Int>"))
  assert_true(d_e006_loop.contains("NonMono"))

  // 3-node E006 cycle witness
  let (k_e006_3, d_e006_3) = expect_err(
    (
      #|lat L1(x: Int; d: Min<Int>).
      #|lat L2(x: Int; d: Min<Int>).
      #|lat L3(x: Int; d: Min<Int>).
      #|L1(x; d) :- L2(x; d).
      #|L2(x; d) :- L3(x; d).
      #|L3(x; d) :- L1(x; d), d >= 10.
    ),
  )
  assert_eq(k_e006_3, NonMonotoneLatticeRead)
  assert_true(d_e006_3.contains("`L1` -> `L3` -> `L2` -> `L1`"))
  assert_false(d_e006_3.contains("cycle between"))

  // Pass D head-key context
  let (k_key, d_key) = expect_err(
    "lat Dist(x: Int; d: Min<Int>). Dist(d; d + 1) :- Dist(x; d).",
  )
  assert_eq(k_key, NonMonotoneLatticeRead)
  assert_true(d_key.contains("`d`"))
  assert_true(d_key.contains("Min<Int>"))
  assert_true(d_key.contains("`Dist` -> `Dist`"))

  // Pass D head-value context
  let (k_head, d_head) = expect_err(
    "lat Dist(a: Str; cost: Min<Int>). Dist(a; -d) :- Dist(a; d).",
  )
  assert_eq(k_head, NonMonotoneLatticeRead)
  assert_true(d_head.contains("NonMono"))
  assert_true(d_head.contains("`d`"))
  assert_true(d_head.contains("Min<Int>"))

  // BoolAnd bare filter names the variable and lattice
  let (k_ba, d_ba) = expect_err(
    "lat AllOk(k: Str; b: BoolAnd). AllOk(k; false) :- AllOk(k; b), b.",
  )
  assert_eq(k_ba, NonMonotoneLatticeRead)
  assert_true(d_ba.contains("`b`"))
  assert_true(d_ba.contains("BoolAnd"))
  assert_true(d_ba.contains("Mono(BoolAnd)"))

  // Newcomer syntax: computed expression in lattice body atom
  let (k_atom, d_atom) = expect_err(
    "lat Dist(u: Int; d: Min<Int>). Dist(u; d) :- Dist(u + 1; d).",
  )
  assert_eq(k_atom, Syntax)
  assert_true(d_atom.contains("let"))

  // Newcomer syntax: `x = 5` vs `let` / `==`
  let (k_eq, d_eq) = expect_err(
    "rel A(x: Int). rel B(x: Int). B(x) :- A(x), x = 5.",
  )
  assert_eq(k_eq, Syntax)
  assert_true(d_eq.contains("`let`") && d_eq.contains("`==`"))
}
