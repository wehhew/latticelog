///|
/// Stage 6 Canonical Killer Scenarios Blackbox Suite (T01–T15).
///
/// Strictly uses only exported symbols from `wehhew/latticelog`'s frozen `.mbti`.
/// Every scenario serves both as an end-to-end regression test and as a copy-pasteable
/// cookbook example for `README.md` / `datalog/README.md`.

///|
#derive(Eq, @debug.Debug, @json.FromJson)
struct AuditRowJson {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

///|
#derive(Eq, @debug.Debug)
struct AuditRowFast {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

///|
impl @latticelog.FromRow for AuditRowFast with fn from_row(rv) {
  {
    service_id: rv.get_int32(0),
    trace_id: rv.get_int64(1),
    name: rv.get_str(2),
    latency_ms: rv.get_float(3),
  }
}

///|
/// T01: Cyclic directed-graph transitive closure + Same-Generation (`FlatHashIndex` dedup).
test "T01: cyclic transitive closure and Same-Generation" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str).
      #|rel Reach(u: Str, v: Str).
      #|rel Parent(p: Str, c: Str).
      #|rel SG(x: Str, y: Str).
      #|Edge("a", "b"). Edge("b", "c"). Edge("c", "a"). Edge("c", "d").
      #|Reach(u, v) :- Edge(u, v).
      #|Reach(u, w) :- Reach(u, v), Edge(v, w).
      #|Parent("r", "a"). Parent("r", "b").
      #|Parent("a", "c"). Parent("b", "d"). Parent("b", "e").
      #|SG(x, x) :- Parent(x, _).
      #|SG(x, x) :- Parent(_, x).
      #|SG(x, y) :- Parent(p, x), Parent(q, y), SG(p, q).
    ),
  )
  let stats = eng.run()
  assert_true(stats.iterations() >= 2)
  assert_eq(eng.query("Reach"), [
    [Str("a"), Str("a")],
    [Str("a"), Str("b")],
    [Str("a"), Str("c")],
    [Str("a"), Str("d")],
    [Str("b"), Str("a")],
    [Str("b"), Str("b")],
    [Str("b"), Str("c")],
    [Str("b"), Str("d")],
    [Str("c"), Str("a")],
    [Str("c"), Str("b")],
    [Str("c"), Str("c")],
    [Str("c"), Str("d")],
  ])
  assert_eq(eng.query("SG"), [
    [Str("a"), Str("a")],
    [Str("a"), Str("b")],
    [Str("b"), Str("a")],
    [Str("b"), Str("b")],
    [Str("c"), Str("c")],
    [Str("c"), Str("d")],
    [Str("c"), Str("e")],
    [Str("d"), Str("c")],
    [Str("d"), Str("d")],
    [Str("d"), Str("e")],
    [Str("e"), Str("c")],
    [Str("e"), Str("d")],
    [Str("e"), Str("e")],
    [Str("r"), Str("r")],
  ])
  let plan = eng.explain_plan()
  assert_true(plan.indexes.length() > 0)
}

///|
/// T02: Cyclic weighted SSSP (`Min<Int>`) + shortcut insertion + fault retraction + `explain()`.
test "T02: weighted cyclic SSSP with shortcut, fault retraction, and explain() trace" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Link(u: Str, v: Str, cost: Int).
      #|lat Dist(u: Str, v: Str; best: Min<Int>).
      #|Link("s", "a", 5). Link("a", "t", 5). Link("s", "t", 20). Link("t", "s", 2).
      #|Dist(u, v; c) :- Link(u, v, c).
      #|Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("Dist"), [
    [Str("a"), Str("a"), Int(12L)],
    [Str("a"), Str("s"), Int(7L)],
    [Str("a"), Str("t"), Int(5L)],
    [Str("s"), Str("a"), Int(5L)],
    [Str("s"), Str("s"), Int(12L)],
    [Str("s"), Str("t"), Int(10L)],
    [Str("t"), Str("a"), Int(7L)],
    [Str("t"), Str("s"), Int(2L)],
    [Str("t"), Str("t"), Int(12L)],
  ])

  // Add shortcut edge s -> t with cost 3
  assert_true(eng.add_fact("Link", [Str("s"), Str("t"), Int(3L)]))
  ignore(eng.run())
  match eng.explain("Dist", [Str("s"), Str("t")]) {
    Some(dag) => {
      let s = dag.stringify()
      assert_true(s.contains("\"3\""))
      assert_false(s.contains("LatticeJoin"))
    }
    None => fail("Dist(s, t) missing proof")
  }

  // Retract shortcut -> cascades cleanly back to s -> a -> t (cost 10)
  assert_true(eng.retract("Link", [Str("s"), Str("t"), Int(3L)]))
  ignore(eng.run())
  match eng.explain("Dist", [Str("s"), Str("t")]) {
    Some(dag) => assert_true(dag.stringify().contains("\"10\""))
    None => fail("Dist(s, t) missing proof after retract")
  }
}

