///|
/// Layer 1 (Heterogeneous Ground-Truth Calibration) & Layer 5 (8 Human-Readable
/// Golden Samples) calibrating `RefOracle` BEFORE Stage 4 engine coding begins.

///|
fn run_oracle_checked(
  src : String,
  widen_delay~ : Int32 = 3,
) -> RefOracle raise {
  ignore(validate_program(src))
  let o = new_ref_oracle(widen_delay~)
  o.load_program(src)
  ignore(o.run())
  assert_true(o.verify_fixpoint_closure())
  o
}

///|
/// Layer 1.1: Independent 15-line Floyd-Warshall calibrating `RefOracle` on
/// cyclic + zero-weight `Min<Int>` and `Min<Float>` shortest paths.
test "Layer 1.1 ground truth: Floyd-Warshall vs RefOracle (Min<Int> & Min<Float>)" {
  let n = 4
  let inf_i = 1_000_000_000L
  let edges_i : Array[(Int32, Int32, Int64)] = [
    (0, 1, 4L),
    (0, 2, 10L),
    (1, 2, 2L),
    (2, 3, 1L),
    (3, 1, 0L), // zero-weight cycle 1 -> 2 -> 3 -> 1 (positive total weight 3)
    (2, 0, 5L),
  ]
  // Independent textbook Floyd-Warshall (direct edges + paths of length >= 1)
  let fw = Array::makei(n, fn(_) { Array::make(n, inf_i) })
  for e in edges_i {
    if e.2 < fw[e.0][e.1] {
      fw[e.0][e.1] = e.2
    }
  }
  for k = 0; k < n; k = k + 1 {
    for i = 0; i < n; i = i + 1 {
      for j = 0; j < n; j = j + 1 {
        if fw[i][k] < inf_i &&
          fw[k][j] < inf_i &&
          fw[i][k] + fw[k][j] < fw[i][j] {
          fw[i][j] = fw[i][k] + fw[k][j]
        }
      }
    }
  }
  let src =
    #|rel Edge(u: Int, v: Int, w: Int).
    #|lat Dist(u: Int, v: Int; c: Min<Int>).
    #|Edge(0, 1, 4). Edge(0, 2, 10). Edge(1, 2, 2). Edge(2, 3, 1). Edge(3, 1, 0). Edge(2, 0, 5).
    #|Dist(u, v; w) :- Edge(u, v, w).
    #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
  let o = run_oracle_checked(src)
  let expected_i : Array[Array[Value]] = []
  for i = 0; i < n; i = i + 1 {
    for j = 0; j < n; j = j + 1 {
      if fw[i][j] < inf_i {
        expected_i.push([Int(i.to_int64()), Int(j.to_int64()), Int(fw[i][j])])
      }
    }
  }
  assert_eq(o.query("Dist"), expected_i)

  // Float Floyd-Warshall with exact binary fractions (0.5, 0.25, 1.5)
  let src_f =
    #|rel EdgeF(u: Int, v: Int, w: Float).
    #|lat DistF(u: Int, v: Int; c: Min<Float>).
    #|EdgeF(0, 1, 1.5). EdgeF(1, 2, 0.25). EdgeF(0, 2, 2.0). EdgeF(2, 3, 0.5).
    #|DistF(u, v; w) :- EdgeF(u, v, w).
    #|DistF(u, z; d + w) :- DistF(u, v; d), EdgeF(v, z, w).
  let of = run_oracle_checked(src_f)
  assert_eq(of.query("DistF"), [
    [Int(0L), Int(1L), Float(1.5)],
    [Int(0L), Int(2L), Float(1.75)],
    [Int(0L), Int(3L), Float(2.25)],
    [Int(1L), Int(2L), Float(0.25)],
    [Int(1L), Int(3L), Float(0.75)],
    [Int(2L), Int(3L), Float(0.5)],
  ])
}

