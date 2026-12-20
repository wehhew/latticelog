///|
/// High-dimensional multi-feature randomized 4-target blackbox state machine
/// (in-repo permanent upgrade of out-of-repo F5).
///
/// Drives 180 deterministic mixed steps (3 seeds x 60 steps) across:
/// - `load_program` hot rule extensions (new strata + SCC merges + atomic rollback on errors)
/// - `add_fact` / `retract` / `retract_key_json` (array & object keys on `rel` & `lat`)
/// - `fork()` parent/child zero cross-contamination
/// - `clear_derived()` (both normal recomputation and `E010` aborted-state recovery)
/// - Custom `LatticeOps` (`join` + `leq` + `widen` + `narrow`) & `register_fn` (monotone & discrete)
/// - Mixed SCC bounded narrowing (`Loop: Interval` <-> `LoopTag: SetUnion` in same SCC,
///   plus custom `CapInt` SCC merge `Cap` <-> `CapEcho`)
/// - `ShredSpec::Coalesce` JSON batch ingestion
///
/// Continuously verifies:
/// 1. `enable_provenance=true` vs `enable_provenance=false` bit-identical outputs (`query` & `query_json`)
/// 2. Strict equivalence against a cold-started `fresh` engine rebuilt from active program + active EDB
/// 3. `fork()` parent/child isolation
/// 4. Fixpoint closure (`run()` idempotence)

///|
priv struct SmRng {
  mut state : UInt32
}

///|
fn SmRng::new(seed : UInt32) -> SmRng {
  { state: seed, }
}

///|
fn SmRng::next_u32(self : SmRng) -> UInt32 {
  self.state = self.state * 1664525U + 1013904223U
  self.state
}

///|
fn SmRng::next_int(self : SmRng, bound : Int32) -> Int32 {
  (self.next_u32() % bound.reinterpret_as_uint()).reinterpret_as_int()
}

///|
fn sm_register_customs(
  eng : @latticelog.Engine,
) -> Unit raise @latticelog.DatalogError {
  // Custom lattice `CapInt`: Max<Int> with widening jump to 100 and exact narrowing contraction
  let cap_ops = @latticelog.LatticeOps::new(
    join=(a, b) => {
      match (a, b) {
        (Int(x), Int(y)) => Int(if x >= y { x } else { y })
        _ => a
      }
    },
    leq=(a, b) => {
      match (a, b) {
        (Int(x), Int(y)) => x <= y
        _ => false
      }
    },
    widen=(old, joined) => {
      match (old, joined) {
        (Int(x), Int(y)) => if y > x { Int(100L) } else { Int(x) }
        _ => joined
      }
    },
    narrow=(old, rhs) => {
      match (old, rhs) {
        (Int(x), Int(y)) => if y < x { Int(y) } else { Int(x) }
        _ => old
      }
    },
  )
  eng.register_lattice("CapInt", cap_ops)
  // Monotone helper used inside recursive custom-lattice SCC
  eng.register_fn("cap_step", 1, is_monotone=true, args => {
    match args[0] {
      Int(x) => {
        let nxt = x + 1L
        Int(if nxt > 8L { 8L } else { nxt })
      }
      other => other
    }
  })
  // Non-monotone discrete predicate used in upper stratum
  eng.register_fn("is_even", 1, is_monotone=false, args => {
    match args[0] {
      Int(x) => Bool(x % 2L == 0L)
      _ => Bool(false)
    }
  })
}

///|
fn sm_shred_spec() -> @latticelog.ShredSpec {
  @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("edges"), EachElem],
      rel="E",
      cols=[
        Field("u"),
        Field("v"),
        Coalesce([Field("override_w"), Field("w"), Const(Int(2L))]),
      ],
      optional=true,
    ),
  ])
}

///|
fn sm_all_rels(ext1 : Bool) -> Array[String] {
  let rels : Array[String] = [
    "E", "Block", "Div", "Seed", "CapSeed", "Dist", "Safe", "Checked", "Loop",
    "LoopTag", "Cap", "CapEcho", "EvenSafe",
  ]
  if ext1 {
    rels.push("ExtraReach")
  }
  rels
}

///|
fn sm_in_same_recursive_scc(
  eng : @latticelog.Engine,
  rel_a : String,
  rel_b : String,
) -> Bool {
  let plan = eng.explain_plan()
  for st in plan.strata {
    if !st.is_recursive {
      continue
    }
    let mut has_a = false
    let mut has_b = false
    for r in st.relations {
      if r == rel_a {
        has_a = true
      }
      if r == rel_b {
        has_b = true
      }
    }
    if has_a && has_b {
      return true
    }
  }
  false
}