///|
/// T03: DAG critical path (`Max<Int>`) + competing-path floating-point latency bounds (`Min<Float>` / `Max<Float>`).
test "T03: DAG critical path Max<Int> and Min/Max<Float> bounds" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Start(t: Str).
      #|rel Task(t: Str, dur: Int, lat_ms: Float).
      #|rel Dep(prev: Str, next: Str).
      #|lat Crit(t: Str; finish: Max<Int>).
      #|lat MinLat(t: Str; ms: Min<Float>).
      #|lat MaxLat(t: Str; ms: Max<Float>).
      #|Start("parse").
      #|Task("parse", 3, 1.5). Task("typecheck", 5, 2.25).
      #|Task("opt", 4, 3.0). Task("codegen", 6, 4.5).
      #|Dep("parse", "typecheck"). Dep("parse", "opt").
      #|Dep("typecheck", "codegen"). Dep("opt", "codegen").
      #|Crit(t; d) :- Start(t), Task(t, d, _).
      #|Crit(n; p + d) :- Crit(t; p), Dep(t, n), Task(n, d, _).
      #|MinLat(t; ms) :- Start(t), Task(t, _, ms).
      #|MinLat(n; p + ms) :- MinLat(t; p), Dep(t, n), Task(n, _, ms).
      #|MaxLat(t; ms) :- Start(t), Task(t, _, ms).
      #|MaxLat(n; p + ms) :- MaxLat(t; p), Dep(t, n), Task(n, _, ms).
    ),
  )
  ignore(eng.run())
  // Competing paths into "codegen": parse->typecheck->codegen (dur 14, lat 8.25)
  // vs parse->opt->codegen (dur 13, lat 9.0) -> Max<Int>=14, Min<Float>=8.25, Max<Float>=9.0!
  assert_eq(eng.query("Crit"), [
    [Str("codegen"), Int(14L)],
    [Str("opt"), Int(7L)],
    [Str("parse"), Int(3L)],
    [Str("typecheck"), Int(8L)],
  ])
  assert_eq(eng.query("MinLat"), [
    [Str("codegen"), Float(8.25)],
    [Str("opt"), Float(4.5)],
    [Str("parse"), Float(1.5)],
    [Str("typecheck"), Float(3.75)],
  ])
  assert_eq(eng.query("MaxLat"), [
    [Str("codegen"), Float(9.0)],
    [Str("opt"), Float(4.5)],
    [Str("parse"), Float(1.5)],
    [Str("typecheck"), Float(3.75)],
  ])
}

///|
/// T04: SSA static constant propagation (`Flat<Int>`, `flat_mul(Top, 0) == 0`, `flat_unwrap`, proof freeze).
test "T04: SSA constant propagation with Flat<Int> and minimal conflict proof" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel ConstDef(v: Str, k: Int).
      #|rel AddInst(dst: Str, a: Str, b: Str).
      #|rel MulInst(dst: Str, a: Str, b: Str).
      #|lat Val(v: Str; c: Flat<Int>).
      #|rel Folded(v: Str, n: Int).
      #|ConstDef("x", 10). ConstDef("y", 20). ConstDef("z", 0).
      #|ConstDef("phi", 1). ConstDef("phi", 2). ConstDef("phi", 3).
      #|AddInst("sum", "x", "y").
      #|MulInst("zeroed", "phi", "z").
      #|MulInst("unknown", "phi", "x").
      #|Val(v; flat(k)) :- ConstDef(v, k).
      #|Val(dst; flat_add(va, vb)) :- AddInst(dst, a, b), Val(a; va), Val(b; vb).
      #|Val(dst; flat_mul(va, vb)) :- MulInst(dst, a, b), Val(a; va), Val(b; vb).
      #|Folded(v, flat_unwrap(c)) :- Val(v; c).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("Val"), [
    [Str("phi"), Top],
    [Str("sum"), Int(30L)],
    [Str("unknown"), Top],
    [Str("x"), Int(10L)],
    [Str("y"), Int(20L)],
    [Str("z"), Int(0L)],
    [Str("zeroed"), Int(0L)],
  ])
  assert_eq(eng.query("Folded"), [
    [Str("sum"), Int(30L)],
    [Str("x"), Int(10L)],
    [Str("y"), Int(20L)],
    [Str("z"), Int(0L)],
    [Str("zeroed"), Int(0L)],
  ])
  match eng.explain("Val", [Str("phi")]) {
    Some(dag) => {
      let s = dag.stringify()
      assert_true(s.contains("\"LatticeJoin\""))
      assert_true(s.contains("\"$top\":true"))
    }
    None => fail("Val(phi) missing proof")
  }
}

