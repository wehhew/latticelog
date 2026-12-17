///|
/// Layer 2: Valid-by-Construction (VbC) High-Collision Program Generator,
/// Fixpoint Closure Self-Check, `queryFuzz` Metamorphic Rewriter, & 10%
/// Adversarial Error/Boundary Suite — calibrating both Stage 3.5 frontend
/// and clean-room `RefOracle` BEFORE Stage 4 Engine coding begins.

///|
priv struct VbcProgram {
  decls : Array[String]
  facts : Array[String]
  rules : Array[(String, Array[String])] // (head, body_items)
  query_rels : Array[String]
  uses_custom_lattice : Bool
  uses_custom_fn : Bool
  retract_probe : (String, Array[Value])? // live-graph fact to add+retract round-trip
  aux_split : (Array[String], Int32, Array[(String, Array[String])])? // (extra_decls, rule_idx, replacement_rules)
}

///|
fn render_vbc(p : VbcProgram) -> String {
  let buf = StringBuilder()
  for d in p.decls {
    buf.write_string(d)
    buf.write_char('\n')
  }
  for f in p.facts {
    buf.write_string(f)
    buf.write_char('\n')
  }
  for r in p.rules {
    buf.write_string(r.0)
    buf.write_string(" :- ")
    for i = 0; i < r.1.length(); i = i + 1 {
      if i > 0 {
        buf.write_string(", ")
      }
      buf.write_string(r.1[i])
    }
    buf.write_string(".\n")
  }
  buf.to_string()
}

///|
fn vbc_rng_int(rng : @splitmix.RandomState, bound : Int32) -> Int32 {
  let u = rng.next_uint()
  (u % bound.reinterpret_as_uint()).reinterpret_as_int()
}

