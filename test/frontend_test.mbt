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
  assert_eq(expect_err("rel R(x: String).").0, Syntax)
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
fn expect_validate_err(
  src : String,
  custom_fns~ : Array[(String, Int32, Bool)] = [],
) -> @latticelog.DatalogError raise {
  let res : @latticelog.DatalogError? = try {
    ignore(@latticelog.validate_program_with(src, custom_fns~))
    None
  } catch {
    e => Some(e)
  }
  match res {
    Some(err) => err
    None => fail("expected validation error for:\n\{src}")
  }
}

///|
test "Issue #94: stale v0.1 diagnostic strings removed" {
  let cases : Array[String] = [
    "rel R(x: Int). R(1) :- ~R(1).", "rel R(x: Int?).", "lat L(k: Int; a: Min<Int>, b: Max<Int>).",
  ]
  for src in cases {
    let err = expect_validate_err(src)
    assert_eq(err.kind(), Syntax)
    let diag = err.format_diagnostic()
    assert_false(diag.contains("v0.1"))
  }
}

///|
test "Issue #94: exact intra-SCC BFS cycle witnesses for E003 and E006" {
  // 1-node self-loop E003: renders `A` -> `A` without redundant 3rd node
  let e_self = expect_validate_err(
    (
      #|rel Base(x: Int).
      #|rel A(x: Int).
      #|A(x) :- Base(x), not A(x).
    ),
  )
  assert_eq(e_self.kind(), StratificationCycle)
  assert_true(e_self.message().contains("`A` -> `A`"))
  assert_false(e_self.message().contains("`A` -> `A` -> `A`"))

  // 2-node E003: renders `Q` -> `P` -> `Q`
  let e_two = expect_validate_err(
    (
      #|rel Base(x: Int).
      #|rel P(x: Int).
      #|rel Q(x: Int).
      #|P(x) :- Base(x), not Q(x).
      #|Q(x) :- P(x).
    ),
  )
  assert_eq(e_two.kind(), StratificationCycle)
  assert_true(e_two.message().contains("`Q` -> `P` -> `Q`"))

  // 3-node E003: renders exact 3-hop path `C` -> `A` -> `B` -> `C` (no fabricated 2-hop shortcut)
  let e_three = expect_validate_err(
    (
      #|rel Base(x: Int).
      #|rel A(x: Int).
      #|rel B(x: Int).
      #|rel C(x: Int).
      #|A(x) :- Base(x), not C(x).
      #|B(x) :- A(x).
      #|C(x) :- B(x).
    ),
  )
  assert_eq(e_three.kind(), StratificationCycle)
  assert_true(e_three.message().contains("`C` -> `A` -> `B` -> `C`"))
  assert_false(e_three.message().contains("`C` -> `A` -> `C`"))

  // Shortest-path BFS selection: 3-hop cycle beats 4-hop cycle even when 4-hop declared first
  let e_short = expect_validate_err(
    (
      #|rel Base(x: Int).
      #|rel A(x: Int).
      #|rel B(x: Int).
      #|rel D(x: Int).
      #|rel E(x: Int).
      #|rel C(x: Int).
      #|A(x) :- Base(x), not E(x).
      #|B(x) :- A(x).
      #|D(x) :- B(x).
      #|E(x) :- D(x).
      #|E(x) :- C(x).
      #|C(x) :- A(x).
    ),
  )
  assert_eq(e_short.kind(), StratificationCycle)
  assert_true(e_short.message().contains("`E` -> `A` -> `C` -> `E`"))
  assert_false(e_short.message().contains("`B`"))

  // Canonical relation-ID tie-breaking: among equal-length 3-hop cycles, lower relation ID (`B`) beats `C` even if `C` rule is declared first
  let e_tie = expect_validate_err(
    (
      #|rel Base(x: Int).
      #|rel A(x: Int).
      #|rel B(x: Int).
      #|rel C(x: Int).
      #|rel D(x: Int).
      #|A(x) :- Base(x), not D(x).
      #|C(x) :- A(x).
      #|D(x) :- C(x).
      #|B(x) :- A(x).
      #|D(x) :- B(x).
    ),
  )
  assert_eq(e_tie.kind(), StratificationCycle)
  assert_true(e_tie.message().contains("`D` -> `A` -> `B` -> `D`"))
  assert_false(e_tie.message().contains("`C`"))

  // 1-node self-loop E006
  let e_lat_self = expect_validate_err(
    (
      #|lat Dist(x: Int; d: Min<Int>).
      #|Dist(x; d) :- Dist(x; d), d >= 10.
    ),
  )
  assert_eq(e_lat_self.kind(), NonMonotoneLatticeRead)
  assert_true(e_lat_self.message().contains("(cycle: `Dist` -> `Dist`)"))

  // 3-node E006: includes intermediate node L3 (`L1` -> `L2` -> `L3` -> `L1`)
  let e_lat3 = expect_validate_err(
    (
      #|lat L1(x: Int; d: Min<Int>).
      #|lat L2(x: Int; d: Min<Int>).
      #|lat L3(x: Int; d: Min<Int>).
      #|L2(x; d) :- L1(x; d), d >= 10.
      #|L3(x; d) :- L2(x; d).
      #|L1(x; d) :- L3(x; d).
    ),
  )
  assert_eq(e_lat3.kind(), NonMonotoneLatticeRead)
  assert_true(
    e_lat3.message().contains("(cycle: `L1` -> `L2` -> `L3` -> `L1`)"),
  )
}