///|
/// T05: Loop-invariant interval analysis with Cousot widening and `Widened` proof node.
test "T05: loop-invariant Interval analysis with Cousot widening and Widened DAG" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=2, enable_provenance=true),
  )
  eng.load_program(
    (
      #|lat Range(v: Str; r: Interval).
      #|rel ContainsZero(v: Str).
      #|rel SafeNonNeg(v: Str).
      #|Range("i"; iv(0, 0)).
      #|Range("neg"; iv(-5, -1)).
      #|Range("i"; iv_add(r, iv(1, 1))) :- Range("i"; r).
      #|Range("scaled"; iv_mul(r, iv(2, 2))) :- Range("i"; r).
      #|ContainsZero(v) :- Range(v; r), iv_contains(r, 0).
      #|SafeNonNeg(v) :- Range(v; r), iv_lo(r) >= 0.
    ),
  )
  let st = eng.run()
  assert_true(st.widening_applied() >= 1)
  assert_eq(eng.query("Range"), [
    [Str("i"), Interval(lo=Some(0L), hi=None)],
    [Str("neg"), Interval(lo=Some(-5L), hi=Some(-1L))],
    [Str("scaled"), Interval(lo=Some(0L), hi=None)],
  ])
  // Both monotone `iv_contains(r, 0)` and stratified `iv_lo(r) >= 0` exclude negative `[-5, -1]`!
  assert_eq(eng.query("ContainsZero"), [[Str("i")], [Str("scaled")]])
  assert_eq(eng.query("SafeNonNeg"), [[Str("i")], [Str("scaled")]])
  match eng.explain("Range", [Str("i")]) {
    Some(dag) => {
      let s = dag.stringify()
      assert_true(s.contains("\"Widened\""))
      assert_true(s.contains("\"joined_value\""))
      assert_true(s.contains("\"trigger_value\""))
    }
    None => fail("Range(i) missing proof")
  }
}

///|
/// T06: Andersen inclusion-based pointer analysis (`SetUnion` multi-element merge + 3-way `Load`/`Store`).
test "T06: Andersen pointer analysis with SetUnion and 3-way Load/Store joins" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel AddrOf(v: Str, obj: Str).
      #|rel Copy(dst: Str, src: Str).
      #|rel Store(ptr: Str, src: Str).
      #|rel Load(dst: Str, ptr: Str).
      #|rel Pts(v: Str, obj: Str).
      #|lat PtsSet(v: Str; objs: SetUnion).
      #|AddrOf("p", "o1"). AddrOf("p", "o4"). AddrOf("q", "o2"). AddrOf("x", "o3").
      #|Copy("r", "p").
      #|Store("r", "q").
      #|Load("y", "p").
      #|Store("q", "x").
      #|Load("z", "y").
      #|Pts(v, o) :- AddrOf(v, o).
      #|Pts(dst, o) :- Copy(dst, src), Pts(src, o).
      #|Pts(o1, o2) :- Store(p, q), Pts(p, o1), Pts(q, o2).
      #|Pts(dst, o2) :- Load(dst, p), Pts(p, o1), Pts(o1, o2).
      #|PtsSet(v; set[o]) :- Pts(v, o).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("PtsSet"), [
    [Str("o1"), Set([Str("o2")])],
    [Str("o2"), Set([Str("o3")])],
    [Str("o4"), Set([Str("o2")])],
    [Str("p"), Set([Str("o1"), Str("o4")])],
    [Str("q"), Set([Str("o2")])],
    [Str("r"), Set([Str("o1"), Str("o4")])],
    [Str("x"), Set([Str("o3")])],
    [Str("y"), Set([Str("o2")])],
    [Str("z"), Set([Str("o3")])],
  ])
}