///|
fn make_threshold_iv_ops() -> OracleLatticeOps {
  {
    join: (a, b) => {
      let ia = oracle_to_lattice_interval(a)
      let ib = oracle_to_lattice_interval(b)
      oracle_from_lattice_interval(@lattice.Lattice::join(ia, ib))
    },
    leq: None,
    widen: Some((old, joined) => {
      match joined {
        Interval(lo=Some(l), hi=Some(h)) if h - l > 12L =>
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
}

///|
/// Generates a valid-by-construction, high-collision multi-stratum program
/// spanning all 10 lattices, mutual recursion (`rel <-> rel`, `lat <-> lat`),
/// 0-arity/0-key, `not`, `agg` (including empty groups & chained `agg`),
/// `CheckLetEq`, Kleene 3VL `Skip`, guarded `/` & `%`, and `ColType::Any`.
fn gen_vbc_program(seed_idx : Int32, rng : @splitmix.RandomState) -> VbcProgram {
  let n_nodes = 3 + vbc_rng_int(rng, 3) // dense domain U in {3, 4, 5}
  let family = seed_idx % 12
  let decls : Array[String] = []
  let facts : Array[String] = []
  let rules : Array[(String, Array[String])] = []
  let query_rels : Array[String] = []
  let mut uses_custom_lattice = false
  let mut uses_custom_fn = false
  let mut retract_probe : (String, Array[Value])? = None
  let mut aux_split : (Array[String], Int32, Array[(String, Array[String])])? = None

  // Helper to emit a dense cyclic directed edge graph (guaranteed >= 1 cycle, all weights >= 1)
  let add_weighted_edges = fn(rel_name : String, as_float : Bool) -> Unit {
    for u = 0; u < n_nodes; u = u + 1 {
      let next_u = (u + 1) % n_nodes
      let w0 = 1 + vbc_rng_int(rng, 5)
      if as_float {
        facts.push("\{rel_name}(\{u}, \{next_u}, \{w0}.5).")
      } else {
        facts.push("\{rel_name}(\{u}, \{next_u}, \{w0}).")
      }
      for v = 0; v < n_nodes; v = v + 1 {
        if v != next_u && vbc_rng_int(rng, 100) < 40 {
          let w = 1 + vbc_rng_int(rng, 8)
          if as_float {
            facts.push("\{rel_name}(\{u}, \{v}, \{w}.25).")
          } else {
            facts.push("\{rel_name}(\{u}, \{v}, \{w}).")
          }
        }
      }
    }
  }

  match family {
    0 => {
      // Min<Int> cyclic SSSP + CheckLetEq + chained `agg` + 0-arity
      decls.push("rel Node(x: Int).")
      decls.push("rel Edge(u: Int, v: Int, w: Int).")
      decls.push("lat Dist(u: Int, v: Int; c: Min<Int>).")
      decls.push("rel ShortDeg(u: Int, deg: Int, nxt: Int).")
      decls.push("rel HasShort().")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Node(\{u}).")
      }
      add_weighted_edges("Edge", false)
      rules.push(("Dist(u, v; w)", ["Edge(u, v, w)"]))
      rules.push(("Dist(u, z; d + w)", ["Dist(u, v; d)", "Edge(v, z, w)"]))
      let lim = 4 + vbc_rng_int(rng, 8)
      rules.push(
        ("HasShort()", ["Dist(u, v; d)", "let v = u + 1", "d <= \{lim}"]),
      )
      rules.push(
        (
          "ShortDeg(u, n, m)",
          [
            "Node(u)", "let n = agg count() over Dist(u, _; _)", "let k = n - 1",
            "let m = agg count() over Edge(k, _, _)",
          ],
        ),
      )
      query_rels.push("Dist")
      query_rels.push("HasShort")
      query_rels.push("ShortDeg")
      // Live shortcut edge on existing nodes (0 -> 1, weight 0 < all EDB weights >= 1)
      retract_probe = Some(("Edge", [Int(0L), Int(1L), Int(0L)]))
      aux_split = Some(
        (
          ["rel AuxShort(u: Int, v: Int, d: Int)."],
          2,
          [
            ("AuxShort(u, v, d)", ["Dist(u, v; d)", "let v = u + 1"]),
            ("HasShort()", ["AuxShort(u, v, d)", "d <= \{lim}"]),
          ],
        ),
      )
    }
    1 => {
      // Max<Int> bounded monotone recursion (`min_val(d + w, cap)`) + stratified `agg sum/count`
      decls.push("rel Node(x: Int).")
      decls.push("rel Edge(u: Int, v: Int, w: Int).")
      decls.push("lat Score(u: Int; s: Max<Int>).")
      decls.push("rel Summary(c: Int, total: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Node(\{u}).")
      }
      add_weighted_edges("Edge", false)
      facts.push("Score(0; 1).")
      let cap = 20 + vbc_rng_int(rng, 25)
      rules.push(
        ("Score(v; min_val(s + w, \{cap}))", ["Score(u; s)", "Edge(u, v, w)"]),
      )
      rules.push(
        (
          "Summary(c, tot)",
          [
            "let c = agg count() over Score(_; _)", "let tot = agg sum(s) over Score(_; s)",
          ],
        ),
      )
      query_rels.push("Score")
      query_rels.push("Summary")
      // Live better lattice value on existing key 0 (strictly exceeds cap)
      retract_probe = Some(("Score", [Int(0L), Int((cap + 5).to_int64())]))
      aux_split = Some(
        (
          ["lat AuxScore(v: Int; s: Max<Int>)."],
          0,
          [
            (
              "AuxScore(v; min_val(s + w, \{cap}))",
              ["Score(u; s)", "Edge(u, v, w)"],
            ),
            ("Score(v; s)", ["AuxScore(v; s)"]),
          ],
        ),
      )
    }
    2 => {
      // Min<Float> + Max<Float> across two strata + logical-PK-sorted Float `agg sum`
      decls.push("rel EdgeF(u: Int, v: Int, w: Float).")
      decls.push("lat LowF(u: Int; c: Min<Float>).")
      decls.push("lat HighF(u: Int; c: Max<Float>).")
      decls.push("rel TotalLow(s: Float).")
      add_weighted_edges("EdgeF", true)
      facts.push("LowF(0; 0.0).")
      facts.push("HighF(0; 1.0).")
      rules.push(("LowF(v; d + w)", ["LowF(u; d)", "EdgeF(u, v, w)"]))
      rules.push(
        ("HighF(v; min_val(h + w, 25.0))", ["HighF(u; h)", "EdgeF(u, v, w)"]),
      )
      rules.push(("TotalLow(s)", ["let s = agg sum(c) over LowF(_; c)"]))
      query_rels.push("LowF")
      query_rels.push("HighF")
      query_rels.push("TotalLow")
      // Live strictly-better value on existing key 1 (-1.0 < all positive path costs)
      retract_probe = Some(("LowF", [Int(1L), Float(-1.0)]))
      aux_split = Some(
        (
          ["lat AuxLow(v: Int; c: Min<Float>)."],
          0,
          [
            ("AuxLow(v; d + w)", ["LowF(u; d)", "EdgeF(u, v, w)"]),
            ("LowF(v; c)", ["AuxLow(v; c)"]),
          ],
        ),
      )
    }
    3 => {
      // BoolOr + BoolAnd + 0-key `lat` + `!b` / `not` on lasso graph (node 0 stays Clean)
      decls.push("rel Node(x: Int).")
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat AllOk(u: Int; ok: BoolAnd).")
      decls.push("lat AnyBad(u: Int; bad: BoolOr).")
      decls.push("lat GlobalAlarm(; flag: BoolOr).")
      decls.push("rel Clean(u: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Node(\{u}).")
        facts.push("AllOk(\{u}; true).")
      }
      // Lasso: 0 -> 1, cycle on 1..n_nodes-1
      facts.push("Edge(0, 1).")
      for u = 1; u < n_nodes; u = u + 1 {
        let next_u = if u + 1 < n_nodes { u + 1 } else { 1 }
        facts.push("Edge(\{u}, \{next_u}).")
      }
      facts.push("AllOk(1; false).")
      rules.push(("AllOk(v; b)", ["AllOk(u; b)", "Edge(u, v)"]))
      rules.push(("AnyBad(u; false)", ["Node(u)"]))
      rules.push(("AnyBad(u; true)", ["AllOk(u; b)", "!b"]))
      rules.push(
        ("AnyBad(v; true)", ["AnyBad(u; b)", "b == true", "Edge(u, v)"]),
      )
      rules.push(("GlobalAlarm(; false)", ["1 == 1"]))
      rules.push(("GlobalAlarm(; true)", ["AnyBad(_; true)"]))
      rules.push(("Clean(u)", ["Node(u)", "not AnyBad(u; true)"]))
      query_rels.push("AllOk")
      query_rels.push("AnyBad")
      query_rels.push("GlobalAlarm")
      query_rels.push("Clean")
      // Live flip on existing clean node 0: AllOk(0; false) removes Clean(0)
      retract_probe = Some(("AllOk", [Int(0L), Bool(false)]))
      aux_split = Some(
        (
          ["rel AuxBad(u: Int)."],
          2,
          [
            ("AuxBad(u)", ["AllOk(u; b)", "!b"]),
            ("AnyBad(u; true)", ["AuxBad(u)"]),
          ],
        ),
      )
    }
    4 => {
      // SetUnion finite closure (`union`, `size`, `in`)
      decls.push("rel Node(x: Int).")
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat Reach(u: Int; s: SetUnion).")
      decls.push("rel BigReach(u: Int, sz: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Node(\{u}).")
        let next_u = (u + 1) % n_nodes
        facts.push("Edge(\{u}, \{next_u}).")
        if vbc_rng_int(rng, 100) < 35 {
          let v = vbc_rng_int(rng, n_nodes)
          facts.push("Edge(\{u}, \{v}).")
        }
      }
      // Existing upstream feeder node `n_nodes` -> 0 (not yet reachable from cycle)
      facts.push("Node(\{n_nodes}).")
      facts.push("Edge(\{n_nodes}, 0).")
      rules.push(("Reach(u; set[u])", ["Node(u)"]))
      rules.push(
        (
          "Reach(u; union(s1, s2))",
          ["Edge(u, v)", "Reach(u; s1)", "Reach(v; s2)"],
        ),
      )
      rules.push(
        ("BigReach(u, size(s))", ["Reach(u; s)", "0 in s", "size(s) >= 2"]),
      )
      query_rels.push("Reach")
      query_rels.push("BigReach")
      // Live shortcut edge `0 -> n_nodes` adds `n_nodes` to every cycle node's Reach set
      retract_probe = Some(("Edge", [Int(0L), Int(n_nodes.to_int64())]))
      aux_split = Some(
        (
          ["rel AuxZero(u: Int, s: Set)."],
          2,
          [
            ("AuxZero(u, s)", ["Reach(u; s)", "0 in s"]),
            ("BigReach(u, size(s))", ["AuxZero(u, s)", "size(s) >= 2"]),
          ],
        ),
      )
    }
    5 => {
      // Flat<Int> constant prop + `flat_mul(Top, 0)` + Kleene 3VL `Skip` (`||`, `flat_unwrap`)
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat Const(u: Int; c: Flat<Int>).")
      decls.push("rel Exact(u: Int, v: Int).")
      decls.push("rel EitherPos(u: Int, v: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Edge(\{u}, \{(u + 1) % n_nodes}).")
        let c1 = vbc_rng_int(rng, 5)
        facts.push("Const(\{u}; \{c1}).")
      }
      facts.push("Const(0; 1). Const(0; 2).") // forces Top on cycle
      facts.push("Const(\{n_nodes}; 5).") // stays constant 5
      rules.push(("Const(v; flat_add(c, 1))", ["Const(u; c)", "Edge(u, v)"]))
      rules.push(("Const(99; flat_mul(c, 0))", ["Const(0; c)"]))
      rules.push(("Exact(u, flat_unwrap(c))", ["Const(u; c)"]))
      rules.push(
        (
          "EitherPos(u, v)",
          [
            "Edge(u, v)", "Const(u; c1)", "Const(v; c2)", "(flat_unwrap(c1) >= 0 || flat_unwrap(c2) >= 0)",
          ],
        ),
      )
      query_rels.push("Const")
      query_rels.push("Exact")
      query_rels.push("EitherPos")
      // Live conflict on existing key `n_nodes`: 5 ⊔ 6 = Top removes it from Exact
      retract_probe = Some(("Const", [Int(n_nodes.to_int64()), Int(6L)]))
      aux_split = Some(
        (
          ["lat AuxConst(v: Int; c: Flat<Int>)."],
          0,
          [
            ("AuxConst(v; flat_add(c, 1))", ["Const(u; c)", "Edge(u, v)"]),
            ("Const(v; c)", ["AuxConst(v; c)"]),
          ],
        ),
      )
    }
    6 => {
      // Interval arithmetic + `IntervalEmpty` + recursive widening (guarantees widening_applied > 0!)
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat Iv(u: Int; r: Interval).")
      decls.push("rel Bounded(u: Int, lo: Int, hi: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Edge(\{u}, \{(u + 1) % n_nodes}).")
      }
      let step = 1 + vbc_rng_int(rng, 3)
      facts.push("Iv(0; iv(0, 0)).")
      facts.push("Iv(9; IntervalEmpty).")
      rules.push(
        (
          "Iv(v; iv_add(a, iv(\{step}, \{step})))",
          ["Iv(u; a)", "Edge(u, v)", "iv_not_empty(a)"],
        ),
      )
      rules.push(
        ("Bounded(u, iv_lo(a), iv_hi(a))", ["Iv(u; a)", "iv_is_bounded(a)"]),
      )
      query_rels.push("Iv")
      query_rels.push("Bounded")
      // Live lower-bound shift on existing cyclic node 0: [0, +inf] -> [-5, +inf]
      retract_probe = Some(
        ("Iv", [Int(0L), Interval(lo=Some(-5L), hi=Some(-5L))]),
      )
      aux_split = Some(
        (
          ["rel AuxBnd(u: Int, a: Interval)."],
          1,
          [
            ("AuxBnd(u, a)", ["Iv(u; a)", "iv_is_bounded(a)"]),
            ("Bounded(u, iv_lo(a), iv_hi(a))", ["AuxBnd(u, a)"]),
          ],
        ),
      )
    }
    7 => {
      // Interval widening with Unified Round 1 + `iv_hi_ge` / `iv_contains`
      decls.push("rel Seed(u: Int, n: Int).")
      decls.push("lat Iv(u: Int; r: Interval).")
      decls.push("rel CoversZero(u: Int).")
      let b0 = 2 + vbc_rng_int(rng, 5)
      facts.push("Seed(1, \{b0}).")
      facts.push("Iv(0; iv(-1, 1)).")
      rules.push(("Iv(u; iv_point(n))", ["Seed(u, n)"]))
      rules.push(("Iv(0; iv_sub(a, iv(1, 2)))", ["Iv(0; a)", "iv_hi_ge(a, 0)"]))
      rules.push(("Iv(0; a)", ["Iv(1; a)"]))
      rules.push(("CoversZero(u)", ["Iv(u; a)", "iv_contains(a, 0)"]))
      query_rels.push("Iv")
      query_rels.push("CoversZero")
      // Live interval merge on existing key 1: [b0, b0] ⊔ [0, 0] = [0, b0] adds CoversZero(1)
      retract_probe = Some(
        ("Iv", [Int(1L), Interval(lo=Some(0L), hi=Some(0L))]),
      )
      aux_split = Some(
        (
          ["rel AuxIv(u: Int, a: Interval)."],
          3,
          [
            ("AuxIv(u, a)", ["Iv(u; a)"]),
            ("CoversZero(u)", ["AuxIv(u, a)", "iv_contains(a, 0)"]),
          ],
        ),
      )
    }
    8 => {
      // Custom threshold-widening lattice (`ThreshIv`) with monotone custom transfer fn `thresh_add`
      uses_custom_lattice = true
      uses_custom_fn = true
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat T(u: Int; r: ThreshIv).")
      decls.push("rel DoneT(u: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Edge(\{u}, \{(u + 1) % n_nodes}).")
      }
      let delta = 2 + vbc_rng_int(rng, 4)
      facts.push("T(0; thresh_iv(0, 2)).")
      // Existing feeder node `n_nodes` -> 0 stays bounded [0, 1]
      facts.push("Edge(\{n_nodes}, 0).")
      facts.push("T(\{n_nodes}; thresh_iv(0, 1)).")
      rules.push(("T(v; thresh_add(a, \{delta}))", ["T(u; a)", "Edge(u, v)"]))
      rules.push(("DoneT(u)", ["T(u; _)", "Edge(u, _)"]))
      query_rels.push("T")
      query_rels.push("DoneT")
      // Live join on existing key `n_nodes`: [0, 1] ⊔ [3, 5] = [0, 5]
      retract_probe = Some(
        ("T", [Int(n_nodes.to_int64()), Interval(lo=Some(3L), hi=Some(5L))]),
      )
      aux_split = Some(
        (
          ["rel AuxT(u: Int)."],
          1,
          [("AuxT(u)", ["T(u; _)"]), ("DoneT(u)", ["AuxT(u)", "Edge(u, _)"])],
        ),
      )
    }
    9 => {
      // ColType::Any + custom fn + empty-group agg + REAL guarded `/` & `%` using `d` + strings
      uses_custom_fn = true
      decls.push("rel Group(g: Str).")
      decls.push("rel Item(g: Str, v: Any, d: Int).")
      decls.push("rel Res(g: Str, s: Any, q: Int, ln: Int).")
      decls.push("rel EmptyMin(g: Str, m: Any).")
      decls.push("rel SafeDiv(g: Str, q: Int, r: Int).")
      facts.push("Group(\"g0\"). Group(\"g1\"). Group(\"empty\").")
      let v1 = 10 + vbc_rng_int(rng, 30)
      let v2 = 5 + vbc_rng_int(rng, 20)
      let div = 1 + vbc_rng_int(rng, 4)
      facts.push("Item(\"g0\", \{v1}, \{div}). Item(\"g0\", \{v2}, \{div}).")
      facts.push("Item(\"g1\", \{v2}, 0).")
      rules.push(
        (
          "Res(g, s, q, str_len(g))",
          [
            "Group(g)", "let s = agg sum(v) over Item(g, v, _)", "let q = custom_inc(s)",
          ],
        ),
      )
      rules.push(
        (
          "EmptyMin(g, m)",
          ["Group(g)", "let m = agg min(v) over Item(g, v, _)"],
        ),
      )
      rules.push(
        (
          "SafeDiv(g, q, r)",
          ["Item(g, _, d)", "d != 0", "let q = 100 / d", "let r = 100 % d"],
        ),
      )
      query_rels.push("Res")
      query_rels.push("EmptyMin")
      query_rels.push("SafeDiv")
      // Live item on existing group "g0" (updates Res, EmptyMin, and SafeDiv)
      retract_probe = Some(("Item", [Str("g0"), Int(1L), Int(5L)]))
      aux_split = Some(
        (
          ["rel AuxNz(g: Str, d: Int)."],
          2,
          [
            ("AuxNz(g, d)", ["Item(g, _, d)", "d != 0"]),
            (
              "SafeDiv(g, q, r)",
              ["AuxNz(g, d)", "let q = 100 / d", "let r = 100 % d"],
            ),
          ],
        ),
      )
    }
    10 => {
      // Mutually recursive `rel <-> rel` (`|SCC| == 2`): Odd <-> Even parity on bipartite 4-cycle + `not` + `agg`
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("rel Odd(u: Int, v: Int).")
      decls.push("rel Even(u: Int, v: Int).")
      decls.push("rel OnlyOdd(u: Int, v: Int).")
      decls.push("rel ParityCnt(n: Int).")
      facts.push("Edge(0, 1). Edge(1, 2). Edge(2, 3). Edge(3, 0).")
      if vbc_rng_int(rng, 2) == 0 {
        facts.push("Edge(1, 0).") // still bipartite
      }
      rules.push(("Odd(u, v)", ["Edge(u, v)"]))
      rules.push(("Even(u, z)", ["Odd(u, v)", "Edge(v, z)"]))
      rules.push(("Odd(u, z)", ["Even(u, v)", "Edge(v, z)"]))
      rules.push(("OnlyOdd(u, v)", ["Odd(u, v)", "not Even(u, v)"]))
      rules.push(("ParityCnt(n)", ["let n = agg count() over OnlyOdd(_, _)"]))
      query_rels.push("Odd")
      query_rels.push("Even")
      query_rels.push("OnlyOdd")
      query_rels.push("ParityCnt")
      // Live odd-cycle shortcut `Edge(0, 2)` collapses bipartite parity!
      retract_probe = Some(("Edge", [Int(0L), Int(2L)]))
      aux_split = Some(
        (
          ["rel AuxEven(u: Int, z: Int)."],
          1,
          [
            ("AuxEven(u, z)", ["Odd(u, v)", "Edge(v, z)"]),
            ("Even(u, z)", ["AuxEven(u, z)"]),
          ],
        ),
      )
    }
    _ => {
      // Mutually recursive `lat <-> lat` (`|SCC| == 2`): OddDist <-> EvenDist (`Min<Int>`) + cross-stratum join
      decls.push("rel Edge(u: Int, v: Int, w: Int).")
      decls.push("lat OddDist(u: Int, v: Int; c: Min<Int>).")
      decls.push("lat EvenDist(u: Int, v: Int; c: Min<Int>).")
      decls.push("lat BestPair(u: Int, v: Int; c: Min<Int>).")
      add_weighted_edges("Edge", false)
      rules.push(("OddDist(u, v; w)", ["Edge(u, v, w)"]))
      rules.push(
        ("EvenDist(u, z; d + w)", ["OddDist(u, v; d)", "Edge(v, z, w)"]),
      )
      rules.push(
        ("OddDist(u, z; d + w)", ["EvenDist(u, v; d)", "Edge(v, z, w)"]),
      )
      rules.push(("BestPair(u, v; d)", ["OddDist(u, v; d)"]))
      rules.push(("BestPair(u, v; d)", ["EvenDist(u, v; d)"]))
      query_rels.push("OddDist")
      query_rels.push("EvenDist")
      query_rels.push("BestPair")
      // Live 0-weight shortcut edge on existing cyclic nodes `0 -> 1`
      retract_probe = Some(("Edge", [Int(0L), Int(1L), Int(0L)]))
      aux_split = Some(
        (
          ["lat AuxEvenD(u: Int, z: Int; c: Min<Int>)."],
          1,
          [
            ("AuxEvenD(u, z; d + w)", ["OddDist(u, v; d)", "Edge(v, z, w)"]),
            ("EvenDist(u, z; c)", ["AuxEvenD(u, z; c)"]),
          ],
        ),
      )
    }
  }
  {
    decls,
    facts,
    rules,
    query_rels,
    uses_custom_lattice,
    uses_custom_fn,
    retract_probe,
    aux_split,
  }
}

