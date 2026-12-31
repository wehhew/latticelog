///|
/// Whitebox tests for Issue #88:
/// 1. Dual sparse `SparseIntSet` in `export_proof_dag_json` (nested LatticeJoin flattening + large arena).
/// 2. Node-bounded `ProofArena` GC (`total_allocated`, `StratumState.proof_alloc_bound`,
///    `fork()`/`clear_derived()`/`reset()` isolation, no unconditional compaction on `any_recomputed`,
///    and 50-round toggle stability with 0 zombie leak across SBOM, 4-`not`, and high-fan-in `SetUnion`).
/// 3. `EdbStore::remove_exact` Knuth Algorithm R + 25% shrink hysteresis, `row_width == 0`,
///    hash-chain collisions/wrap-around, mixed-`rel` `remove_key` forwarding, 0-key `lat` clear,
///    and 50-round add/retract stability.
/// 4. `ValTable::set_union` zero-alloc subset fast path (`b <= a` and `a <= b`).

///|
test "issue88: SparseIntSet and export_proof_dag_json nested LatticeJoin & large arena parity" {
  // Unit test SparseIntSet wrap/resize/clear
  let s = new_sparse_int_set()
  for i = 0; i < 64; i = i + 1 {
    assert_true(s.insert_new(i * 17))
    assert_false(s.insert_new(i * 17))
  }
  s.clear()
  for i = 0; i < 64; i = i + 1 {
    assert_true(s.insert_new(i * 17))
  }

  // Large arena (6,000+ nodes) + nested LatticeJoin flattening on SetUnion & Min<Int>
  let eng = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_proof_nodes=100_000),
  )
  eng.load_program(
    (
      #|rel Base(k: Int).
      #|rel Out(k: Int).
      #|rel TagSrc(k: Int, t: Str).
      #|lat Bag(k: Int; s: SetUnion).
      #|Out(k) :- Base(k).
      #|Bag(k; set[t]) :- TagSrc(k, t).
    ),
  )
  for i = 0; i < 3000; i = i + 1 {
    ignore(eng.add_fact("Base", [Int(i.to_int64())]))
  }
  for t = 0; t < 12; t = t + 1 {
    ignore(eng.add_fact("TagSrc", [Int(1L), Str("t\{t}")]))
  }
  ignore(eng.run())
  // Explain single node in 6k+ arena
  let j0 = eng.explain("Out", [Int(0L)]).unwrap()
  guard j0 is Object(o0) else { fail("expected JSON object") }
  guard o0["nodes"] is Object(n0) else { fail("expected nodes object") }
  assert_eq(n0.length(), 2) // EdbFact + RuleDerivation
  // Explain flattened 12-way SetUnion LatticeJoin (12 Edb + 12 Deriv + 1 flattened LatticeJoin = 25)
  let jbag = eng.explain("Bag", [Int(1L)]).unwrap()
  guard jbag is Object(ob) else { fail("expected JSON object") }
  guard ob["nodes"] is Object(nb) else { fail("expected nodes object") }
  assert_eq(nb.length(), 25)
  guard nb["24"] is Object(root_node) else { fail("expected root object") }
  assert_eq(root_node["type"], Json::string("LatticeJoin"))
  guard root_node["inputs"] is Array(inps) else {
    fail("expected inputs array")
  }
  assert_eq(inps.length(), 12)
}