///|
/// T07: Taint reachability & bottom separation (`BoolOr`, `BoolAnd`, 0-arity & 0-key alerts).
test "T07: taint reachability, BoolOr/BoolAnd, and 0-arity/0-key global alerts" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Flow(src: Str, dst: Str).
      #|rel Sanitized(n: Str).
      #|rel Sink(n: Str).
      #|lat Tainted(n: Str; t: BoolOr).
      #|lat AllSafe(n: Str; ok: BoolAnd).
      #|rel HasLeak().
      #|lat GlobalAlert(; triggered: BoolOr).
      #|Flow("input", "parser"). Flow("parser", "sql").
      #|Flow("input", "clean"). Flow("clean", "log").
      #|Sanitized("clean").
      #|Sink("sql"). Sink("log").
      #|Tainted("input"; true).
      #|Tainted(dst; t) :- Tainted(src; t), Flow(src, dst), not Sanitized(dst).
      #|AllSafe(n; true) :- Sink(n).
      #|AllSafe(n; false) :- Sink(n), Tainted(n; true).
      #|HasLeak() :- AllSafe(_; false).
      #|GlobalAlert(; true) :- HasLeak().
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("AllSafe"), [
    [Str("log"), Bool(true)],
    [Str("sql"), Bool(false)],
  ])
  assert_eq(eng.query("HasLeak"), [[]])
  assert_eq(eng.query("GlobalAlert"), [[Bool(true)]])
}

///|
/// T08: Stratified Win-Move negation + unstratifiable E003 cycle + E006 monotonicity polarity guard.
test "T08: Win-Move stratified negation, E003 cycle guard, and E006 monotonicity polarity" {
  // Stratified Win-Move (terminal losing positions + 1-step winning moves) + cross-stratum Far
  let valid_src =
    #|rel Node(u: Str).
    #|rel Move(u: Str, v: Str).
    #|rel Terminal(u: Str).
    #|rel ImmediateWin(u: Str).
    #|lat Dist(u: Str; d: Min<Int>).
    #|rel Far(u: Str).
    #|Node("a"). Node("b"). Node("c").
    #|Move("a", "b"). Move("b", "c").
    #|Terminal(u) :- Node(u), not Move(u, _).
    #|ImmediateWin(u) :- Move(u, v), Terminal(v).
    #|Dist("a"; 0).
    #|Dist(v; d + 1) :- Dist(u; d), Move(u, v).
    #|Far(u) :- Dist(u; d), d >= 2.
  let plan = @latticelog.validate_program(valid_src)
  assert_true(plan.strata.length() >= 3)

  let eng = @latticelog.Engine::new()
  eng.load_program(valid_src)
  ignore(eng.run())
  assert_eq(eng.query("Terminal"), [[Str("c")]])
  assert_eq(eng.query("ImmediateWin"), [[Str("b")]])
  assert_eq(eng.query("Far"), [[Str("c")]])

  // Unstratifiable recursive Win-Move (`Win` negates itself in same SCC) MUST be rejected with E003!
  let bad_e003 =
    #|rel Move(u: Str, v: Str).
    #|rel Win(u: Str).
    #|Win(u) :- Move(u, v), not Win(v).
  let err_e003 = try {
    ignore(@latticelog.validate_program(bad_e003))
    None
  } catch {
    e => Some((e.kind(), e.code()))
  }
  assert_eq(err_e003, Some((StratificationCycle, "E003")))

  // Non-monotone filter inside same recursive SCC MUST be rejected with E006!
  let bad_e006 =
    #|rel Edge(u: Str, v: Str).
    #|lat Dist(u: Str; d: Min<Int>).
    #|Dist("a"; 0).
    #|Dist(v; d + 1) :- Dist(u; d), Edge(u, v), d >= 2.
  let err_e006 = try {
    ignore(@latticelog.validate_program(bad_e006))
    None
  } catch {
    e => Some((e.kind(), e.code()))
  }
  assert_eq(err_e006, Some((NonMonotoneLatticeRead, "E006")))
}