///|
fn build_oracle_for_vbc(p : VbcProgram) -> RefOracle {
  let o = new_ref_oracle(widen_delay=2)
  if p.uses_custom_lattice {
    o.register_lattice("ThreshIv", make_threshold_iv_ops())
  }
  if p.uses_custom_fn {
    o.register_fn("custom_inc", 1, args => {
      match args[0] {
        Int(i) => Int(i + 1L)
        _ => raise DatalogError::type_mismatch("custom_inc expects Int")
      }
    })
    o.register_fn("thresh_iv", 2, args => {
      match (args[0], args[1]) {
        (Int(lo), Int(hi)) =>
          if lo > hi {
            IntervalEmpty
          } else {
            Interval(lo=Some(lo), hi=Some(hi))
          }
        _ => raise DatalogError::type_mismatch("thresh_iv expects (Int, Int)")
      }
    })
    o.register_fn("thresh_add", 2, args => {
      match args[1] {
        Int(d) =>
          oracle_iv_arith("iv_add", args[0], Interval(lo=Some(d), hi=Some(d)))
        _ =>
          raise DatalogError::type_mismatch(
            "thresh_add expects (Interval, Int)",
          )
      }
    })
  }
  o
}

///|
fn validate_vbc_frontend(
  p : VbcProgram,
  src : String,
) -> Unit raise DatalogError {
  if !p.uses_custom_lattice && !p.uses_custom_fn {
    ignore(validate_program(src))
  } else {
    let env = empty_check_env()
    if p.uses_custom_lattice {
      env.custom_lattices["ThreshIv"] = true
    }
    if p.uses_custom_fn {
      env.custom_fns["custom_inc"] = (1, false)
      env.custom_fns["thresh_iv"] = (2, false)
      env.custom_fns["thresh_add"] = (2, true)
    }
    ignore(check_program(parse_program(src), [], [], env))
  }
}