///|
/// Layer 1.2: Independent Topological DP calibrating `Max<Int>` longest DAG path.
test "Layer 1.2 ground truth: Topological DP vs RefOracle (Max<Int> critical path)" {
  let n = 5
  let dag : Array[(Int32, Int32, Int64)] = [
    (0, 1, 3L),
    (0, 2, 2L),
    (1, 3, 4L),
    (2, 3, 6L),
    (2, 4, 1L),
    (3, 4, 5L),
  ]
  // Independent DP in topological order 0..4
  let dp = Array::make(n, -1L)
  dp[0] = 0L
  for u = 0; u < n; u = u + 1 {
    if dp[u] >= 0L {
      for e in dag {
        if e.0 == u && dp[u] + e.2 > dp[e.1] {
          dp[e.1] = dp[u] + e.2
        }
      }
    }
  }
  let src =
    #|rel Dag(u: Int, v: Int, w: Int).
    #|lat Longest(u: Int; d: Max<Int>).
    #|Dag(0, 1, 3). Dag(0, 2, 2). Dag(1, 3, 4). Dag(2, 3, 6). Dag(2, 4, 1). Dag(3, 4, 5).
    #|Longest(0; 0).
    #|Longest(v; d + w) :- Longest(u; d), Dag(u, v, w).
  let o = run_oracle_checked(src)
  let expected : Array[Array[Value]] = []
  for i = 0; i < n; i = i + 1 {
    expected.push([Int(i.to_int64()), Int(dp[i])])
  }
  // 0:0, 1:3, 2:2, 3:max(7,8)=8, 4:max(3,13)=13
  assert_eq(o.query("Longest"), expected)
}

///|
/// Layer 1.3: Independent BFS reachability + set closure calibrating `SetUnion` & `BoolOr`.
test "Layer 1.3 ground truth: BFS set closure vs RefOracle (SetUnion & BoolOr)" {
  let adj : Array[Array[Int32]] = [[1, 2], [2], [0, 3], []]
  let bfs_sets : Array[Array[Value]] = Array::makei(4, fn(start) {
    let seen = Array::make(4, false)
    let q : Array[Int32] = [start]
    seen[start] = true
    let mut head = 0
    while head < q.length() {
      let u = q[head]
      head += 1
      for v in adj[u] {
        if !seen[v] {
          seen[v] = true
          q.push(v)
        }
      }
    }
    let out : Array[Value] = []
    for i = 0; i < 4; i = i + 1 {
      if seen[i] {
        out.push(Int(i.to_int64()))
      }
    }
    out
  })
  let src =
    #|rel Node(u: Int).
    #|rel Edge(u: Int, v: Int).
    #|lat ReachSet(u: Int; s: SetUnion).
    #|lat CanHit3(u: Int; ok: BoolOr).
    #|Node(0). Node(1). Node(2). Node(3).
    #|Edge(0, 1). Edge(0, 2). Edge(1, 2). Edge(2, 0). Edge(2, 3).
    #|ReachSet(u; set[u]) :- Node(u).
    #|ReachSet(u; union(s1, s2)) :- Edge(u, v), ReachSet(u; s1), ReachSet(v; s2).
    #|CanHit3(u; false) :- Node(u).
    #|CanHit3(u; true) :- ReachSet(u; s), 3 in s.
  let o = run_oracle_checked(src)
  assert_eq(o.query("ReachSet"), [
    [Int(0L), Set(bfs_sets[0])],
    [Int(1L), Set(bfs_sets[1])],
    [Int(2L), Set(bfs_sets[2])],
    [Int(3L), Set(bfs_sets[3])],
  ])
  assert_eq(o.query("CanHit3"), [
    [Int(0L), Bool(true)],
    [Int(1L), Bool(true)],
    [Int(2L), Bool(true)],
    [Int(3L), Bool(true)],
  ])
}

///|
/// Layer 1.4: 4-node exhaustive Boolean lattice (`BoolOr` & `BoolAnd` with `!b`, `b == false`, `b == true`).
test "Layer 1.4 ground truth: 4-node exhaustive BoolOr & BoolAnd vs RefOracle" {
  // Hand-verified 4-node circuit:
  // AllTrue starts with 0=true, 1=true, 2=false, 3=true; edges 0->1, 1->3, 2->1
  // Under BoolAnd (true < false): node 2=false propagates to 1 -> false, then to 3 -> false; node 0 stays true.
  // Propagate `!b` (monotone BoolAnd -> BoolOr) into `HasFalse`.
  let src =
    #|rel Edge(u: Int, v: Int).
    #|lat AllOk(u: Int; ok: BoolAnd).
    #|lat AnyBad(u: Int; bad: BoolOr).
    #|Edge(0, 1). Edge(1, 3). Edge(2, 1).
    #|AllOk(0; true). AllOk(1; true). AllOk(2; false). AllOk(3; true).
    #|AllOk(v; b) :- AllOk(u; b), Edge(u, v).
    #|AnyBad(u; false) :- AllOk(u; _).
    #|AnyBad(u; true) :- AllOk(u; b), !b.
    #|AnyBad(v; true) :- AnyBad(u; bad), bad == true, Edge(u, v).
  let o = run_oracle_checked(src)
  assert_eq(o.query("AllOk"), [
    [Int(0L), Bool(true)],
    [Int(1L), Bool(false)],
    [Int(2L), Bool(false)],
    [Int(3L), Bool(false)],
  ])
  assert_eq(o.query("AnyBad"), [
    [Int(0L), Bool(false)],
    [Int(1L), Bool(true)],
    [Int(2L), Bool(true)],
    [Int(3L), Bool(true)],
  ])
}