///|
test "Issue #94: contextual E006 variable, lattice kind, and tone diagnostics" {
  // Pass C filter (Min<Int> NonMono) — matches docs/03-e006-and-diagnostics.md #1
  let e_flt = expect_validate_err(
    (
      #|lat Dist(x: Int; d: Min<Int>).
      #|Dist(x; d) :- Dist(x; d), d >= 10.
    ),
  )
  assert_eq(e_flt.kind(), NonMonotoneLatticeRead)
  assert_eq(
    e_flt.message(),
    "non-monotone filter on `d` (Min<Int>) (tone NonMono, requires Discrete or Mono(BoolOr)) (cycle: `Dist` -> `Dist`)",
  )

  // Pass C bare BoolAnd filter — matches docs/03-e006-and-diagnostics.md #3
  let e_ba = expect_validate_err(
    (
      #|lat AllOk(k: Str; b: BoolAnd).
      #|AllOk(k; false) :- AllOk(k; b), b.
    ),
  )
  assert_eq(e_ba.kind(), NonMonotoneLatticeRead)
  assert_eq(
    e_ba.message(),
    "non-monotone filter on `b` (BoolAnd) (tone Mono(BoolAnd), requires Discrete or Mono(BoolOr)) (cycle: `AllOk` -> `AllOk`)",
  )

  // Pass C Interval bound filter — matches docs/03-e006-and-diagnostics.md #4
  let e_iv = expect_validate_err(
    (
      #|lat Bounds(x: Str; r: Interval).
      #|Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
    ),
  )
  assert_eq(e_iv.kind(), NonMonotoneLatticeRead)
  assert_eq(
    e_iv.message(),
    "non-monotone filter on `r` (Interval) (tone NonMono, requires Discrete or Mono(BoolOr)) (cycle: `Bounds` -> `Bounds`)",
  )

  // Pass D head key escape — matches docs/03-e006-and-diagnostics.md #2
  let e_hk = expect_validate_err(
    (
      #|lat Dist(x: Int; d: Min<Int>).
      #|Dist(d; d + 1) :- Dist(x; d).
    ),
  )
  assert_eq(e_hk.kind(), NonMonotoneLatticeRead)
  assert_eq(
    e_hk.message(),
    "lattice variable `d` (Min<Int>) escapes into key column of head `Dist` (cycle: `Dist` -> `Dist`)",
  )

  // Pass D head value incompatible lattice tone
  let e_hv = expect_validate_err(
    (
      #|lat MinR(x: Int; d: Min<Int>).
      #|lat MaxR(x: Int; d: Max<Int>).
      #|MaxR(x; d) :- MinR(x; d).
      #|MinR(x; d) :- MaxR(x; d).
    ),
  )
  assert_eq(e_hv.kind(), NonMonotoneLatticeRead)
  assert_true(e_hv.message().contains("`d` (Min<Int>)"))
  assert_true(e_hv.message().contains("Mono(Min<Int>)"))
  assert_true(e_hv.message().contains("Max<Int>"))

  // Pass B agg over lattice variable includes lattice kind
  let e_agg = expect_validate_err(
    (
      #|rel E(x: Int, y: Int).
      #|lat Dist(x: Int; d: Min<Int>).
      #|Dist(x; d) :- Dist(x; d), let n = agg count() over E(d, _), n >= 0.
    ),
  )
  assert_eq(e_agg.kind(), NonMonotoneLatticeRead)
  assert_true(e_agg.message().contains("`d` (Min<Int>)"))

  // Pass 2 joint SCC conflict MUST blame an offending expr var, NEVER an unrelated `unused` lattice var
  let e_pass2_head = expect_validate_err(
    (
      #|lat H(x: Int; d: Flat<Any>).
      #|lat A(x: Int; d: Flat<Int>).
      #|lat B(x: Int; d: Flat<Str>).
      #|lat F(x: Int; f: BoolOr).
      #|A(x; 1) :- H(x; _).
      #|B(x; "s") :- H(x; _).
      #|F(x; true) :- H(x; _).
      #|H(x; mix(a, b)) :- F(x; unused), A(x; a), B(x; b).
    ),
    custom_fns=[("mix", 2, true)],
  )
  assert_eq(e_pass2_head.kind(), NonMonotoneLatticeRead)
  assert_false(e_pass2_head.message().contains("unused"))
  assert_false(e_pass2_head.message().contains("(BoolOr)"))
  assert_true(e_pass2_head.message().contains("`a` (Flat<Int>)"))
  assert_true(e_pass2_head.message().contains("Flat<Any>"))

  let e_pass2_flt = expect_validate_err(
    (
      #|lat H(x: Int; d: Flat<Any>).
      #|lat A(x: Int; d: Flat<Int>).
      #|lat B(x: Int; d: Flat<Str>).
      #|lat F(x: Int; f: BoolOr).
      #|A(x; 1) :- H(x; _).
      #|B(x; "s") :- H(x; _).
      #|F(x; true) :- H(x; _).
      #|H(x; 1) :- F(x; unused), A(x; a), B(x; b), is_top(mix(a, b)).
    ),
    custom_fns=[("mix", 2, true)],
  )
  assert_eq(e_pass2_flt.kind(), NonMonotoneLatticeRead)
  assert_false(e_pass2_flt.message().contains("unused"))
  assert_false(e_pass2_flt.message().contains("`unused` (BoolOr)"))
  assert_true(e_pass2_flt.message().contains("`a` (Flat<Int>)"))
}