///|
/// T09: Enterprise RBAC / policy audit with explicit deny + `explain()` audit evidence DAG.
test "T09: enterprise RBAC policy audit with explicit deny and explain() evidence DAG" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel UserRole(u: Str, r: Str).
      #|rel RoleInherits(child: Str, parent: Str).
      #|rel RoleGrant(r: Str, res: Str, act: Str).
      #|rel ExplicitDeny(u: Str, res: Str, act: Str).
      #|rel EffRole(u: Str, r: Str).
      #|rel Allowed(u: Str, res: Str, act: Str).
      #|UserRole("alice", "sre").
      #|UserRole("bob", "sre").
      #|RoleInherits("sre", "viewer").
      #|RoleGrant("viewer", "prod-db", "read").
      #|RoleGrant("sre", "prod-db", "write").
      #|ExplicitDeny("bob", "prod-db", "write").
      #|EffRole(u, r) :- UserRole(u, r).
      #|EffRole(u, p) :- EffRole(u, c), RoleInherits(c, p).
      #|Allowed(u, res, act) :- EffRole(u, r), RoleGrant(r, res, act), not ExplicitDeny(u, res, act).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("Allowed"), [
    [Str("alice"), Str("prod-db"), Str("read")],
    [Str("alice"), Str("prod-db"), Str("write")],
    [Str("bob"), Str("prod-db"), Str("read")],
  ])
  // Denied permission returns None from explain()
  assert_eq(
    eng.explain("Allowed", [Str("bob"), Str("prod-db"), Str("write")]),
    None,
  )
  // Allowed permission yields full DAG including NegatedAbsence of ExplicitDeny
  match eng.explain("Allowed", [Str("alice"), Str("prod-db"), Str("write")]) {
    Some(dag) => {
      let s = dag.stringify()
      assert_true(s.contains("\"NegatedAbsence\""))
      assert_true(s.contains("\"absent_in_stratum\""))
      assert_true(s.contains("\"ExplicitDeny\""))
    }
    None => fail("Allowed(alice, prod-db, write) missing proof")
  }
}

///|
/// T10: Stratified aggregate analytics (empty group, 128-bit exact `Int` sum, PK-ordered `Float` sum, chained agg).
test "T10: stratified aggregates with empty group, 128-bit Int sum, and PK-ordered Float sum" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Dept(d: Str).
      #|rel Emp(d: Str, id: Int, delta: Int, score: Float).
      #|rel DeptStats(d: Str, cnt: Int, total: Int, fsum: Float).
      #|rel Tier(d: Str, cnt: Int, matching_depts: Int).
      #|Dept("eng"). Dept("empty").
      #|Emp("eng", 1, -9223372036854775808, 1.0e16).
      #|Emp("eng", 2, 9223372036854775807, -1.0e16).
      #|Emp("eng", 3, -9223372036854775808, 1.0).
      #|Emp("eng", 4, 9223372036854775807, 0.5).
      #|DeptStats(d, c, s, fs) :-
      #|  Dept(d),
      #|  let c = agg count() over Emp(d, _, _, _),
      #|  let s = agg sum(x) over Emp(d, _, x, _),
      #|  let fs = agg sum(sc) over Emp(d, _, _, sc).
      #|Tier(d, c, m) :-
      #|  DeptStats(d, c, _, _),
      #|  let m = agg count() over DeptStats(_, c, _, _).
    ),
  )
  ignore(eng.run())
  // (MIN + MAX) + (MIN + MAX) = -1 + -1 = -2 exact via 128-bit accumulator!
  // PK-ordered Float sum: (((1e16 + -1e16) + 1.0) + 0.5) = 1.5!
  assert_eq(eng.query("DeptStats"), [
    [Str("empty"), Int(0L), Int(0L), Float(0.0)],
    [Str("eng"), Int(4L), Int(-2L), Float(1.5)],
  ])
  assert_eq(eng.query("Tier"), [
    [Str("empty"), Int(0L), Int(1L)],
    [Str("eng"), Int(4L), Int(1L)],
  ])
}