///|
/// Layer 1.5: Hand-calculated Constant Propagation (`Flat<Int>`) + Interval Widening (Unified Round 1).
test "Layer 1.5 ground truth: hand-calculated Flat constant prop & Interval widening" {
  // Textbook constant propagation:
  // x = 5 (constant), y = 10 or 20 (Top), z = flat_add(x, 3) = 8,
  // w = flat_mul(y, 0) = 0 (zero-absorbing!), u = flat_add(x, y) = Top
  let src_flat =
    #|lat Val(v: Str; c: Flat<Int>).
    #|rel Exact(v: Str, n: Int).
    #|Val("x"; 5).
    #|Val("y"; 10). Val("y"; 20).
    #|Val("z"; flat_add(cx, 3)) :- Val("x"; cx).
    #|Val("w"; flat_mul(cy, 0)) :- Val("y"; cy).
    #|Val("u"; flat_add(cx, cy)) :- Val("x"; cx), Val("y"; cy).
    #|Exact(v, flat_unwrap(c)) :- Val(v; c).
  let of = run_oracle_checked(src_flat)
  assert_eq(of.query("Val"), [
    [Str("u"), Top],
    [Str("w"), Int(0L)],
    [Str("x"), Int(5L)],
    [Str("y"), Top],
    [Str("z"), Int(8L)],
  ])
  // `flat_unwrap(Top)` yields Skip -> "u" and "y" omitted from Exact!
  assert_eq(of.query("Exact"), [
    [Str("w"), Int(0L)],
    [Str("x"), Int(5L)],
    [Str("z"), Int(8L)],
  ])

  // Hand-calculated Interval widening (widen_delay = 3):
  // Initial EDB: Iv("i"; [0, 0]) (upgrades=0)
  // Rule: Iv("i"; iv_add(a, iv(1, 1))) :- Iv("i"; a).
  // Round 1: [0,0] ⊔ [1,1] = [0,1] (upgrades=1 <= 3, join)
  // Round 2: [0,1] ⊔ [1,2] = [0,2] (upgrades=2 <= 3, join)
  // Round 3: [0,2] ⊔ [1,3] = [0,3] (upgrades=3 <= 3, join)
  // Round 4: [0,3] ⊔ [1,4] = [0,4] (upgrades=4 > 3 -> widen([0,3], [0,4]) = [0, +inf])
  // Round 5: [0, +inf] ⊔ [1, +inf] = [0, +inf] (converged!)
  let src_iv =
    #|lat Iv(v: Str; r: Interval).
    #|Iv("i"; iv_point(0)).
    #|Iv("e"; IntervalEmpty).
    #|Iv("i"; iv_add(a, iv(1, 1))) :- Iv("i"; a).
    #|Iv("e"; iv_mul(a, iv_top())) :- Iv("e"; a).
  let oi = run_oracle_checked(src_iv, widen_delay=3)
  assert_eq(oi.query("Iv"), [
    [Str("e"), IntervalEmpty],
    [Str("i"), Interval(lo=Some(0L), hi=None)],
  ])
  assert_eq(oi.stats.widening_applied, 1)
  assert_eq(oi.stats.max_stratum_rounds, 5)

  // Counterexample #2 verification (Unified Round 1 with widen_delay = 1):
  // Base rule `Iv("b"; iv(n, n)) :- Seed("b", n)` fires in Round 1 together with
  // recursive rule `Iv("a"; iv(1, 1)) :- Iv("a"; v)` -> Round 1: a=[0,1] (up=1), b=[10,10] (new);
  // Round 2: a=[0,1] ⊔ [10,10]=[0,10] (up=2 > 1 -> widens to [0, +inf])!
  let src_r1 =
    #|rel Seed(x: Str, n: Int).
    #|lat Iv(x: Str; v: Interval).
    #|Seed("b", 10).
    #|Iv("a"; iv(0, 0)).
    #|Iv("b"; iv(n, n)) :- Seed("b", n).
    #|Iv("a"; iv(1, 1)) :- Iv("a"; v).
    #|Iv("a"; v) :- Iv("b"; v).
  let or1 = run_oracle_checked(src_r1, widen_delay=1)
  assert_eq(or1.query("Iv"), [
    [Str("a"), Interval(lo=Some(0L), hi=None)],
    [Str("b"), Interval(lo=Some(10L), hi=Some(10L))],
  ])
}