///|
fn sm_snapshot(
  eng : @latticelog.Engine,
  rels : Array[String],
) -> String raise @latticelog.DatalogError {
  let sb = StringBuilder()
  for r in rels {
    sb.write_string(r)
    sb.write_char('=')
    sb.write_string(eng.query_json(r).stringify())
    sb.write_char('\n')
  }
  sb.to_string()
}

///|
fn sm_assert_engines_equal(
  a : @latticelog.Engine,
  b : @latticelog.Engine,
  rels : Array[String],
) -> Unit raise {
  for r in rels {
    assert_eq(a.query(r), b.query(r))
    assert_eq(a.query_json(r).stringify(), b.query_json(r).stringify())
  }
}

///|
fn sm_build_fresh(
  cfg : @latticelog.EngineConfig,
  prog_parts : Array[String],
  e_facts : Map[String, (Int64, Int64, Int64)],
  blk_facts : Map[Int64, Bool],
  seed_facts : Map[String, (Int64, Int64, Int64)],
  cap_facts : Map[String, (Int64, Int64)],
  div_facts : Map[Int64, Bool],
) -> @latticelog.Engine raise @latticelog.DatalogError {
  let fresh = @latticelog.Engine::new(config=cfg)
  sm_register_customs(fresh)
  for p in prog_parts {
    fresh.load_program(p)
  }
  e_facts.each((_, t) => {
    ignore(fresh.add_fact("E", [Int(t.0), Int(t.1), Int(t.2)]))
  })
  blk_facts.each((k, _) => ignore(fresh.add_fact("Block", [Int(k)])))
  seed_facts.each((_, t) => {
    ignore(
      fresh.add_fact("Seed", [Int(t.0), Interval(lo=Some(t.1), hi=Some(t.2))]),
    )
  })
  cap_facts.each((_, t) => {
    ignore(fresh.add_fact("CapSeed", [Int(t.0), Int(t.1)]))
  })
  div_facts.each((k, _) => ignore(fresh.add_fact("Div", [Int(k)])))
  ignore(fresh.run())
  fresh
}