///|
fn snapshot_all_rels(
  o : RefOracle,
  rels : Array[String],
) -> Array[Array[Array[Value]]] raise DatalogError {
  let out : Array[Array[Array[Value]]] = []
  for r in rels {
    out.push(o.query(r))
  }
  out
}

///|
/// Layer 2: 100U Valid-by-Construction high-collision suite with hard telemetry
/// assertions, Stage 3.5 frontend fuzzing, fixpoint closure self-check, and
/// `queryFuzz` metamorphic equivalence checks.
test "Layer 2 VbC 100U: frontend fuzz + closure check + queryFuzz metamorphic + telemetry gates" {
  let rng = @splitmix.RandomState(seed=0x5EED_4040_CAFE_BABEUL)
  let total = 100
  let mut abort_count = 0
  let mut multi_round_count = 0
  let mut widening_count = 0
  let mut closure_passed = 0
  let mut metamorphic_passed = 0

  for i = 0; i < total; i = i + 1 {
    let p = gen_vbc_program(i, rng)
    let src = render_vbc(p)
    // 1. Every generated program MUST pass Stage 3.5 static validation!
    validate_vbc_frontend(p, src)

    // 2. Run clean-room RefOracle
    let o = build_oracle_for_vbc(p)
    let stats = try {
      o.load_program(src)
      o.run()
    } catch {
      _ => {
        abort_count += 1
        continue
      }
    }
    assert_true(stats.total_facts > 0)
    if stats.max_stratum_rounds >= 2 {
      multi_round_count += 1
    }
    if stats.widening_applied > 0 {
      widening_count += 1
    }

    // 3. Fixpoint closure self-check (E <= I* && T_P(I*) <= I*)
    assert_true(o.verify_fixpoint_closure())
    closure_passed += 1
    let base_snap = snapshot_all_rels(o, p.query_rels)

    // 4a. queryFuzz Metamorphic #1: Reverse rule order
    let rev_rules : Array[(String, Array[String])] = []
    for ri = p.rules.length() - 1; ri >= 0; ri = ri - 1 {
      rev_rules.push(p.rules[ri])
    }
    let p_rev : VbcProgram = { ..p, rules: rev_rules, }
    let src_rev = render_vbc(p_rev)
    validate_vbc_frontend(p_rev, src_rev)
    let o_rev = build_oracle_for_vbc(p_rev)
    o_rev.load_program(src_rev)
    ignore(o_rev.run())
    assert_eq(snapshot_all_rels(o_rev, p.query_rels), base_snap)

    // 4b. queryFuzz Metamorphic #2: Reverse body items + add tautology `1 == 1` + duplicate rule 0
    let mut_rules : Array[(String, Array[String])] = []
    for r in p.rules {
      let body_rev : Array[String] = []
      for bi = r.1.length() - 1; bi >= 0; bi = bi - 1 {
        body_rev.push(r.1[bi])
      }
      body_rev.push("1 == 1")
      mut_rules.push((r.0, body_rev))
    }
    if mut_rules.length() > 0 {
      mut_rules.push(mut_rules[0])
    }
    let p_mut : VbcProgram = { ..p, rules: mut_rules, }
    let src_mut = render_vbc(p_mut)
    validate_vbc_frontend(p_mut, src_mut)
    let o_mut = build_oracle_for_vbc(p_mut)
    o_mut.load_program(src_mut)
    ignore(o_mut.run())
    assert_eq(snapshot_all_rels(o_mut, p.query_rels), base_snap)

    // 4c. queryFuzz Metamorphic #3: Shuffled EDB insertion order (Fisher-Yates)
    let shuf_facts : Array[String] = Array(capacity=p.facts.length())
    for f in p.facts {
      shuf_facts.push(f)
    }
    for fi = shuf_facts.length() - 1; fi > 0; fi = fi - 1 {
      let j = vbc_rng_int(rng, fi + 1)
      let tmp = shuf_facts[fi]
      shuf_facts[fi] = shuf_facts[j]
      shuf_facts[j] = tmp
    }
    let p_shuf : VbcProgram = { ..p, facts: shuf_facts, }
    let src_shuf = render_vbc(p_shuf)
    validate_vbc_frontend(p_shuf, src_shuf)
    let o_shuf = build_oracle_for_vbc(p_shuf)
    o_shuf.load_program(src_shuf)
    ignore(o_shuf.run())
    assert_eq(snapshot_all_rels(o_shuf, p.query_rels), base_snap)

    // 4d. queryFuzz Metamorphic #4: Auxiliary predicate split (`Aux :- A, B`)
    if p.aux_split is Some((extra_decls, split_idx, repl_rules)) {
      let aux_decls : Array[String] = Array(
        capacity=p.decls.length() + extra_decls.length(),
      )
      for d in p.decls {
        aux_decls.push(d)
      }
      for d in extra_decls {
        aux_decls.push(d)
      }
      let aux_rules : Array[(String, Array[String])] = []
      for ri = 0; ri < p.rules.length(); ri = ri + 1 {
        if ri == split_idx {
          for nr in repl_rules {
            aux_rules.push(nr)
          }
        } else {
          aux_rules.push(p.rules[ri])
        }
      }
      let p_aux : VbcProgram = { ..p, decls: aux_decls, rules: aux_rules, }
      let src_aux = render_vbc(p_aux)
      validate_vbc_frontend(p_aux, src_aux)
      let o_aux = build_oracle_for_vbc(p_aux)
      o_aux.load_program(src_aux)
      ignore(o_aux.run())
      assert_eq(snapshot_all_rels(o_aux, p.query_rels), base_snap)
    }

    // 4e. Live-graph state-machine round-trip: add real shortcut/value -> run (MUST perturb) -> retract -> run == base_snap
    if p.retract_probe is Some((rel_name, probe_tup)) {
      assert_true(o.add_fact(rel_name, probe_tup))
      ignore(o.run())
      assert_true(snapshot_all_rels(o, p.query_rels) != base_snap)
      assert_true(o.retract(rel_name, probe_tup))
      ignore(o.run())
      assert_eq(snapshot_all_rels(o, p.query_rels), base_snap)
    }
    metamorphic_passed += 1
  }

  // Hard non-negotiable telemetry gates (prevents empty/trivial false green!)
  assert_eq(abort_count, 0)
  assert_eq(closure_passed, total)
  assert_eq(metamorphic_passed, total)
  assert_true(multi_round_count >= 40)
  assert_true(widening_count >= 15)
}