///|
test "issue88: node-bounded ProofArena GC avoids unconditional compaction & leaks 0 zombies over 50 rounds" {
  // 1. SBOM-like > 4096-node arena: single VEX toggle must NOT compact unconditionally on run 1,
  //    yet 50 toggle rounds must stay strictly bounded with 0 zombie leak.
  let eng = Engine::new(
    config=EngineConfig::new(
      enable_provenance=true,
      max_facts=50_000,
      max_proof_nodes=100_000,
    ),
  )
  eng.load_program(
    (
      #|rel Dep(a: Int, b: Int).
      #|rel Vuln(p: Int, cve: Int).
      #|rel VexExempt(p: Int, cve: Int).
      #|rel Reach(a: Int, b: Int).
      #|rel Alert(p: Int, cve: Int).
      #|Reach(a, b) :- Dep(a, b).
      #|Reach(a, c) :- Dep(a, b), Reach(b, c).
      #|Alert(p, c) :- Vuln(p, c), not VexExempt(p, c).
      #|Alert(a, c) :- Reach(a, p), Vuln(p, c), not VexExempt(a, c).
    ),
  )
  for i = 0; i < 800; i = i + 1 {
    if i % 10 != 9 && i + 1 < 800 {
      ignore(eng.add_fact("Dep", [Int(i.to_int64()), Int((i + 1).to_int64())]))
    }
    if i % 10 == 9 {
      ignore(eng.add_fact("Vuln", [Int(i.to_int64()), Int((i / 10).to_int64())]))
    }
  }
  let init_st = eng.run()
  let live_base = init_st.proof_nodes()
  assert_true(live_base > 4096)
  assert_true(eng.proofs.total_allocated >= live_base.to_int64())

  // Check StratumState.proof_alloc_bound > 0 for Alert stratum & fork()/clear_derived() isolation
  let alert_stratum = eng.compiled.unwrap().checked.rel_stratum[eng.name_to_id["Alert"]]
  let orig_bound = eng.strata[alert_stratum].proof_alloc_bound
  assert_true(orig_bound >= 1600) // 800 Alert rows * 2 nodes (NegatedAbsence + RuleDerivation)

  let forked = eng.fork()
  assert_eq(forked.proofs.total_allocated, eng.proofs.total_allocated)
  assert_eq(forked.strata[alert_stratum].proof_alloc_bound, orig_bound)
  forked.clear_derived()
  assert_eq(forked.strata[alert_stratum].proof_alloc_bound, 0)
  assert_eq(eng.strata[alert_stratum].proof_alloc_bound, orig_bound)

  // Toggle 1: Alert recomputes (~1,600 nodes << live_base / 2) -> must NOT trigger immediate compaction!
  ignore(eng.add_fact("VexExempt", [Int(0L), Int(0L)]))
  let st1 = eng.run()
  assert_true(st1.proof_nodes() > live_base)
  assert_true(eng.proofs.dead_hint > 0)

  // Finish toggle 1 and run 50 full toggle rounds (100 runs): must stay strictly bounded!
  ignore(eng.retract("VexExempt", [Int(0L), Int(0L)]))
  ignore(eng.run())
  let mut max_seen = 0
  let mut saw_gc_drop = false
  let mut prev_len = eng.stats().proof_nodes()
  for _r = 0; _r < 50; _r = _r + 1 {
    ignore(eng.add_fact("VexExempt", [Int(0L), Int(0L)]))
    let sa = eng.run()
    if sa.proof_nodes() < prev_len {
      saw_gc_drop = true
    }
    prev_len = sa.proof_nodes()
    if prev_len > max_seen {
      max_seen = prev_len
    }
    ignore(eng.retract("VexExempt", [Int(0L), Int(0L)]))
    let sb = eng.run()
    if sb.proof_nodes() < prev_len {
      saw_gc_drop = true
    }
    prev_len = sb.proof_nodes()
    if prev_len > max_seen {
      max_seen = prev_len
    }
  }
  assert_true(saw_gc_drop)
  // Bounded near PROOF_GC_MIN_THRESHOLD (65_536 + 1 recompute wave), not linear 160,000+ zombie blowup!
  assert_true(max_seen < 72_000)
  assert_true(eng.explain("Alert", [Int(0L), Int(0L)]) is Some(_))

  // 2. Adversarial 4-`not` rule (5 proof nodes per row): Doc 14 P0-4 regression!
  //    With max_proof_nodes=200_000 (well above PROOF_GC_MIN_THRESHOLD=65_536),
  //    row-based dead_hint (~13,000) would NEVER exceed len/2 (32,768) and would grow linearly
  //    past 105,000; node-bounded proof_alloc_bound MUST trigger opportunistic GC near 65_536.
  let eng4 = Engine::new(
    config=EngineConfig::new(
      enable_provenance=true,
      max_facts=50_000,
      max_proof_nodes=200_000,
    ),
  )
  eng4.load_program(
    (
      #|rel Anchor(k: Int).
      #|rel Item(k: Int).
      #|rel Ban1(k: Int).
      #|rel Ban2(k: Int).
      #|rel Ban3(k: Int).
      #|rel Ban4(k: Int).
      #|rel Ok(k: Int).
      #|Ok(k) :- Item(k), not Ban1(k), not Ban2(k), not Ban3(k), not Ban4(k).
    ),
  )
  for i = 0; i < 4200; i = i + 1 {
    ignore(eng4.add_fact("Anchor", [Int(i.to_int64())]))
  }
  for i = 0; i < 200; i = i + 1 {
    ignore(eng4.add_fact("Item", [Int(i.to_int64())]))
  }
  ignore(eng4.run()) // 4200 + 200 + 200*5 = 5400 live nodes (> 4096)
  let ok_stratum = eng4.compiled.unwrap().checked.rel_stratum[eng4.name_to_id["Ok"]]
  assert_true(eng4.strata[ok_stratum].proof_alloc_bound >= 1000)
  let mut max4 = 0
  let mut drop4 = false
  let mut prev4 = eng4.stats().proof_nodes()
  for _r = 0; _r < 50; _r = _r + 1 {
    ignore(eng4.add_fact("Ban1", [Int(0L)]))
    let sa = eng4.run()
    if sa.proof_nodes() < prev4 {
      drop4 = true
    }
    prev4 = sa.proof_nodes()
    if prev4 > max4 {
      max4 = prev4
    }
    ignore(eng4.retract("Ban1", [Int(0L)]))
    let sb = eng4.run()
    if sb.proof_nodes() < prev4 {
      drop4 = true
    }
    prev4 = sb.proof_nodes()
    if prev4 > max4 {
      max4 = prev4
    }
  }
  assert_true(drop4)
  assert_true(max4 < 72_000)
  assert_true(eng4.explain("Ok", [Int(1L)]) is Some(_))

  // Adding a new rule clears Ok and must fold ALL proof_alloc_bound (5*N), not just 1*N rows
  let dead_before_add_rule = eng4.proofs.dead_hint
  let ok_bound_before_add_rule = eng4.strata[ok_stratum].proof_alloc_bound
  assert_true(ok_bound_before_add_rule >= 1000)
  eng4.load_program("rel Ok2(k: Int). Ok2(k) :- Ok(k).")
  assert_true(
    eng4.proofs.dead_hint - dead_before_add_rule >= ok_bound_before_add_rule,
  )

  // Verify Engine::reset() clears total_allocated, dead_hint, and strata cleanly
  eng4.reset()
  assert_eq(eng4.proofs.len(), 0)
  assert_eq(eng4.proofs.dead_hint, 0)
  assert_eq(eng4.proofs.total_allocated, 0L)
  assert_eq(eng4.strata.length(), 0)

  // 3. High-fan-in rule-derived SetUnion toggle (50 rounds, 60:1 proof-node-to-row ratio)
  let eng_su = Engine::new(
    config=EngineConfig::new(
      enable_provenance=true,
      max_facts=50_000,
      max_proof_nodes=200_000,
    ),
  )
  eng_su.load_program(
    (
      #|rel Anchor(k: Int).
      #|rel TagSrc(k: Int, t: Int).
      #|rel Suppress(k: Int).
      #|lat Bag(k: Int; s: SetUnion).
      #|Bag(k; set[t]) :- TagSrc(k, t), not Suppress(k).
    ),
  )
  for i = 0; i < 4200; i = i + 1 {
    ignore(eng_su.add_fact("Anchor", [Int(i.to_int64())]))
  }
  for k = 0; k < 25; k = k + 1 {
    for t = 0; t < 20; t = t + 1 {
      ignore(eng_su.add_fact("TagSrc", [Int(k.to_int64()), Int(t.to_int64())]))
    }
  }
  ignore(eng_su.run())
  let mut max_su = 0
  let mut drop_su = false
  let mut prev_su = eng_su.stats().proof_nodes()
  for _r = 0; _r < 50; _r = _r + 1 {
    ignore(eng_su.add_fact("Suppress", [Int(0L)]))
    let sa = eng_su.run()
    if sa.proof_nodes() < prev_su {
      drop_su = true
    }
    prev_su = sa.proof_nodes()
    if prev_su > max_su {
      max_su = prev_su
    }
    ignore(eng_su.retract("Suppress", [Int(0L)]))
    let sb = eng_su.run()
    if sb.proof_nodes() < prev_su {
      drop_su = true
    }
    prev_su = sb.proof_nodes()
    if prev_su > max_su {
      max_su = prev_su
    }
  }
  assert_true(drop_su)
  assert_true(max_su < 72_000)
  assert_true(eng_su.explain("Bag", [Int(1L)]) is Some(_))

  // 4. High-fan-in 0-rule EDB SetUnion (`add_fact` + `retract_key` + `load_program` schema add):
  //    EDB joins allocate 1 + 2*(M-1) nodes per key; must credit proof_alloc_bound & preserve across load_program!
  let eng_edb_su = Engine::new(
    config=EngineConfig::new(
      enable_provenance=true,
      max_facts=50_000,
      max_proof_nodes=200_000,
    ),
  )
  eng_edb_su.load_program(
    (
      #|rel Anchor(k: Int).
      #|lat EdbBag(k: Int; s: SetUnion).
    ),
  )
  for i = 0; i < 4200; i = i + 1 {
    ignore(eng_edb_su.add_fact("Anchor", [Int(i.to_int64())]))
  }
  for k = 0; k < 20; k = k + 1 {
    for t = 0; t < 40; t = t + 1 {
      ignore(
        eng_edb_su.add_fact("EdbBag", [
          Int(k.to_int64()),
          Set([Int(t.to_int64())]),
        ]),
      )
    }
  }
  ignore(eng_edb_su.run())
  // Adding an unrelated schema (`topology_changed && !rules_added`) MUST preserve EdbBag's proof_alloc_bound
  eng_edb_su.load_program("rel ExtraDecl(x: Int).")
  let edb_bag_s = eng_edb_su.compiled.unwrap().checked.rel_stratum[eng_edb_su.name_to_id["EdbBag"]]
  assert_true(eng_edb_su.strata[edb_bag_s].proof_alloc_bound >= 1500)
  let mut max_edb_su = 0
  let mut drop_edb_su = false
  let mut prev_edb_su = eng_edb_su.stats().proof_nodes()
  for _r = 0; _r < 50; _r = _r + 1 {
    for k = 0; k < 20; k = k + 1 {
      ignore(eng_edb_su.retract_key("EdbBag", [Int(k.to_int64())]))
    }
    let sa = eng_edb_su.run()
    if sa.proof_nodes() < prev_edb_su {
      drop_edb_su = true
    }
    prev_edb_su = sa.proof_nodes()
    if prev_edb_su > max_edb_su {
      max_edb_su = prev_edb_su
    }
    for k = 0; k < 20; k = k + 1 {
      for t = 0; t < 40; t = t + 1 {
        ignore(
          eng_edb_su.add_fact("EdbBag", [
            Int(k.to_int64()),
            Set([Int(t.to_int64())]),
          ]),
        )
      }
    }
    let sb = eng_edb_su.run()
    if sb.proof_nodes() < prev_edb_su {
      drop_edb_su = true
    }
    prev_edb_su = sb.proof_nodes()
    if prev_edb_su > max_edb_su {
      max_edb_su = prev_edb_su
    }
  }
  assert_true(drop_edb_su)
  assert_true(max_edb_su < 72_000)
  assert_true(eng_edb_su.explain("EdbBag", [Int(0L)]) is Some(_))
}