///|
test "state machine fuzz: 180-step multi-feature engine vs fresh, prov parity, fork isolation, and fixpoint closure" {
  let base_dsl =
    #|rel E(u: Int, v: Int, w: Int).
    #|rel Block(n: Int).
    #|rel Div(d: Int).
    #|lat Seed(k: Int; r: Interval).
    #|lat CapSeed(k: Int; c: CapInt).
    #|lat Dist(n: Int; d: Min<Int>).
    #|rel Safe(n: Int).
    #|rel EvenSafe(n: Int).
    #|rel Checked(d: Int, q: Int).
    #|lat Loop(k: Int; r: Interval).
    #|lat LoopTag(k: Int; s: SetUnion).
    #|lat Cap(k: Int; c: CapInt).
    #|lat CapEcho(k: Int; c: CapInt).
    #|Dist(0; 0).
    #|Dist(v; d + w) :- Dist(u; d), E(u, v, w), d < 40.
    #|Safe(n) :- Dist(n; _), not Block(n).
    #|EvenSafe(n) :- Safe(n), is_even(n).
    #|Checked(d, 100 / d) :- Div(d).
    #|Loop(k; r) :- Seed(k; r).
    #|LoopTag(k; set[k]) :- Loop(k; _).
    #|Loop(k; iv_add(iv_meet(r, iv_le(9)), iv(1, 1))) :- Loop(k; r), LoopTag(k; _).
    #|Cap(k; c) :- CapSeed(k; c).
    #|Cap(k; cap_step(c)) :- Cap(k; c).
    #|CapEcho(k; c) :- Cap(k; c).

  let ext_dsl_1 =
    #|rel ExtraReach(n: Int).
    #|ExtraReach(n) :- EvenSafe(n), n >= 2.

  let ext_dsl_2 =
    #|Dist(u; d + 4) :- Dist(v; d), E(u, v, _), d < 24.
    #|Cap(k; cap_step(c)) :- CapEcho(k; c).

  let bad_syntax = "rel Broken(x: Int"
  let bad_e006 = "Dist(9; 0) :- Dist(u; d), d == 3."
  let bad_div0 = "Div(1 / 0)."

  let shred_spec = sm_shred_spec()
  let mut total_steps = 0
  let mut fork_checks = 0
  let mut shred_ops = 0
  let mut abort_recoveries = 0
  let mut scc_merges = 0
  let mut mixed_scc_narrowings = 0

  for seed_idx = 0; seed_idx < 3; seed_idx = seed_idx + 1 {
    let rng = SmRng::new(0x5A17_0001U + seed_idx.reinterpret_as_uint() * 7919U)
    let cfg_on = @latticelog.EngineConfig::new(
      widen_delay=2,
      widen_thresholds=[0L, 6L, 20L],
      narrow_iterations=4,
      enable_provenance=true,
    )
    let cfg_off = @latticelog.EngineConfig::new(
      widen_delay=2,
      widen_thresholds=[0L, 6L, 20L],
      narrow_iterations=4,
      enable_provenance=false,
    )
    let eng_on = @latticelog.Engine::new(config=cfg_on)
    let eng_off = @latticelog.Engine::new(config=cfg_off)
    sm_register_customs(eng_on)
    sm_register_customs(eng_off)
    eng_on.load_program(base_dsl)
    eng_off.load_program(base_dsl)
    // Verify genuine mixed SCC (`Loop: Interval` <-> `LoopTag: SetUnion`) and initially unmerged `Cap`/`CapEcho`
    assert_true(sm_in_same_recursive_scc(eng_on, "Loop", "LoopTag"))
    assert_false(sm_in_same_recursive_scc(eng_on, "Cap", "CapEcho"))

    let prog_parts : Array[String] = [base_dsl]
    let mut ext1_loaded = false
    let mut ext2_loaded = false
    let e_facts : Map[String, (Int64, Int64, Int64)] = Map([])
    let blk_facts : Map[Int64, Bool] = Map([])
    let seed_facts : Map[String, (Int64, Int64, Int64)] = Map([])
    let cap_facts : Map[String, (Int64, Int64)] = Map([])
    let div_facts : Map[Int64, Bool] = Map([])

    for step = 0; step < 60; step = step + 1 {
      total_steps += 1
      let op = rng.next_int(100)

      if op < 18 {
        // add_fact E
        let u = rng.next_int(6).to_int64()
        let v = rng.next_int(6).to_int64()
        let w = (1 + rng.next_int(7)).to_int64()
        let k = "\{u}:\{v}:\{w}"
        ignore(eng_on.add_fact("E", [Int(u), Int(v), Int(w)]))
        ignore(eng_off.add_fact("E", [Int(u), Int(v), Int(w)]))
        e_facts[k] = (u, v, w)
      } else if op < 28 {
        // ShredSpec::Coalesce JSON ingestion into E (exercises all 3 Coalesce branches)
        let u = rng.next_int(6).to_int64()
        let v = rng.next_int(6).to_int64()
        let branch = rng.next_int(3)
        let (json_str, w) = if branch == 0 {
          let ov = (1 + rng.next_int(5)).to_int64()
          (
            "{\"edges\":[{\"u\":\{u},\"v\":\{v},\"override_w\":\{ov},\"w\":9}]}",
            ov,
          )
        } else if branch == 1 {
          let wv = (1 + rng.next_int(6)).to_int64()
          ("{\"edges\":[{\"u\":\{u},\"v\":\{v},\"w\":\{wv}}]}", wv)
        } else {
          // Falls back to Const(Int(2L)) + skips null optional item
          ("{\"edges\":[null,{\"u\":\{u},\"v\":\{v}}]}", 2L)
        }
        ignore(eng_on.load_json_str_shred(json_str, shred_spec))
        ignore(eng_off.load_json_str_shred(json_str, shred_spec))
        e_facts["\{u}:\{v}:\{w}"] = (u, v, w)
        shred_ops += 1
      } else if op < 38 {
        // retract E
        let u = rng.next_int(6).to_int64()
        let v = rng.next_int(6).to_int64()
        let w = (1 + rng.next_int(7)).to_int64()
        let k = "\{u}:\{v}:\{w}"
        let r1 = eng_on.retract("E", [Int(u), Int(v), Int(w)])
        let r2 = eng_off.retract("E", [Int(u), Int(v), Int(w)])
        assert_eq(r1, r2)
        e_facts.remove(k)
      } else if op < 48 {
        // Block add or retract_key_json (object key with strict_keys=true)
        let n = rng.next_int(6).to_int64()
        if blk_facts.contains(n) {
          let key_obj : Map[String, Json] = Map([])
          key_obj["n"] = Json::string(n.to_string())
          let kj = Json::object(key_obj)
          let r1 = eng_on.retract_key_json("Block", kj, strict_keys=true)
          let r2 = eng_off.retract_key_json("Block", kj, strict_keys=true)
          assert_eq(r1, r2)
          assert_true(r1)
          blk_facts.remove(n)
        } else {
          ignore(eng_on.add_fact("Block", [Int(n)]))
          ignore(eng_off.add_fact("Block", [Int(n)]))
          blk_facts[n] = true
        }
      } else if op < 58 {
        // Interval Seed add / retract / retract_key_json (array key on lattice!)
        let k = rng.next_int(3).to_int64()
        let lo = rng.next_int(4).to_int64()
        let hi = lo + rng.next_int(3).to_int64()
        let sk = "\{k}:\{lo}:\{hi}"
        if rng.next_int(4) == 0 {
          let kj = Json::array([Json::string(k.to_string())])
          let r1 = eng_on.retract_key_json("Seed", kj)
          let r2 = eng_off.retract_key_json("Seed", kj)
          assert_eq(r1, r2)
          let del : Array[String] = []
          seed_facts.each((sk2, t) => if t.0 == k { del.push(sk2) })
          for d in del {
            seed_facts.remove(d)
          }
        } else if seed_facts.contains(sk) {
          let r1 = eng_on.retract("Seed", [
            Int(k),
            Interval(lo=Some(lo), hi=Some(hi)),
          ])
          let r2 = eng_off.retract("Seed", [
            Int(k),
            Interval(lo=Some(lo), hi=Some(hi)),
          ])
          assert_eq(r1, r2)
          seed_facts.remove(sk)
        } else {
          ignore(
            eng_on.add_fact("Seed", [Int(k), Interval(lo=Some(lo), hi=Some(hi))]),
          )
          ignore(
            eng_off.add_fact("Seed", [
              Int(k),
              Interval(lo=Some(lo), hi=Some(hi)),
            ]),
          )
          seed_facts[sk] = (k, lo, hi)
        }
      } else if op < 68 {
        // Custom lattice CapSeed add / retract_key_json
        let k = rng.next_int(3).to_int64()
        let c = rng.next_int(5).to_int64()
        let ck = "\{k}:\{c}"
        if rng.next_int(4) == 0 {
          let kj = Json::array([Json::string(k.to_string())])
          let r1 = eng_on.retract_key_json("CapSeed", kj)
          let r2 = eng_off.retract_key_json("CapSeed", kj)
          assert_eq(r1, r2)
          let del : Array[String] = []
          cap_facts.each((ck2, t) => if t.0 == k { del.push(ck2) })
          for d in del {
            cap_facts.remove(d)
          }
        } else {
          ignore(eng_on.add_fact("CapSeed", [Int(k), Int(c)]))
          ignore(eng_off.add_fact("CapSeed", [Int(k), Int(c)]))
          cap_facts[ck] = (k, c)
        }
      } else if op < 76 {
        // Hot load_program rule extension OR deliberate failing atomic rollback
        let choice = rng.next_int(5)
        if choice == 0 && !ext1_loaded {
          eng_on.load_program(ext_dsl_1)
          eng_off.load_program(ext_dsl_1)
          prog_parts.push(ext_dsl_1)
          ext1_loaded = true
        } else if choice == 1 && !ext2_loaded {
          eng_on.load_program(ext_dsl_2)
          eng_off.load_program(ext_dsl_2)
          prog_parts.push(ext_dsl_2)
          ext2_loaded = true
          // Verify hot `load_program` genuinely merged `{Cap}` + `{CapEcho}` into one recursive SCC
          assert_true(sm_in_same_recursive_scc(eng_on, "Cap", "CapEcho"))
          assert_true(sm_in_same_recursive_scc(eng_off, "Cap", "CapEcho"))
          scc_merges += 1
        } else {
          let bad = if choice == 2 {
            bad_syntax
          } else if choice == 3 {
            bad_e006
          } else {
            bad_div0
          }
          let e1 = try {
            eng_on.load_program(bad)
            false
          } catch {
            _ => true
          }
          let e2 = try {
            eng_off.load_program(bad)
            false
          } catch {
            _ => true
          }
          assert_true(e1)
          assert_true(e2)
        }
      } else if op < 84 {
        // fork() parent/child zero cross-contamination check
        ignore(eng_on.run())
        ignore(eng_off.run())
        let rels = sm_all_rels(ext1_loaded)
        let parent_snap_on = sm_snapshot(eng_on, rels)
        let parent_snap_off = sm_snapshot(eng_off, rels)
        assert_eq(parent_snap_on, parent_snap_off)

        let child_on = eng_on.fork()
        let child_off = eng_off.fork()
        ignore(child_on.add_fact("E", [Int(0L), Int(5L), Int(1L)]))
        ignore(child_off.add_fact("E", [Int(0L), Int(5L), Int(1L)]))
        ignore(child_on.add_fact("Block", [Int(2L)]))
        ignore(child_off.add_fact("Block", [Int(2L)]))
        ignore(
          child_on.retract_key_json("Seed", Json::array([Json::string("0")])),
        )
        ignore(
          child_off.retract_key_json("Seed", Json::array([Json::string("0")])),
        )
        ignore(child_on.run())
        ignore(child_off.run())
        // Child twins agree with each other
        sm_assert_engines_equal(child_on, child_off, rels)
        // Parent twins strictly untouched
        assert_eq(sm_snapshot(eng_on, rels), parent_snap_on)
        assert_eq(sm_snapshot(eng_off, rels), parent_snap_off)
        fork_checks += 1
      } else if op < 92 {
        // clear_derived() normal recomputation OR Div(0) E010 abort -> clear_derived recovery
        if rng.next_int(2) == 0 {
          eng_on.clear_derived()
          eng_off.clear_derived()
          ignore(eng_on.run())
          ignore(eng_off.run())
        } else {
          ignore(eng_on.add_fact("Div", [Int(0L)]))
          ignore(eng_off.add_fact("Div", [Int(0L)]))
          let c1 = try {
            ignore(eng_on.run())
            None
          } catch {
            e => Some(e.code())
          }
          let c2 = try {
            ignore(eng_off.run())
            None
          } catch {
            e => Some(e.code())
          }
          assert_eq(c1, Some("E010"))
          assert_eq(c2, Some("E010"))
          assert_true(eng_on.is_aborted())
          assert_true(eng_off.is_aborted())
          ignore(eng_on.retract("Div", [Int(0L)]))
          ignore(eng_off.retract("Div", [Int(0L)]))
          eng_on.clear_derived()
          eng_off.clear_derived()
          assert_false(eng_on.is_aborted())
          assert_false(eng_off.is_aborted())
          ignore(eng_on.run())
          ignore(eng_off.run())
          abort_recoveries += 1
        }
      } else {
        // Safe non-zero Div fact + incremental run
        let d = (1 + rng.next_int(5)).to_int64()
        ignore(eng_on.add_fact("Div", [Int(d)]))
        ignore(eng_off.add_fact("Div", [Int(d)]))
        div_facts[d] = true
        ignore(eng_on.run())
        ignore(eng_off.run())
      }

      // Periodic full checkpoint (every 20 steps + final step)
      if step % 20 == 19 {
        let st_on = eng_on.run()
        let st_off = eng_off.run()
        assert_eq(st_on.narrowing_applied(), st_off.narrowing_applied())
        mixed_scc_narrowings += st_on.narrowing_applied()
        let rels = sm_all_rels(ext1_loaded)
        // 1. Provenance true vs false bit-identical
        sm_assert_engines_equal(eng_on, eng_off, rels)
        // 2. Strict equivalence with cold-started fresh engine
        let fresh = sm_build_fresh(
          cfg_on, prog_parts, e_facts, blk_facts, seed_facts, cap_facts, div_facts,
        )
        sm_assert_engines_equal(eng_on, fresh, rels)
        // 3. Spot-check explain_json presence on derived lattice rows (incl. mixed SCC & merged SCC)
        for rname in ["Dist", "Loop", "LoopTag", "Cap", "CapEcho"] {
          let rows = eng_on.query(rname)
          if rows.length() > 0 {
            let k0 = match rows[0][0] {
              Int(v) => v.to_string()
              _ => "0"
            }
            let kj = Json::array([Json::string(k0)])
            assert_true(eng_on.explain_json(rname, kj) is Some(_))
            assert_true(fresh.explain_json(rname, kj) is Some(_))
          }
        }
        // 4. Fixpoint closure: immediate re-run changes nothing
        let before_rerun = sm_snapshot(eng_on, rels)
        ignore(eng_on.run())
        ignore(eng_off.run())
        assert_eq(sm_snapshot(eng_on, rels), before_rerun)
        assert_eq(sm_snapshot(eng_off, rels), before_rerun)
      }
    }
  }

  assert_eq(total_steps, 180)
  assert_true(fork_checks > 0)
  assert_true(shred_ops > 0)
  assert_true(abort_recoveries > 0)
  assert_true(scc_merges > 0)
  assert_true(mixed_scc_narrowings > 0)
}
