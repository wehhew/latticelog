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
  retract_probe : (String, Array[Value])? // fresh fact to add+retract round-trip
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
  }
}

///|
/// Generates a valid-by-construction, high-collision multi-stratum program
/// spanning all 10 lattices, 0-arity/0-key, `not`, `agg` (including empty
/// groups & chained `agg`), `CheckLetEq`, Kleene 3VL `Skip`, and `ColType::Any`.
fn gen_vbc_program(seed_idx : Int32, rng : @splitmix.RandomState) -> VbcProgram {
  let n_nodes = 3 + vbc_rng_int(rng, 3) // dense domain U in {3, 4, 5}
  let family = seed_idx % 10
  let decls : Array[String] = []
  let facts : Array[String] = []
  let rules : Array[(String, Array[String])] = []
  let query_rels : Array[String] = []
  let mut uses_custom_lattice = false
  let mut uses_custom_fn = false
  let mut retract_probe : (String, Array[Value])? = None

  // Helper to emit a dense cyclic directed edge graph (guaranteed >= 1 cycle)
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
      // Min<Int> cyclic SSSP + CheckLetEq + stratified `not` + chained `agg` + 0-arity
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
      retract_probe = Some(("Node", [Int(99L)]))
    }
    1 => {
      // Max<Int> bounded monotone recursion (`min_val(d + w, cap)`) + stratified `agg sum/min/max`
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
      retract_probe = Some(("Score", [Int(99L), Int(7L)]))
    }
    2 => {
      // Min<Float> + Max<Float> across two strata + sorted Float `agg sum`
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
      retract_probe = Some(("LowF", [Int(99L), Float(3.5)]))
    }
    3 => {
      // BoolOr + BoolAnd + 0-key `lat` + `!b` / `b == false` / `not`
      decls.push("rel Node(x: Int).")
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat AllOk(u: Int; ok: BoolAnd).")
      decls.push("lat AnyBad(u: Int; bad: BoolOr).")
      decls.push("lat GlobalAlarm(; flag: BoolOr).")
      decls.push("rel Clean(u: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Node(\{u}).")
        let next_u = (u + 1) % n_nodes
        facts.push("Edge(\{u}, \{next_u}).")
        facts.push("AllOk(\{u}; true).")
      }
      let bad_src = vbc_rng_int(rng, n_nodes)
      facts.push("AllOk(\{bad_src}; false).")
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
      retract_probe = Some(("Node", [Int(99L)]))
    }
    4 => {
      // SetUnion finite closure (`union`, `intersect`, `diff`, `size`, `in`)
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
      retract_probe = Some(("Node", [Int(99L)]))
    }
    5 => {
      // Flat<Int> constant prop + `flat_mul(Top, 0)` + Kleene 3VL `Skip` (`||`, `!`, `flat_unwrap`)
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat Const(u: Int; c: Flat<Int>).")
      decls.push("rel Exact(u: Int, v: Int).")
      decls.push("rel EitherPos(u: Int, v: Int).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Edge(\{u}, \{(u + 1) % n_nodes}).")
        let c1 = vbc_rng_int(rng, 5)
        facts.push("Const(\{u}; \{c1}).")
      }
      facts.push("Const(0; 1). Const(0; 2).") // forces Top on node 0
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
      retract_probe = Some(("Const", [Int(77L), Int(3L)]))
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
      retract_probe = Some(
        ("Iv", [Int(88L), Interval(lo=Some(1L), hi=Some(2L))]),
      )
    }
    7 => {
      // Interval widening with Unified Round 1 + `iv_lo_le` / `iv_hi_ge` / `iv_contains`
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
      retract_probe = Some(("Seed", [Int(88L), Int(4L)]))
    }
    8 => {
      // Custom threshold-widening lattice (`ThreshIv`) with monotone custom transfer fn `thresh_add`
      uses_custom_lattice = true
      uses_custom_fn = true
      decls.push("rel Edge(u: Int, v: Int).")
      decls.push("lat T(u: Int; r: ThreshIv).")
      for u = 0; u < n_nodes; u = u + 1 {
        facts.push("Edge(\{u}, \{(u + 1) % n_nodes}).")
      }
      let delta = 2 + vbc_rng_int(rng, 4)
      facts.push("T(0; thresh_iv(0, 2)).")
      rules.push(("T(v; thresh_add(a, \{delta}))", ["T(u; a)", "Edge(u, v)"]))
      query_rels.push("T")
      retract_probe = Some(
        ("T", [Int(88L), Interval(lo=Some(0L), hi=Some(1L))]),
      )
    }
    _ => {
      // ColType::Any + custom fn + empty-group agg + guarded `/` & `%` + strings
      uses_custom_fn = true
      decls.push("rel Group(g: Str).")
      decls.push("rel Item(g: Str, v: Any, d: Int).")
      decls.push("rel Res(g: Str, s: Any, q: Int, ln: Int).")
      decls.push("rel EmptyMin(g: Str, m: Any).")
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
      query_rels.push("Res")
      query_rels.push("EmptyMin")
      retract_probe = Some(("Group", [Str("probe_tmp")]))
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
    let p_rev : VbcProgram = {
      decls: p.decls,
      facts: p.facts,
      rules: rev_rules,
      query_rels: p.query_rels,
      uses_custom_lattice: p.uses_custom_lattice,
      uses_custom_fn: p.uses_custom_fn,
      retract_probe: p.retract_probe,
    }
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
    let p_mut : VbcProgram = {
      decls: p.decls,
      facts: p.facts,
      rules: mut_rules,
      query_rels: p.query_rels,
      uses_custom_lattice: p.uses_custom_lattice,
      uses_custom_fn: p.uses_custom_fn,
      retract_probe: p.retract_probe,
    }
    let src_mut = render_vbc(p_mut)
    validate_vbc_frontend(p_mut, src_mut)
    let o_mut = build_oracle_for_vbc(p_mut)
    o_mut.load_program(src_mut)
    ignore(o_mut.run())
    assert_eq(snapshot_all_rels(o_mut, p.query_rels), base_snap)

    // 4c. State-machine round-trip: add fresh fact -> run -> retract -> run == base_snap
    if p.retract_probe is Some((rel_name, probe_tup)) {
      assert_true(o.add_fact(rel_name, probe_tup))
      ignore(o.run())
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
}