///|
/// T11: Incremental locality (skip unaffected lower stratum), hot-loading rules, and `clear_derived()`.
test "T11: incremental stratum locality, hot-loaded rules, and clear_derived()" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Base(x: Int, y: Int).
      #|rel Reach(x: Int, y: Int).
      #|rel Tag(x: Int, label: Str).
      #|rel TaggedReach(x: Int, y: Int, label: Str).
      #|Base(1, 2). Base(2, 3).
      #|Reach(x, y) :- Base(x, y).
      #|Reach(x, z) :- Reach(x, y), Base(y, z).
      #|Tag(1, "v1").
      #|TaggedReach(x, y, l) :- Reach(x, y), Tag(x, l).
    ),
  )
  let s1 = eng.run()
  assert_true(s1.strata_evaluated() >= 2)

  // Adding a fact ONLY to upper stratum (`Tag`) MUST skip lower stratum (`Reach`)!
  assert_true(eng.add_fact("Tag", [Int(2L), Str("v2")]))
  let s2 = eng.run()
  assert_eq(s2.strata_evaluated(), 1)
  assert_eq(eng.query("TaggedReach"), [
    [Int(1L), Int(2L), Str("v1")],
    [Int(1L), Int(3L), Str("v1")],
    [Int(2L), Int(3L), Str("v2")],
  ])

  // Hot-load a new rule joining into an existing relation
  eng.load_program("rel Summary(x: Int). Summary(x) :- TaggedReach(x, 3, _).")
  ignore(eng.run())
  assert_eq(eng.query("Summary"), [[Int(1L)], [Int(2L)]])

  // clear_derived() + re-run reproduces identical results
  eng.clear_derived()
  ignore(eng.run())
  assert_eq(eng.query("Summary"), [[Int(1L)], [Int(2L)]])
}

///|
/// T12: CycloneDX SBOM transitive vulnerability impact assessment via `ShredSpec` + `explain()`.
test "T12: CycloneDX SBOM transitive vulnerability audit with ShredSpec and explain()" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Pkg(purl: Str, name: Str, idx: Int).
      #|rel Meta(purl: Str, k: Str, v: Str).
      #|rel Depends(src: Str, dst: Str).
      #|rel Advisory(purl: Str, cve: Str).
      #|rel Vulnerable(purl: Str, cve: Str).
      #|Vulnerable(p, c) :- Advisory(p, c).
      #|Vulnerable(src, c) :- Depends(src, dst), Vulnerable(dst, c).
    ),
  )
  let sbom =
    #|{
    #|  "components": [
    #|    {"bom-ref": "pkg:cargo/api@1.0", "name": "api", "props": {"tier": "edge"}},
    #|    {"bom-ref": "pkg:cargo/http@2.1", "name": "http"},
    #|    {"bom-ref": "pkg:cargo/tls@0.9", "name": "tls"}
    #|  ],
    #|  "dependencies": [
    #|    {"ref": "pkg:cargo/api@1.0", "dependsOn": ["pkg:cargo/http@2.1"]},
    #|    {"ref": "pkg:cargo/http@2.1", "dependsOn": ["pkg:cargo/tls@0.9"]}
    #|  ],
    #|  "vulnerabilities": [
    #|    {"id": "CVE-2026-9999", "affects": [{"ref": "pkg:cargo/tls@0.9"}]}
    #|  ]
    #|}
  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("components"), EachElemIndexed("idx")],
      rel="Pkg",
      cols=[Field("bom-ref"), Field("name"), Ctx("idx")],
      bind=[("p", Field("bom-ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("props"), EachEntry("k")],
          rel="Meta",
          cols=[Ctx("p"), Ctx("k"), SelfVal],
          optional=true,
        ),
      ],
    ),
    @latticelog.ShredRule::new(
      path=[Field("dependencies"), EachElem],
      bind=[("src", Field("ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("dependsOn"), EachElem],
          rel="Depends",
          cols=[Ctx("src"), SelfVal],
        ),
      ],
    ),
    @latticelog.ShredRule::new(
      path=[Field("vulnerabilities"), EachElem],
      bind=[("cve", Field("id"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("affects"), EachElem],
          rel="Advisory",
          cols=[Field("ref"), Ctx("cve")],
        ),
      ],
    ),
  ])
  assert_eq(eng.load_json_str_shred(sbom, spec), 7)
  ignore(eng.run())
  assert_eq(eng.query("Vulnerable"), [
    [Str("pkg:cargo/api@1.0"), Str("CVE-2026-9999")],
    [Str("pkg:cargo/http@2.1"), Str("CVE-2026-9999")],
    [Str("pkg:cargo/tls@0.9"), Str("CVE-2026-9999")],
  ])
  match
    eng.explain("Vulnerable", [Str("pkg:cargo/api@1.0"), Str("CVE-2026-9999")]) {
    Some(dag) => {
      let s = dag.stringify()
      assert_true(s.contains("pkg:cargo/tls@0.9"))
      assert_true(s.contains("pkg:cargo/http@2.1"))
    }
    None => fail("missing provenance for transitive SBOM vulnerability")
  }
}