///|
test "issue88: EdbStore Knuth Algorithm R, 25% hysteresis, row_width==0, wrap-around & remove_key forwarding" {
  let vt = new_val_table()

  // 1. row_width == 0 (0-ary mixed relation) guard — must never touch slots/mask
  let edb0 = new_edb_store(0)
  assert_true(edb0.insert([], vt))
  assert_false(edb0.insert([], vt))
  assert_eq(edb0.entries.length(), 1)
  assert_true(edb0.remove_exact([], vt))
  assert_eq(edb0.entries.length(), 0)
  assert_false(edb0.remove_exact([], vt))
  assert_true(edb0.insert([], vt))
  assert_true(edb0.remove_key([], 0, vt))
  assert_eq(edb0.entries.length(), 0)

  // 2a. Deterministic wrap-around Knuth Algorithm R test across (cap-1=15) -> 0 -> 1:
  //     Place w0(nat=15) at slot 15, z0(nat=0) at slot 0, w1(nat=15) at slot 1.
  //     Deleting w0 MUST leave z0 untouched at slot 0 and jump w1 backward across slot 0 into slot 15!
  let edb_wrap = new_edb_store(2)
  let b15 : Array[Array[ValId]] = []
  let b0 : Array[Array[ValId]] = []
  let mut probe = 0
  while b15.length() < 2 || b0.length() < 1 {
    let k = vt.intern_int(probe.to_int64())
    let v = vt.intern_int(1L)
    let cand : FixedArray[ValId] = [k, v]
    let bucket = (hash_valids_fixed(cand, 2) & 15U).reinterpret_as_int()
    if bucket == 15 && b15.length() < 2 {
      b15.push([k, v])
    } else if bucket == 0 && b0.length() < 1 {
      b0.push([k, v])
    }
    probe += 1
  }
  let w0 = b15[0]
  let w1 = b15[1]
  let z0 = b0[0]
  assert_true(edb_wrap.insert(w0, vt))
  assert_true(edb_wrap.insert(z0, vt))
  assert_true(edb_wrap.insert(w1, vt))
  assert_eq(edb_wrap.slots.length(), 16)
  assert_eq(edb_wrap.slots[15], 0) // w0 at natural slot 15
  assert_eq(edb_wrap.slots[0], 1) // z0 at natural slot 0
  assert_eq(edb_wrap.slots[1], 2) // w1 wrapped from 15 -> 0 -> 1
  assert_true(edb_wrap.remove_exact(w0, vt))
  // Swap-remove moved w1 (entry 2) -> entry 0, and Knuth R jumped w1 to slot 15 while keeping z0 at slot 0!
  assert_eq(edb_wrap.slots[15], 0)
  assert_eq(edb_wrap.slots[0], 1)
  assert_eq(edb_wrap.slots[1], -1)
  assert_false(edb_wrap.contains(w0))
  assert_true(edb_wrap.contains(z0))
  assert_true(edb_wrap.contains(w1))

  // 2b. Hash-chain collisions & 25% shrink hysteresis (cap=32: stays 32 at len=9..15, shrinks to 16 at len=8)
  let edb = new_edb_store(2)
  let rows : Array[Array[ValId]] = []
  for i = 0; i < 20; i = i + 1 {
    let r = [vt.intern_int(i.to_int64()), vt.intern_int((i * 13 + 7).to_int64())]
    rows.push(r)
    assert_true(edb.insert(r, vt))
  }
  assert_eq(edb.slots.length(), 32)
  // Delete 11 rows (20 -> 9 > 32/4 = 8): slots MUST remain 32 (25% hysteresis — no eager fit_slots shrink!)
  for i = 0; i < 11; i = i + 1 {
    assert_true(edb.remove_exact(rows[i], vt))
    assert_false(edb.contains(rows[i]))
    assert_eq(edb.slots.length(), 32)
    // Every surviving row MUST remain findable across Knuth R backward-shift & wrap-around
    for j = i + 1; j < 20; j = j + 1 {
      assert_true(edb.contains(rows[j]))
    }
  }
  // Delete 1 more row (9 -> 8 <= 32/4): MUST shrink 32 -> 16!
  assert_true(edb.remove_exact(rows[11], vt))
  assert_eq(edb.entries.length(), 8)
  assert_eq(edb.slots.length(), 16)
  for j = 12; j < 20; j = j + 1 {
    assert_true(edb.contains(rows[j]))
  }
  // Mixed-rel `remove_key` forwarding (`key_arity == row_width == 2`) preserves Knuth R & hysteresis
  for j = 12; j < 19; j = j + 1 {
    assert_true(edb.remove_key(rows[j], 2, vt))
    assert_false(edb.contains(rows[j]))
    assert_eq(edb.slots.length(), 16)
  }
  assert_true(edb.remove_key(rows[19], 2, vt))
  assert_eq(edb.entries.length(), 0)
  assert_eq(edb.slots.length(), 0)

  // 3. 0-key lattice fast clear (`key_arity == 0`, `row_width == 1`)
  let edb_g = new_edb_store(1)
  assert_true(edb_g.insert([vt.intern_int(10L)], vt))
  assert_true(edb_g.insert([vt.intern_int(20L)], vt))
  assert_true(edb_g.remove_key([], 0, vt))
  assert_eq(edb_g.entries.length(), 0)
  assert_eq(edb_g.slots.length(), 0)
  assert_false(edb_g.remove_key([], 0, vt))

  // 4. 50-round add/retract stability on lattice EDB table (zero drift)
  let base_ext = vt.ext_arena_cells
  for i = 0; i < 64; i = i + 1 {
    assert_true(
      edb.insert([vt.intern_int(i.to_int64()), vt.intern_int(1L)], vt),
    )
  }
  let steady_cap = edb.slots.length()
  let steady_ext = vt.ext_arena_cells
  for r = 0; r < 50; r = r + 1 {
    let k = vt.intern_int((1000 + r).to_int64())
    let v = vt.intern_int(99L)
    assert_true(edb.insert([k, v], vt))
    assert_true(edb.remove_exact([k, v], vt))
    assert_eq(edb.entries.length(), 64)
    assert_eq(edb.slots.length(), steady_cap)
    assert_eq(vt.ext_arena_cells, steady_ext)
  }
  for i = 0; i < 64; i = i + 1 {
    assert_true(
      edb.remove_exact([vt.intern_int(i.to_int64()), vt.intern_int(1L)], vt),
    )
  }
  assert_eq(edb.entries.length(), 0)
  assert_eq(vt.ext_arena_cells, base_ext)
}