///|
fn expect_oracle_err(src : String) -> ErrorKind? {
  try {
    let o = new_ref_oracle()
    o.load_program(src)
    ignore(o.run())
    None
  } catch {
    e => Some(e.kind())
  }
}

///|
/// Layer 2 (10% Adversarial Error & Boundary Corpus): exact ErrorKind contract,
/// atomic `load_program` rollback, `retract_key`, and non-extensive custom widen guard.
test "Layer 2 adversarial error & boundary corpus: exact ErrorKind and atomic rollback" {
  // 1. Int64 / 0, % 0, MIN / -1, MIN % -1, MAX + 1, abs(MIN)
  assert_eq(
    expect_oracle_err("rel A(x: Int). rel B(y: Int). A(0). B(10 / x) :- A(x)."),
    Some(DivisionByZero),
  )
  assert_eq(
    expect_oracle_err("rel A(x: Int). rel B(y: Int). A(0). B(10 % x) :- A(x)."),
    Some(DivisionByZero),
  )
  assert_eq(
    expect_oracle_err(
      "rel A(x: Int). rel B(y: Int). A(-9223372036854775808). B(x / -1) :- A(x).",
    ),
    Some(IntegerOverflow),
  )
  assert_eq(
    expect_oracle_err(
      "rel A(x: Int). rel B(y: Int). A(-9223372036854775808). B(x % -1) :- A(x).",
    ),
    Some(IntegerOverflow),
  )
  assert_eq(
    expect_oracle_err(
      "rel A(x: Int). rel B(y: Int). A(9223372036854775807). B(x + 1) :- A(x).",
    ),
    Some(IntegerOverflow),
  )
  assert_eq(
    expect_oracle_err(
      "rel A(x: Int). rel B(y: Int). A(-9223372036854775808). B(abs(x)) :- A(x).",
    ),
    Some(IntegerOverflow),
  )

  // 2. Float non-finite & to_int(2^63) out-of-range
  assert_eq(
    expect_oracle_err(
      "rel A(x: Float). rel B(y: Float). A(1.0e308). B(x + x) :- A(x).",
    ),
    Some(FloatNonFinite),
  )
  assert_eq(
    expect_oracle_err(
      "rel A(x: Float). rel B(y: Int). A(9223372036854775808.0). B(to_int(x)) :- A(x).",
    ),
    Some(IntegerOverflow),
  )

  // 3. ColType::Any mixed types in `agg sum` & `flat_mul("oops", 0)` pre-type check
  assert_eq(
    expect_oracle_err(
      "rel R(k: Int, v: Any). rel S(s: Any). R(1, 10). R(2, \"oops\"). S(s) :- let s = agg sum(v) over R(_, v).",
    ),
    Some(TypeMismatch),
  )
  assert_eq(
    expect_oracle_err(
      "rel R(v: Any). lat F(k: Str; c: Flat<Any>). R(\"oops\"). F(\"a\"; flat_mul(v, 0)) :- R(v).",
    ),
    Some(TypeMismatch),
  )

  // 4. Non-extensive custom widen -> InvalidLatticeResult
  let o_badw = new_ref_oracle(widen_delay=0)
  o_badw.register_lattice("BrokenW", {
    join: (a, b) => {
      match (a, b) {
        (Int(x), Int(y)) => Int(if x > y { x } else { y })
        _ => raise DatalogError::type_mismatch("int")
      }
    },
    leq: None,
    widen: Some((_, _) => Int(0L)), // NOT extensive when joined > 0!
    narrow: None,
  })
  o_badw.load_program(
    "lat B(k: Str; v: BrokenW). B(\"a\"; 1). B(\"a\"; v + 1) :- B(\"a\"; v).",
  )
  let badw_err = try {
    ignore(o_badw.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(badw_err, Some(InvalidLatticeResult))

  // 5. Atomic `load_program` rollback on ground-fact `1 / 0` + `retract_key` verification
  let o_atom = new_ref_oracle()
  o_atom.load_program(
    "lat Cost(k: Str; c: Min<Int>). Cost(\"a\"; 10). Cost(\"a\"; 5).",
  )
  ignore(o_atom.run())
  assert_eq(o_atom.query("Cost"), [[Str("a"), Int(5L)]])
  let fail_p2 = try {
    o_atom.load_program("rel NewRel(x: Int). NewRel(1). NewRel(1 / 0).")
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(fail_p2, Some(DivisionByZero))
  // NewRel MUST NOT exist, and Cost MUST remain intact!
  assert_false(o_atom.name_to_idx.contains("NewRel"))
  ignore(o_atom.run())
  assert_eq(o_atom.query("Cost"), [[Str("a"), Int(5L)]])
  // `retract_key` removes all EDB entries for "a"
  assert_true(o_atom.retract_key("Cost", [Str("a")]))
  ignore(o_atom.run())
  assert_eq(o_atom.query("Cost"), [])

  // 6. Guard scheduling regressions (PR #7 P0 #2):
  // (a) Arithmetic guard `x - 1 != 0` MUST run BEFORE `let q = 10 / (x - 1)` on A(1)
  let o_guard = run_oracle_checked(
    (
      #|rel A(x: Int).
      #|rel Q(x: Int, q: Int).
      #|A(1). A(3).
      #|Q(x, q) :- A(x), x - 1 != 0, let q = 10 / (x - 1).
    ),
  )
  assert_eq(o_guard.query("Q"), [[Int(3L), Int(5L)]])

  // (b) `ColType::Any`: infallible guard `k == "ok"` MUST run BEFORE `str_len(v) > 0` even when reversed!
  let o_any_guard = run_oracle_checked(
    (
      #|rel R(k: Str, v: Any).
      #|rel Out(k: Str, n: Int).
      #|R("bad", 42). R("ok", "hi").
      #|Out(k, str_len(v)) :- R(k, v), str_len(v) > 0, k == "ok".
    ),
  )
  assert_eq(o_any_guard.query("Out"), [[Str("ok"), Int(2L)]])

  // 7. Arity checks in RefOracle `eval_call` & `load_program` (must raise TypeMismatch, never panic)
  assert_eq(
    expect_oracle_err(
      "rel A(x: Str). rel B(n: Int). A(\"hi\"). B(str_len(x, x)) :- A(x).",
    ),
    Some(TypeMismatch),
  )
  assert_eq(expect_oracle_err("rel A(x: Int). A(1, 2)."), Some(TypeMismatch))

  // 8. Bare `Filter(Var(x))` on `ColType::Any` guarded by `k == "ok"` even when reversed!
  let o_bare_any = run_oracle_checked(
    (
      #|rel R(k: Str, x: Any).
      #|rel Out(k: Str).
      #|R("bad", 42). R("ok", true).
      #|Out(k) :- R(k, x), x, k == "ok".
    ),
  )
  assert_eq(o_bare_any.query("Out"), [[Str("ok")]])

  // 9. `RefOracle::eval_agg` empty-group Float sum inference:
  // (a) Repeated `(Float, Any)` column inside agg atom
  let o_agg_rep = run_oracle_checked(
    (
      #|rel E(a: Float, b: Any).
      #|rel Out(s: Float).
      #|Out(s) :- let s = agg sum(v) over E(v, v).
    ),
  )
  assert_eq(o_agg_rep.query("Out"), [[Float(0.0)]])
  // (b) Outer-bound `Float` group-by variable matching an `Any` column inside agg atom
  let o_agg_outer = run_oracle_checked(
    (
      #|rel Outer(v: Float).
      #|rel E(a: Any).
      #|rel Out(v: Float, s: Float).
      #|Outer(1.5).
      #|Out(v, s) :- Outer(v), let s = agg sum(v) over E(v).
    ),
  )
  assert_eq(o_agg_outer.query("Out"), [[Float(1.5), Float(0.0)]])
}