///|
/// T13: Schema-free semi-structured JSON config audit via 4-table anti-collapse `load_json_str_doc`.
test "T13: schema-free JSON config audit with 4-table anti-collapse load_json_str_doc" {
  let eng = @latticelog.Engine::new()
  let r1 = eng.load_json_str_doc(
    "{\"tls\":{\"enabled\":true,\"ciphers\":[]},\"timeout\":0,\"ratio\":0.0,\"note\":null}",
    prefix="cfg_",
  )
  let r2 = eng.load_json_str_doc("{\"tls\":{\"enabled\":false}}", prefix="cfg_")
  assert_eq(r1, 0L)
  assert_true(r2 > r1)

  eng.load_program(
    (
      #|rel EmptyLists(doc_key: Str).
      #|rel NullFields(doc_key: Str).
      #|rel DisabledTls(node_id: Int).
      #|EmptyLists(k) :- cfg_j_prop(_, k, cid), cfg_j_node(cid, "array", 0).
      #|NullFields(k) :- cfg_j_prop(_, k, cid), cfg_j_node(cid, "null", 0).
      #|DisabledTls(obj) :- cfg_j_prop(obj, "enabled", cid), cfg_j_val(cid, false).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("EmptyLists"), [[Str("ciphers")]])
  assert_eq(eng.query("NullFields"), [[Str("note")]])
  assert_eq(eng.query("DisabledTls").length(), 1)
}

///|
/// T14: Custom lattice (with widening) + custom monotone function + `UnknownRelation` typo hints.
test "T14: custom lattice/fn and unified UnknownRelation typo hints" {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=2, enable_provenance=true),
  )
  eng.register_lattice(
    "CapMax",
    @latticelog.LatticeOps::new(
      join=(a, b) => {
        match (a, b) {
          (Int(x), Int(y)) => Int(if x >= y { x } else { y })
          _ =>
            raise @latticelog.DatalogError::type_mismatch("CapMax expects Int")
        }
      },
      widen=(_old, joined) => {
        match joined {
          Int(y) => if y > 10L { Int(100L) } else { Int(y) }
          _ =>
            raise @latticelog.DatalogError::type_mismatch("CapMax expects Int")
        }
      },
    ),
  )
  eng.register_fn("cap_of", 1, args => args[0])
  eng.register_fn("cap_step", 1, is_monotone=true, args => {
    match args[0] {
      Int(x) => Int(if x < 100L { x + 4L } else { 100L })
      _ => raise @latticelog.DatalogError::type_mismatch("cap_step expects Int")
    }
  })
  eng.load_program(
    (
      #|lat Counter(k: Str; v: CapMax).
      #|Counter("c"; cap_of(0)).
      #|Counter("c"; cap_step(v)) :- Counter("c"; v).
    ),
  )
  let st = eng.run()
  assert_true(st.widening_applied() >= 1)
  assert_eq(eng.query("Counter"), [[Str("c"), Int(100L)]])

  // Verify unified `UnknownRelation` typo hints across ALL entrypoints (`resolve_rel_id`)
  let check_hint = fn(
    op : () -> Unit raise @latticelog.DatalogError,
  ) -> Unit raise {
    let res = try {
      op()
      None
    } catch {
      e => Some((e.kind(), e.hint()))
    }
    match res {
      Some((UnknownRelation, Some(h))) => assert_true(h.contains("`Counter`"))
      _ => fail("expected UnknownRelation error with `Counter` typo hint")
    }
  }
  check_hint(() => ignore(eng.explain("Countr", [Str("c")])))
  check_hint(() => ignore(eng.load_json_str_rows("Countr", "[]")))
  check_hint(() => ignore(eng.query_json("Countr")))
  check_hint(() => ignore((eng.query_typed("Countr") : Array[AuditRowJson])))
  check_hint(() => {
    ignore(
      eng.load_json_str_shred(
        "{}",
        @latticelog.ShredSpec::new([
          @latticelog.ShredRule::new(rel="Countr", cols=[SelfVal, SelfVal]),
        ]),
      ),
    )
  })
  check_hint(() => ignore(eng.query("Countr")))
  check_hint(() => ignore(eng.query_rows("Countr", _ => ())))
  check_hint(() => ignore(eng.add_fact("Countr", [Str("c"), Int(1L)])))
  check_hint(() => ignore(eng.retract("Countr", [Str("c"), Int(1L)])))
  check_hint(() => ignore(eng.retract_key("Countr", [Str("c")])))
}