///|
test "issue88: ValTable::set_union zero-alloc subset fast path (b <= a and a <= b)" {
  let vt = new_val_table()
  let big_arr : Array[ValId] = Array::makei(300, i => {
    vt.intern_int(i.to_int64())
  })
  let big = vt.intern_set(big_arr)
  let one_in = vt.intern_set([vt.intern_int(150L)])
  let small_in = vt.intern_set([
    vt.intern_int(0L),
    vt.intern_int(149L),
    vt.intern_int(299L),
  ])
  let large_in = vt.intern_set(
    Array::makei(150, i => vt.intern_int((i * 2).to_int64())),
  )
  let one_out = vt.intern_set([vt.intern_int(999L)])

  let snap = vt.snapshot()
  // b <= a (1-elem, small subset, large subset, equal) -> exact `big` with 0 cells allocated
  assert_eq(vt.set_union(big, one_in).0, big.0)
  assert_eq(vt.set_union(big, small_in).0, big.0)
  assert_eq(vt.set_union(big, large_in).0, big.0)
  assert_eq(vt.set_union(big, big).0, big.0)
  // a <= b symmetric -> exact `big` with 0 cells allocated
  assert_eq(vt.set_union(one_in, big).0, big.0)
  assert_eq(vt.set_union(small_in, big).0, big.0)
  assert_eq(vt.set_union(large_in, big).0, big.0)
  assert_vt_snap_eq(vt.snapshot(), snap)

  // Genuine strict union allocates a new set with 301 elements
  let merged = vt.set_union(big, one_out)
  assert_true(merged != big && merged != one_out)
  assert_eq(vt.set_len(merged), 301)
  assert_true(vt.set_contains(merged, vt.intern_int(999L)))
  assert_true(vt.snapshot().sets_len == snap.sets_len + 1)
}