///|
test "Issue #94: targeted newcomer syntax hints without overriding unrelated syntax errors" {
  // Type alias hints ONLY for String / Boolean / Int64
  let e_str = expect_validate_err("rel R(x: String).")
  assert_eq(e_str.kind(), Syntax)
  assert_true(
    e_str.format_diagnostic().contains("use `Str` instead of `String`"),
  )

  let e_bool = expect_validate_err("rel R(x: Boolean).")
  assert_eq(e_bool.kind(), Syntax)
  assert_true(
    e_bool.format_diagnostic().contains("use `Bool` instead of `Boolean`"),
  )

  let e_i64 = expect_validate_err("rel R(x: Int64).")
  assert_eq(e_i64.kind(), Syntax)
  assert_true(
    e_i64.format_diagnostic().contains("use `Int` instead of `Int64`"),
  )

  // Non-alias unknown column type MUST keep full valid-types hint
  let e_text = expect_validate_err("rel R(x: Text).")
  assert_eq(e_text.kind(), Syntax)
  let d_text = e_text.format_diagnostic()
  assert_true(
    d_text.contains(
      "valid column types are Int, Float, Bool, Str, Set, Interval, Any",
    ),
  )
  assert_false(d_text.contains("instead of"))

  // Body atom computed expressions: infix, call, prefix unary/parens
  let expr_atom_cases : Array[String] = [
    "lat Dist(u: Int; d: Min<Int>). Dist(u; d) :- Dist(u + 1; d).", "lat Dist(u: Int; d: Min<Int>). Dist(u; d) :- Dist(abs(u); d).",
    "lat Dist(u: Int; d: Min<Int>). Dist(u; d) :- Dist((u + 1); d).", "lat Dist(u: Int; d: Min<Int>). Dist(u; d) :- Dist(u; -d).",
  ]
  for src in expr_atom_cases {
    let err = expect_validate_err(src)
    assert_eq(err.kind(), Syntax)
    assert_true(err.format_diagnostic().contains("bind with `let v = ...`"))
  }

  // Missing closing `)` or missing comma in body atom MUST keep accurate closing-paren error (NO `let` hint)
  let missing_paren_cases : Array[String] = [
    "lat D(x: Int; d: Min<Int>). D(x; d) :- D(x; d.", "rel A(x: Int). rel B(x: Int). B(x) :- A(x), not A(x.",
    "lat D(x: Int; d: Min<Int>). D(x; d) :- D(x y; d).", "lat D(x: Int; d: Min<Int>). D(x; d) :- D(x; d",
  ]
  for src in missing_paren_cases {
    let err = expect_validate_err(src)
    assert_eq(err.kind(), Syntax)
    let diag = err.format_diagnostic()
    assert_true(diag.contains("expected `)` closing atom"))
    assert_false(diag.contains("let v ="))
  }

  // Assignment `x = 5` in rule body gets targeted `==` / `let` hint
  let e_eq = expect_validate_err(
    "rel A(x: Int). rel Out(x: Int). Out(x) :- A(x), x = 5.",
  )
  assert_eq(e_eq.kind(), Syntax)
  let d_eq = e_eq.format_diagnostic()
  assert_true(d_eq.contains("use `==` for equality"))
  assert_true(d_eq.contains("let x = ..."))
}