///|
/// T15: Mixed `Int32`/`Int64` typed extraction (`RowView`/`FromRow` + `query_typed`),
/// escape safety, and `aborted -> retract -> clear_derived -> run` recovery.
test "T15: mixed Int32/Int64 RowView vs query_typed, escape safety, and aborted recovery" {
  let eng = @latticelog.Engine::new()
  eng.load_program(
    (
      #|rel Audit(service_id: Int, trace_id: Int, name: Str, latency_ms: Float).
      #|rel Divisor(d: Int).
      #|rel Ratio(r: Int).
      #|Divisor(2).
      #|Ratio(100 / d) :- Divisor(d).
    ),
  )
  assert_eq(
    eng.load_json_str_rows(
      "Audit",
      (
        #|[
        #|  {"service_id": 7, "trace_id": 9007199254740993, "name": "auth", "latency_ms": 1.25},
        #|  {"service_id": 12, "trace_id": -9223372036854775808, "name": "billing", "latency_ms": 4.5}
        #|]
      ),
    ),
    2,
  )
  ignore(eng.run())

  // Zero-JSON `RowView` + `FromRow` handles mixed Int32/Int64 natively
  let fast : Array[AuditRowFast] = eng.query_typed_rows("Audit")
  assert_eq(fast, [
    {
      service_id: 7,
      trace_id: 9_007_199_254_740_993L,
      name: "auth",
      latency_ms: 1.25,
    },
    {
      service_id: 12,
      trace_id: @int64.MIN_VALUE,
      name: "billing",
      latency_ms: 4.5,
    },
  ])

  // Escape-safe `RowView` survives `clear_derived()` and `reset()`
  let escaped : Array[@latticelog.RowView] = []
  eng.query_rows("Audit", rv => escaped.push(rv))

  // `query_typed[T : @json.FromJson]` with `col_encodings` for mixed Int32/Int64
  let encs : Map[String, @latticelog.JsonIntEncoding] = Map([])
  encs["service_id"] = AsNumber
  let from_json : Array[AuditRowJson] = eng.query_typed(
    "Audit",
    int_encoding=AsString,
    col_encodings=encs,
  )
  assert_eq(from_json, [
    {
      service_id: 7,
      trace_id: 9_007_199_254_740_993L,
      name: "auth",
      latency_ms: 1.25,
    },
    {
      service_id: 12,
      trace_id: @int64.MIN_VALUE,
      name: "billing",
      latency_ms: 4.5,
    },
  ])

  // Trigger runtime DivisionByZero -> aborted lock -> retract bad fact -> clear_derived -> recover!
  assert_true(eng.add_fact("Divisor", [Int(0L)]))
  let err = try {
    ignore(eng.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err, Some(DivisionByZero))
  assert_true(eng.is_aborted())
  assert_true(eng.retract("Divisor", [Int(0L)]))
  eng.clear_derived()
  assert_false(eng.is_aborted())
  ignore(eng.run())
  assert_eq(eng.query("Ratio"), [[Int(50L)]])

  // Previously escaped RowView STILL readable after clear_derived() and reset()!
  eng.reset()
  assert_eq(escaped[0].get_int32(0), 7)
  assert_eq(escaped[0].get_int64(1), 9_007_199_254_740_993L)
  assert_eq(escaped[1].get_str(2), "billing")
}