///|
/// Layer 1.6: Exact 5-case mirror of `tests/test_oracle_sqlite.py` (SQLite recursive CTEs).
test "Layer 1.6 ground truth: exact match against SQLite recursive CTE suite (5 cases)" {
  // Case 1: Cyclic transitive closure
  let o1 = run_oracle_checked(
    (
      #|rel Edge(a: Str, b: Str).
      #|rel Reach(x: Str, y: Str).
      #|Edge("a", "b"). Edge("b", "c"). Edge("c", "a"). Edge("c", "d").
      #|Reach(x, y) :- Edge(x, y).
      #|Reach(x, z) :- Reach(x, y), Edge(y, z).
    ),
  )
  assert_eq(o1.query("Reach"), [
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

  // Case 2: Same-Generation (non-linear)
  let o2 = run_oracle_checked(
    (
      #|rel Parent(p: Str, c: Str).
      #|rel Sg(x: Str, y: Str).
      #|Parent("r", "a"). Parent("r", "b").
      #|Parent("a", "c"). Parent("a", "d"). Parent("b", "e").
      #|Parent("c", "f"). Parent("e", "g").
      #|Sg(x, y) :- Parent(p, x), Parent(p, y).
      #|Sg(x, y) :- Sg(a, b), Parent(a, x), Parent(b, y).
    ),
  )
  assert_eq(o2.query("Sg"), [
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
    [Str("f"), Str("f")],
    [Str("f"), Str("g")],
    [Str("g"), Str("f")],
    [Str("g"), Str("g")],
  ])

  // Case 3: Stratified negation (Unreachable)
  let o3 = run_oracle_checked(
    (
      #|rel Node(n: Str).
      #|rel Edge(a: Str, b: Str).
      #|rel ReachFromA(x: Str).
      #|rel Unreachable(x: Str).
      #|Node("a"). Node("b"). Node("c"). Node("d"). Node("e").
      #|Edge("a", "b"). Edge("b", "c"). Edge("d", "e").
      #|ReachFromA("a").
      #|ReachFromA(y) :- ReachFromA(x), Edge(x, y).
      #|Unreachable(x) :- Node(x), not ReachFromA(x).
    ),
  )
  assert_eq(o3.query("Unreachable"), [[Str("d")], [Str("e")]])

  // Case 4: Grouped aggregation with empty group
  let o4 = run_oracle_checked(
    (
      #|rel Dept(d: Str).
      #|rel Emp(d: Str, name: Str, sal: Int).
      #|rel CountSum(d: Str, c: Int, s: Int).
      #|rel MinMax(d: Str, lo: Int, hi: Int).
      #|Dept("eng"). Dept("hr"). Dept("empty").
      #|Emp("eng", "alice", 100). Emp("eng", "bob", 150). Emp("hr", "carol", 80).
      #|CountSum(d, c, s) :- Dept(d), let c = agg count() over Emp(d, _, _), let s = agg sum(w) over Emp(d, _, w).
      #|MinMax(d, lo, hi) :- Dept(d), let lo = agg min(w) over Emp(d, _, w), let hi = agg max(w) over Emp(d, _, w).
    ),
  )
  assert_eq(o4.query("CountSum"), [
    [Str("empty"), Int(0L), Int(0L)],
    [Str("eng"), Int(2L), Int(250L)],
    [Str("hr"), Int(1L), Int(80L)],
  ])
  assert_eq(o4.query("MinMax"), [
    [Str("eng"), Int(100L), Int(150L)],
    [Str("hr"), Int(80L), Int(80L)],
  ])

  // Case 5: Chained aggregation (`agg1 -> let -> agg2`)
  let o5 = run_oracle_checked(
    (
      #|rel Node(x: Int).
      #|rel Edge(u: Int, v: Int).
      #|rel Out(x: Int, n: Int, m: Int).
      #|Node(0). Node(1). Node(2). Node(3).
      #|Edge(0, 1). Edge(0, 2). Edge(1, 2). Edge(2, 3). Edge(3, 0). Edge(3, 1). Edge(3, 2).
      #|Out(x, n, m) :- Node(x), let n = agg count() over Edge(x, _), let y = n + 1, let m = agg count() over Edge(y, _).
    ),
  )
  assert_eq(o5.query("Out"), [
    [Int(0L), Int(2L), Int(3L)],
    [Int(1L), Int(1L), Int(1L)],
    [Int(2L), Int(1L), Int(1L)],
    [Int(3L), Int(3L), Int(0L)],
  ])
}

///|
/// Layer 1.7: Non-associative Float `agg sum` logical PK order + Mutually
/// Recursive SCC (`|SCC| >= 2`: both `rel <-> rel` and `lat <-> lat`).
test "Layer 1.7 ground truth: Float agg sum PK order & mutually recursive SCCs (rel<->rel, lat<->lat)" {
  // 1. Non-associative Float `agg sum` ([1e16, -1e16, 1.0]):
  // Canonical logical PK order `"a" < "b" < "c"`: ((1e16 + -1e16) + 1.0) == 1.0
  // (Whereas sorting by float value would fold ((-1e16 + 1.0) + 1e16) == 0.0!)
  let src_flt_a =
    #|rel Row(k: Str, v: Float).
    #|rel Sum(s: Float).
    #|Row("a", 1.0e16). Row("b", -1.0e16). Row("c", 1.0).
    #|Sum(s) :- let s = agg sum(v) over Row(_, v).
  assert_eq(run_oracle_checked(src_flt_a).query("Sum"), [[Float(1.0)]])
  // Reversed EDB insertion order must STILL fold in logical PK order `"a" < "b" < "c"` -> 1.0!
  let src_flt_a_rev =
    #|rel Row(k: Str, v: Float).
    #|rel Sum(s: Float).
    #|Row("c", 1.0). Row("b", -1.0e16). Row("a", 1.0e16).
    #|Sum(s) :- let s = agg sum(v) over Row(_, v).
  assert_eq(run_oracle_checked(src_flt_a_rev).query("Sum"), [[Float(1.0)]])
  // Moving 1.0 to key `"a"` gives logical PK fold ((1.0 + 1e16) + -1e16) == 0.0!
  let src_flt_b =
    #|rel Row(k: Str, v: Float).
    #|rel Sum(s: Float).
    #|Row("a", 1.0). Row("b", 1.0e16). Row("c", -1.0e16).
    #|Sum(s) :- let s = agg sum(v) over Row(_, v).
  assert_eq(run_oracle_checked(src_flt_b).query("Sum"), [[Float(0.0)]])

  // 2. Mutually recursive `rel <-> rel` (`|SCC| == 2`): Even/Odd parity reachability
  // Graph: 0->1, 1->2, 2->0 (3-cycle), 2->3 (tail), plus isolated 4->5 (bipartite pair)
  let adj_p : Array[Array[Int32]] = [[1], [2], [0, 3], [], [5], []]
  let n_p = 6
  let exp_odd : Array[Array[Value]] = []
  let exp_even : Array[Array[Value]] = []
  for start = 0; start < n_p; start = start + 1 {
    let seen_even = Array::make(n_p, false)
    let seen_odd = Array::make(n_p, false)
    let q : Array[(Int32, Bool)] = []
    for v in adj_p[start] {
      if !seen_odd[v] {
        seen_odd[v] = true
        q.push((v, true))
      }
    }
    let mut head = 0
    while head < q.length() {
      let (u, is_odd) = q[head]
      head += 1
      for v in adj_p[u] {
        if is_odd {
          if !seen_even[v] {
            seen_even[v] = true
            q.push((v, false))
          }
        } else if !seen_odd[v] {
          seen_odd[v] = true
          q.push((v, true))
        }
      }
    }
    for v = 0; v < n_p; v = v + 1 {
      if seen_odd[v] {
        exp_odd.push([Int(start.to_int64()), Int(v.to_int64())])
      }
      if seen_even[v] {
        exp_even.push([Int(start.to_int64()), Int(v.to_int64())])
      }
    }
  }
  let src_rel_scc =
    #|rel Edge(u: Int, v: Int).
    #|rel Odd(u: Int, v: Int).
    #|rel Even(u: Int, v: Int).
    #|Edge(0, 1). Edge(1, 2). Edge(2, 0). Edge(2, 3). Edge(4, 5).
    #|Odd(u, v) :- Edge(u, v).
    #|Even(u, z) :- Odd(u, v), Edge(v, z).
    #|Odd(u, z) :- Even(u, v), Edge(v, z).
  let plan_rel_scc = validate_program(src_rel_scc)
  let mut has_rel_scc2 = false
  for st in plan_rel_scc.strata {
    if st.is_recursive && st.relations.length() == 2 {
      has_rel_scc2 = true
    }
  }
  assert_true(has_rel_scc2)
  let o_rscc = run_oracle_checked(src_rel_scc)
  assert_eq(o_rscc.query("Odd"), exp_odd)
  assert_eq(o_rscc.query("Even"), exp_even)

  // 3. Mutually recursive `lat <-> lat` (`|SCC| == 2`): Parity Min<Int> shortest paths
  let n_w = 4
  let inf = 1_000_000_000L
  let w_edges : Array[(Int32, Int32, Int64)] = [
    (0, 1, 3L),
    (1, 2, 2L),
    (2, 0, 4L),
    (2, 3, 1L),
    (0, 2, 10L),
  ]
  // Independent 2-parity Bellman-Ford (`dist[u][v][0] = even-hop`, `dist[u][v][1] = odd-hop`)
  let d_even = Array::makei(n_w, fn(_) { Array::make(n_w, inf) })
  let d_odd = Array::makei(n_w, fn(_) { Array::make(n_w, inf) })
  for e in w_edges {
    if e.2 < d_odd[e.0][e.1] {
      d_odd[e.0][e.1] = e.2
    }
  }
  for _iter = 0; _iter < 2 * n_w; _iter = _iter + 1 {
    for u = 0; u < n_w; u = u + 1 {
      for e in w_edges {
        if d_odd[u][e.0] < inf && d_odd[u][e.0] + e.2 < d_even[u][e.1] {
          d_even[u][e.1] = d_odd[u][e.0] + e.2
        }
        if d_even[u][e.0] < inf && d_even[u][e.0] + e.2 < d_odd[u][e.1] {
          d_odd[u][e.1] = d_even[u][e.0] + e.2
        }
      }
    }
  }
  let exp_odd_d : Array[Array[Value]] = []
  let exp_even_d : Array[Array[Value]] = []
  for u = 0; u < n_w; u = u + 1 {
    for v = 0; v < n_w; v = v + 1 {
      if d_odd[u][v] < inf {
        exp_odd_d.push([Int(u.to_int64()), Int(v.to_int64()), Int(d_odd[u][v])])
      }
      if d_even[u][v] < inf {
        exp_even_d.push([
          Int(u.to_int64()),
          Int(v.to_int64()),
          Int(d_even[u][v]),
        ])
      }
    }
  }
  let src_lat_scc =
    #|rel Edge(u: Int, v: Int, w: Int).
    #|lat OddDist(u: Int, v: Int; c: Min<Int>).
    #|lat EvenDist(u: Int, v: Int; c: Min<Int>).
    #|Edge(0, 1, 3). Edge(1, 2, 2). Edge(2, 0, 4). Edge(2, 3, 1). Edge(0, 2, 10).
    #|OddDist(u, v; w) :- Edge(u, v, w).
    #|EvenDist(u, z; d + w) :- OddDist(u, v; d), Edge(v, z, w).
    #|OddDist(u, z; d + w) :- EvenDist(u, v; d), Edge(v, z, w).
  let plan_lat_scc = validate_program(src_lat_scc)
  let mut has_lat_scc2 = false
  for st in plan_lat_scc.strata {
    if st.is_recursive && st.relations.length() == 2 {
      has_lat_scc2 = true
    }
  }
  assert_true(has_lat_scc2)
  let o_lscc = run_oracle_checked(src_lat_scc)
  assert_eq(o_lscc.query("OddDist"), exp_odd_d)
  assert_eq(o_lscc.query("EvenDist"), exp_even_d)
}

///|
/// Layer 5: 8 Human-Readable Golden Samples (DSL -> verified output snapshots)
/// for semantic sign-off before Stage 4 coding begins.
test "Layer 5 golden snapshots: 8 canonical semantic showcases" {
  // Golden 1: Cyclic shortest path (`Min<Int>`)
  let g1 = run_oracle_checked(
    (
      #|rel Edge(u: Str, v: Str, w: Int).
      #|lat Dist(u: Str, v: Str; c: Min<Int>).
      #|Edge("a", "b", 4). Edge("a", "c", 10). Edge("b", "c", 2). Edge("c", "a", 1).
      #|Dist(u, v; w) :- Edge(u, v, w).
      #|Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).
    ),
  )
  assert_eq(
    oracle_format_rows("Dist", g1.query("Dist")),
    (
      #|Dist (9 rows):
      #|  ("a", "a", 7)
      #|  ("a", "b", 4)
      #|  ("a", "c", 6)
      #|  ("b", "a", 3)
      #|  ("b", "b", 7)
      #|  ("b", "c", 2)
      #|  ("c", "a", 1)
      #|  ("c", "b", 5)
      #|  ("c", "c", 7)
      #|
    ),
  )

  // Golden 2: Stratified negation (non-empty) + chained aggregation + empty group
  let g2 = run_oracle_checked(
    (
      #|rel Node(x: Int). rel Edge(u: Int, v: Int).
      #|rel Isolated(x: Int). rel Chain(x: Int, deg: Int, next_deg: Int).
      #|Node(0). Node(1). Node(2). Node(3). Node(4).
      #|Edge(0, 1). Edge(0, 2). Edge(1, 2). Edge(3, 0).
      #|Isolated(x) :- Node(x), not Edge(x, _), not Edge(_, x).
      #|Chain(x, n, m) :- Node(x), let n = agg count() over Edge(x, _), let y = n + 1, let m = agg count() over Edge(y, _).
    ),
  )
  assert_eq(
    oracle_format_rows("Isolated", g2.query("Isolated")),
    (
      #|Isolated (1 rows):
      #|  (4)
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("Chain", g2.query("Chain")),
    (
      #|Chain (5 rows):
      #|  (0, 2, 1)
      #|  (1, 1, 0)
      #|  (2, 0, 1)
      #|  (3, 1, 0)
      #|  (4, 0, 1)
      #|
    ),
  )

  // Golden 3: Interval arithmetic, `IntervalEmpty`, same-SCC predicates, & widening
  let g3 = run_oracle_checked(
    (
      #|lat Iv(v: Str; r: Interval).
      #|rel HasZero(v: Str).
      #|Iv("loop"; iv(0, 0)).
      #|Iv("empty"; IntervalEmpty).
      #|Iv("loop"; iv_add(a, iv(2, 2))) :- Iv("loop"; a), iv_not_empty(a), iv_lo_le(a, 0).
      #|HasZero(v) :- Iv(v; a), iv_contains(a, 0).
    ),
  )
  assert_eq(
    oracle_format_rows("Iv", g3.query("Iv")),
    (
      #|Iv (2 rows):
      #|  ("empty", IntervalEmpty)
      #|  ("loop", [0, +inf])
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("HasZero", g3.query("HasZero")),
    (
      #|HasZero (1 rows):
      #|  ("loop")
      #|
    ),
  )

  // Golden 4: Constant propagation, `flat_mul(Top, 0) = 0`, & cross-stratum `flat_unwrap`
  let g4 = run_oracle_checked(
    (
      #|lat C(v: Str; c: Flat<Int>).
      #|rel Known(v: Str, n: Int).
      #|C("a"; 7). C("b"; 1). C("b"; 2).
      #|C("z"; flat_mul(cb, 0)) :- C("b"; cb).
      #|C("p"; flat_mul(cb, 3)) :- C("b"; cb).
      #|Known(v, flat_unwrap(c)) :- C(v; c).
    ),
  )
  assert_eq(
    oracle_format_rows("C", g4.query("C")),
    (
      #|C (4 rows):
      #|  ("a", 7)
      #|  ("b", Top)
      #|  ("p", Top)
      #|  ("z", 0)
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("Known", g4.query("Known")),
    (
      #|Known (2 rows):
      #|  ("a", 7)
      #|  ("z", 0)
      #|
    ),
  )

  // Golden 5: Kleene 3VL `Skip` (`Skip || true == true`, `!Skip == Skip`, `FactStmt` `Skip`)
  let g5 = run_oracle_checked(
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
  assert_eq(
    oracle_format_rows("OrKeep", g5.query("OrKeep")),
    (
      #|OrKeep (2 rows):
      #|  ("k1")
      #|  ("k2")
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("NotDrop", g5.query("NotDrop")),
    (
      #|NotDrop (1 rows):
      #|  ("k2")
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("FactSkip", g5.query("FactSkip")),
    (
      #|FactSkip (1 rows):
      #|  ("kept", 42)
      #|
    ),
  )

  // Golden 6: `ColType::Any` empty `agg sum` (`Int(0)`) + 128-bit `[MIN,MIN,MAX,MAX] -> -2L`
  let g6 = run_oracle_checked(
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
  assert_eq(
    oracle_format_rows("AnySum", g6.query("AnySum")),
    (
      #|AnySum (2 rows):
      #|  ("empty", 0)
      #|  ("nums", 30)
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("ExactSum", g6.query("ExactSum")),
    (
      #|ExactSum (1 rows):
      #|  (-2)
      #|
    ),
  )

  // Golden 7: `LatTable` exact `(key, val)` retract + 0-arity `rel` & 0-key `lat`
  let g7 = new_ref_oracle()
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
  ignore(g7.add_fact("Cost", [Str("a"), Int(10L)]))
  ignore(g7.add_fact("Cost", [Str("a"), Int(5L)]))
  ignore(g7.run())
  assert_eq(g7.query("Cost"), [[Str("a"), Int(5L)]])
  assert_eq(g7.query("HasAlert"), [[]])
  // Exact retract of ("a", 5) restores ("a", 10) and retracts HasAlert()!
  assert_true(g7.retract("Cost", [Str("a"), Int(5L)]))
  ignore(g7.run())
  assert_eq(g7.query("Cost"), [[Str("a"), Int(10L)]])
  assert_eq(g7.query("HasAlert"), [])
  assert_eq(g7.query("Alert"), [[Bool(false)]])

  // Golden 8: Custom threshold-widening lattice (`widen(old, joined)`) + UTF-16 `str_len("😀") == 2`
  let g8 = new_ref_oracle(widen_delay=1)
  let threshold_ops : OracleLatticeOps = {
    join: (a, b) => {
      let ia = oracle_to_lattice_interval(a)
      let ib = oracle_to_lattice_interval(b)
      oracle_from_lattice_interval(@lattice.Lattice::join(ia, ib))
    },
    leq: None,
    widen: Some((old, joined) => {
      // Jumps to [-inf, +inf] if joined width > 10, else standard Cousot widening
      match joined {
        Interval(lo=Some(l), hi=Some(h)) if h - l > 10L =>
          Interval(lo=None, hi=None)
        _ => {
          let ia = oracle_to_lattice_interval(old)
          let ib = oracle_to_lattice_interval(joined)
          oracle_from_lattice_interval(@lattice.WideningLattice::widen(ia, ib))
        }
      }
    }),
    narrow: None,
  }
  g8.register_lattice("ThreshIv", threshold_ops)
  g8.register_fn("thresh_iv", 2, args => {
    match (args[0], args[1]) {
      (Int(lo), Int(hi)) => Interval(lo=Some(lo), hi=Some(hi))
      _ => raise DatalogError::type_mismatch("thresh_iv expects (Int, Int)")
    }
  })
  g8.register_fn("thresh_add", 2, args => {
    match args[1] {
      Int(d) =>
        oracle_iv_arith("iv_add", args[0], Interval(lo=Some(d), hi=Some(d)))
      _ =>
        raise DatalogError::type_mismatch("thresh_add expects (Interval, Int)")
    }
  })
  let g8_src =
    #|rel Txt(s: Str).
    #|rel Len(s: Str, n: Int).
    #|lat T(k: Str; v: ThreshIv).
    #|Txt("😀"). Txt("abc").
    #|Len(s, str_len(s)) :- Txt(s).
    #|T("x"; thresh_iv(0, 4)).
    #|T("x"; thresh_add(v, 4)) :- T("x"; v).
  let g8_env = empty_check_env()
  g8_env.custom_lattices["ThreshIv"] = true
  g8_env.custom_fns["thresh_iv"] = (2, false)
  g8_env.custom_fns["thresh_add"] = (2, true)
  ignore(check_program(parse_program(g8_src), [], [], g8_env))
  g8.load_program(g8_src)
  ignore(g8.run())
  assert_true(g8.verify_fixpoint_closure())
  // Round 1: [0,4] ⊔ [4,8] = [0,8] (up=1 <= 1); Round 2: [0,8] ⊔ [4,12] = [0,12] (width 12 > 10 -> [-inf, +inf]!)
  assert_eq(
    oracle_format_rows("T", g8.query("T")),
    (
      #|T (1 rows):
      #|  ("x", [-inf, +inf])
      #|
    ),
  )
  assert_eq(
    oracle_format_rows("Len", g8.query("Len")),
    (
      #|Len (2 rows):
      #|  ("abc", 3)
      #|  ("😀", 2)
      #|
    ),
  )
}
