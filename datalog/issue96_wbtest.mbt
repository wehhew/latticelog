///|
/// Whitebox tests for Issue #96:
/// - `max_join_steps` CPU DoS guard across all inner join/neg/agg loops
/// - Pre-commit `global_epoch` overflow protection & quiescent epoch renormalization
/// - Fork-safe `Engine::compact_values()` enforcing all 14 engine invariants

///|
fn assert_vt_set_invariants(vt : ValTable) -> Unit raise {
  // Pinned slot-0 sentinels
  assert_eq(vt.set_offsets[0], 0)
  assert_eq(vt.set_offsets[1], 0)
  assert_eq(vt.set_depths[0], 1)
  assert_eq(vt.set_tree_nodes[0], 1)
  assert_eq(vt.iv_flags[0], IV_FLAG_LO_NEG_INF | IV_FLAG_HI_POS_INF)
  let n_sets = vt.set_offsets.length() - 1
  for sid = 1; sid < n_sets; sid = sid + 1 {
    let start = vt.set_offsets[sid]
    let end = vt.set_offsets[sid + 1]
    assert_true(end > start)
    let mut max_child_depth = 0
    for i = start; i < end; i = i + 1 {
      let cur = vt.set_elems[i]
      if i > start {
        // Strictly ascending unsigned ValId.0 (UInt32) order
        assert_true(vt.set_elems[i - 1].0 < cur.0)
      }
      if cur.tag() == TAG_SET {
        let cd = vt.set_depths[cur.payload()]
        if cd > max_child_depth {
          max_child_depth = cd
        }
      }
    }
    assert_eq(vt.set_depths[sid], max_child_depth + 1)
  }
}

///|
test "issue96: max_join_steps trips E017 on S4 adversarial workload and recovers" {
  let cfg = EngineConfig::default().with_max_join_steps(500L)
  assert_eq(cfg.max_join_steps(), 500L)
  let eng = Engine::new(config=cfg)
  eng.load_program(
    (
      #|rel A(x: Int).
      #|rel B(y: Int).
      #|rel Hit(x: Int, y: Int).
      #|Hit(x, y) :- A(x), B(y), x + y == -1.
    ),
  )
  for i = 0; i < 40; i = i + 1 {
    ignore(eng.add_fact("A", [Int(i.to_int64())]))
    ignore(eng.add_fact("B", [Int(i.to_int64())]))
  }
  let res : Result[RunStats, DatalogError] = try Ok(eng.run()) catch {
    e => Err(e)
  }
  match res {
    Err(err) => {
      assert_eq(err.kind(), ResourceLimitExceeded)
      assert_eq(err.code(), "E017")
      assert_true(err.message().contains("max_join_steps"))
    }
    Ok(_) => fail("expected E017 max_join_steps")
  }
  assert_true(eng.is_aborted())
  assert_true(eng.stats().join_steps() > 500L)
  // compact_values must reject while aborted (E018) without clearing aborted
  let c_res : Result[Unit, DatalogError] = try Ok(eng.compact_values()) catch {
    e => Err(e)
  }
  match c_res {
    Err(err) => assert_eq(err.kind(), EngineAborted)
    Ok(_) => fail("expected E018 on compact_values while aborted")
  }
  assert_true(eng.is_aborted())
  eng.clear_derived()
  assert_false(eng.is_aborted())
  assert_eq(eng.stats().join_steps(), 0L)
  // Unlimited mode (0L) succeeds on identical S4 workload
  let eng_unlim = Engine::new(
    config=EngineConfig::default().with_max_join_steps(0L),
  )
  assert_eq(eng_unlim.config.max_join_steps(), 0L)
  eng_unlim.load_program(
    (
      #|rel A(x: Int).
      #|rel B(y: Int).
      #|rel Hit(x: Int, y: Int).
      #|Hit(x, y) :- A(x), B(y), x + y == -1.
    ),
  )
  for i = 0; i < 40; i = i + 1 {
    ignore(eng_unlim.add_fact("A", [Int(i.to_int64())]))
    ignore(eng_unlim.add_fact("B", [Int(i.to_int64())]))
  }
  let st = eng_unlim.run()
  assert_eq(eng_unlim.query("Hit").length(), 0)
  assert_true(st.join_steps() >= 1600L)
  let err64 = DatalogError::resource_limit_i64(
    "max_join_steps", 9_000_000_000L,
  )
  assert_eq(err64.kind(), ResourceLimitExceeded)
  assert_eq(err64.code(), "E017")
  assert_true(err64.message().contains("9000000000"))
}

///|
fn assert_join_steps_e017(res : Result[RunStats, DatalogError]) -> Unit raise {
  match res {
    Err(err) => {
      assert_eq(err.kind(), ResourceLimitExceeded)
      assert_eq(err.code(), "E017")
      assert_true(err.message().contains("max_join_steps"))
    }
    Ok(_) => fail("expected E017 max_join_steps abort")
  }
}

///|
test "issue96: max_join_steps guards every loop class (delta_tids, ProbeIndex, DedupCut, Intersect, NegCheck, Agg, ZoneMap)" {
  // 1. Recursive delta_tids + ProbeIndex (unfused via lat head)
  let e1 = Engine::new(config=EngineConfig::default().with_max_join_steps(80L))
  e1.load_program(
    (
      #|rel Edge(u: Int, v: Int).
      #|lat Dist(u: Int, v: Int; d: Min<Int>).
      #|Dist(u, v; 1) :- Edge(u, v).
      #|Dist(u, w; d + 1) :- Dist(u, v; d), Edge(v, w).
    ),
  )
  for i = 0; i < 20; i = i + 1 {
    ignore(e1.add_fact("Edge", [Int(i.to_int64()), Int((i + 1).to_int64())]))
  }
  let r1 : Result[RunStats, DatalogError] = try Ok(e1.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r1)
  assert_true(e1.is_aborted())
  e1.reset()
  assert_false(e1.is_aborted())

  // 2. ProbeIndex + DedupCut + precheck pfidx inner loop
  let e2 = Engine::new(config=EngineConfig::default().with_max_join_steps(60L))
  e2.load_program(
    (
      #|rel P(a: Int, b: Int).
      #|rel Q(b: Int, c: Int).
      #|rel R(c: Int, d: Int).
      #|rel Out(a: Int, d: Int).
      #|Out(a, d) :- P(a, b), Q(b, c), R(c, d).
    ),
  )
  for i = 0; i < 12; i = i + 1 {
    for j = 0; j < 12; j = j + 1 {
      ignore(e2.add_fact("P", [Int(i.to_int64()), Int(j.to_int64())]))
      ignore(e2.add_fact("Q", [Int(i.to_int64()), Int(j.to_int64())]))
      ignore(e2.add_fact("R", [Int(i.to_int64()), Int(j.to_int64())]))
    }
  }
  let r2 : Result[RunStats, DatalogError] = try Ok(e2.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r2)
  assert_true(e2.is_aborted())

  // 3. ProbeIntersectMin (triangle join)
  let e3 = Engine::new(config=EngineConfig::default().with_max_join_steps(80L))
  e3.load_program(
    (
      #|rel E(u: Int, v: Int).
      #|rel Tri(a: Int, b: Int, c: Int).
      #|Tri(a, b, c) :- E(a, b), E(b, c), E(a, c).
    ),
  )
  for i = 0; i < 12; i = i + 1 {
    for j = 0; j < 12; j = j + 1 {
      if i != j {
        ignore(e3.add_fact("E", [Int(i.to_int64()), Int(j.to_int64())]))
      }
    }
  }
  let r3 : Result[RunStats, DatalogError] = try Ok(e3.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r3)
  assert_true(e3.is_aborted())

  // 4a. NegCheck (NegIndex): 50 outer A rows + 50 NegIndex hits = 100 > 60
  let e4 = Engine::new(config=EngineConfig::default().with_max_join_steps(60L))
  e4.load_program(
    (
      #|rel A(x: Int).
      #|rel Bad(u: Int, v: Int).
      #|rel Good(x: Int).
      #|Good(x) :- A(x), not Bad(x, _).
    ),
  )
  for i = 0; i < 50; i = i + 1 {
    ignore(e4.add_fact("A", [Int(i.to_int64())]))
    ignore(e4.add_fact("Bad", [Int(i.to_int64()), Int(0L)]))
  }
  let r4 : Result[RunStats, DatalogError] = try Ok(e4.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r4)
  assert_true(e4.is_aborted())

  // 4b. NegCheck (NegScan): 50 outer A rows + 50 NegScan checks = 100 > 60
  let e4b = Engine::new(config=EngineConfig::default().with_max_join_steps(60L))
  e4b.load_program(
    (
      #|rel A(x: Int).
      #|rel Bad(u: Int, v: Int).
      #|rel Good(x: Int).
      #|Good(x) :- A(x), not Bad(_, _).
    ),
  )
  for i = 0; i < 50; i = i + 1 {
    ignore(e4b.add_fact("A", [Int(i.to_int64())]))
  }
  ignore(e4b.add_fact("Bad", [Int(0L), Int(0L)]))
  let r4b : Result[RunStats, DatalogError] = try Ok(e4b.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r4b)
  assert_true(e4b.is_aborted())

  // 5. Agg (eval_agg_step)
  let e5 = Engine::new(config=EngineConfig::default().with_max_join_steps(30L))
  e5.load_program(
    (
      #|rel Num(x: Int).
      #|rel Total(n: Int).
      #|Total(n) :- let n = agg count() over Num(_).
    ),
  )
  for i = 0; i < 100; i = i + 1 {
    ignore(e5.add_fact("Num", [Int(i.to_int64())]))
  }
  let r5 : Result[RunStats, DatalogError] = try Ok(e5.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r5)
  assert_true(e5.is_aborted())

  // 6. ScanFull ZoneMap-excluded page loop (closes O(outer * pages) CPU DoS bypass)
  let e6 = Engine::new(config=EngineConfig::default().with_max_join_steps(500L))
  e6.load_program(
    (
      #|rel A(x: Int).
      #|rel B(y: Int).
      #|rel C(z: Int).
      #|rel Out(x: Int, y: Int, z: Int).
      #|Out(x, y, z) :- A(x), B(y), C(z), z < x.
    ),
  )
  for i = 0; i < 20; i = i + 1 {
    ignore(e6.add_fact("A", [Int(i.to_int64())]))
    ignore(e6.add_fact("B", [Int(i.to_int64())]))
  }
  // 5 pages of C (5 * 1024 = 5120 rows), all >= 1000 so every page is ZoneMap-excluded for z < x
  for i = 0; i < 5120; i = i + 1 {
    ignore(e6.add_fact("C", [Int((1000 + i).to_int64())]))
  }
  let r6 : Result[RunStats, DatalogError] = try Ok(e6.run()) catch {
    e => Err(e)
  }
  assert_join_steps_e017(r6)
  assert_true(e6.is_aborted())
}

///|
test "issue96: epoch headroom renormalizes near MAX_INT32 across all epoch fields and guards next_epoch" {
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Edge(u: Str, v: Str).
      #|rel Blocked(u: Str).
      #|rel Open(u: Str).
      #|Edge("a", "b").
      #|Open(u) :- Edge(u, _), not Blocked(u).
    ),
  )
  ignore(eng.run())
  // Push all epochs up to 2_147_483_647 so next add_fact triggers headroom renormalization
  let shift = 2_147_483_647 - eng.global_epoch
  eng.global_epoch = 2_147_483_647
  for st in eng.strata {
    if st.last_seen_epoch > 0 {
      st.last_seen_epoch = st.last_seen_epoch + shift
    }
  }
  for tbl in eng.tables {
    let mut mx = 0
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let ne = tbl.epochs.get(tid) + shift
      tbl.epochs.set(tid, ne)
      if ne > mx {
        mx = ne
      }
    }
    tbl.max_epoch = mx
    tbl.delta_epoch = 2_147_483_647
    tbl.delta_tids.push(0)
  }
  for i = 0; i < eng.proofs.nodes.length(); i = i + 1 {
    eng.proofs.nodes[i] = remap_proof_node_epochs(eng.proofs.nodes[i], e => {
      if e > 0 {
        e + shift
      } else {
        0
      }
    })
  }
  // 1. add_fact triggers ensure_epoch_headroom(1) -> renormalizes cleanly
  assert_true(eng.add_fact("Edge", [Str("c"), Str("d")]))
  assert_true(eng.global_epoch > 0 && eng.global_epoch < 100)
  for tbl in eng.tables {
    assert_eq(tbl.delta_epoch, -1)
    assert_eq(tbl.delta_tids.length(), 0)
    if tbl.len > 0 {
      assert_true(tbl.max_epoch > 0 && tbl.max_epoch <= eng.global_epoch)
    }
  }
  for node in eng.proofs.nodes {
    match node {
      EdbFact(epoch~, ..) | NegatedAbsence(epoch~, ..) =>
        assert_true(epoch >= 0 && epoch <= eng.global_epoch)
      _ => ()
    }
  }
  ignore(eng.run())
  assert_eq(eng.query("Open"), [[Str("a")], [Str("c")]])
  assert_true(eng.explain("Open", [Str("a")]) is Some(_))
  assert_true(eng.explain("Open", [Str("c")]) is Some(_))

  // 2. load_program ground fact & FactBatchStager (load_json_rows) near MAX_INT32
  let shift2 = 2_147_483_647 - eng.global_epoch
  eng.global_epoch = 2_147_483_647
  for st in eng.strata {
    if st.last_seen_epoch > 0 {
      st.last_seen_epoch = st.last_seen_epoch + shift2
    }
  }
  for tbl in eng.tables {
    let mut mx = 0
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let ne = tbl.epochs.get(tid) + shift2
      tbl.epochs.set(tid, ne)
      if ne > mx {
        mx = ne
      }
    }
    tbl.max_epoch = mx
  }
  eng.load_program("Edge(\"e\", \"f\").")
  assert_true(eng.global_epoch < 100)
  let shift3 = 2_147_483_647 - eng.global_epoch
  eng.global_epoch = 2_147_483_647
  for st in eng.strata {
    if st.last_seen_epoch > 0 {
      st.last_seen_epoch = st.last_seen_epoch + shift3
    }
  }
  for tbl in eng.tables {
    let mut mx = 0
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let ne = tbl.epochs.get(tid) + shift3
      tbl.epochs.set(tid, ne)
      if ne > mx {
        mx = ne
      }
    }
    tbl.max_epoch = mx
  }
  assert_eq(
    eng.load_json_str_rows("Edge", "[{\"u\":\"g\",\"v\":\"h\"}]"),
    1,
  )
  assert_true(eng.global_epoch < 100)
  ignore(eng.run())
  assert_eq(eng.query("Open"), [[Str("a")], [Str("c")], [Str("e")], [Str("g")]])

  // 3. Direct next_epoch at MAX_INT32 raises E017
  eng.global_epoch = 2_147_483_647
  let ep_res : Result[Int32, DatalogError] = try Ok(eng.next_epoch()) catch {
    e => Err(e)
  }
  match ep_res {
    Err(err) => {
      assert_eq(err.kind(), ResourceLimitExceeded)
      assert_eq(err.code(), "E017")
    }
    Ok(_) => fail("expected E017 on next_epoch overflow")
  }
}

///|
test "issue96: compact_values satisfies all 14 invariants (nested Sets, Custom, 6 ProofNodes, fork, RowView, ZoneMap, agg_caches)" {
  let eng = Engine::new(
    config=EngineConfig::new(
      enable_provenance=true,
      widen_delay=2,
      narrow_iterations=4,
      widen_thresholds=[0L, 16L, 64L],
    ),
  )
  eng.register_lattice(
    "KeepLast",
    LatticeOps::new(join=(a, b) => {
      match (a, b) {
        (Custom(tag=t1, payload=p1), Custom(tag=t2, payload=p2)) =>
          if t2 > t1 || (t2 == t1 && p2.length() >= p1.length()) {
            b
          } else {
            a
          }
        _ => b
      }
    }),
  )
  eng.load_program(
    (
      #|rel Item(k: Str, v: Str, n: Int).
      #|rel Edge(u: Int, v: Int).
      #|rel Guarded(k: Str, flag: Str).
      #|lat Cap(k: Str; c: Min<Int>).
      #|lat Tags(k: Str; s: SetUnion).
      #|lat Blob(k: Str; b: KeepLast).
      #|lat Bound(v: Int; r: Interval).
      #|rel Out(k: Str, msg: Str).
      #|rel High(k: Str, n: Int).
      #|rel AggOut(k: Str, cnt: Int).
      #|rel NegMismatch(k: Str).
      #|Bound(0; iv(0, 0)).
      #|Bound(v; iv_add(iv_meet(r, iv_le(48)), iv(1, 2))) :- Bound(u; r), Edge(u, v).
      #|Edge(0, 1). Edge(1, 0). Edge(1, 2).
      #|Out(k, str_concat(v, "_ok")) :- Item(k, v, _), v != "drop_me", not Guarded(k, _).
      #|High(k, n) :- Item(k, _, n), n > 5000000000.
      #|AggOut(k, cnt) :- Item(k, _, _), let cnt = agg count() over Item(k, _, _).
      #|NegMismatch(k) :- Item(k, _, _), not Cap(k; 999).
      #|Tags(k; set[v]) :- Item(k, v, _).
    ),
  )
  // Churn garbage strings, big ints, floats, nested sets, intervals, and Custom(Bytes)
  for i = 0; i < 60; i = i + 1 {
    let k = "tmp_\{i}"
    let v = "garbage_payload_string_\{i}_xxxxxxxxxxxxxxxxxxxx"
    let big = 9_000_000_000L + i.to_int64()
    ignore(eng.add_fact("Item", [Str(k), Str(v), Int(big)]))
    ignore(
      eng.add_fact("Tags", [
        Str(k),
        Set([Set([Str("nested_tmp_\{i}"), Int(big)]), Set([]), Interval(lo=None, hi=None)]),
      ]),
    )
    ignore(
      eng.add_fact("Blob", [
        Str(k),
        Custom(tag=i, payload=Bytes::make(64, (i % 251).to_byte())),
      ]),
    )
  }
  // Live survivors exercising ALL pools + nested depth-3 sets + Custom + LatticeJoin + Widened + Narrowed + NegatedAbsence(wildcard + ValueMismatch) + Agg
  let live_big = 8_000_000_123L
  let live_blob = Value::Custom(tag=7, payload=b"live_custom_payload_bytes")
  ignore(eng.add_fact("Item", [Str("keep"), Str("live_val"), Int(live_big)]))
  ignore(eng.add_fact("Cap", [Str("keep"), Int(42L)]))
  ignore(eng.add_fact("Cap", [Str("keep"), Int(10L)]))
  ignore(
    eng.add_fact("Tags", [
      Str("keep"),
      Set([
        Set([Set([Str("deep_z"), Int(live_big), Float(3.25), Interval(lo=Some(1L), hi=Some(9L)), live_blob])]),
        Set([Str("mid_a"), Interval(lo=None, hi=None)]),
        Set([]),
      ]),
    ]),
  )
  ignore(eng.add_fact("Blob", [Str("keep"), live_blob]))
  ignore(eng.run())
  // Retract all 60 temporary rows so only dead proofs/pool entries remain
  for i = 0; i < 60; i = i + 1 {
    let k = "tmp_\{i}"
    let v = "garbage_payload_string_\{i}_xxxxxxxxxxxxxxxxxxxx"
    let big = 9_000_000_000L + i.to_int64()
    ignore(eng.retract("Item", [Str(k), Str(v), Int(big)]))
    ignore(eng.retract_key("Tags", [Str(k)]))
    ignore(eng.retract_key("Blob", [Str(k)]))
  }
  ignore(eng.run())

  // Artificially mark an agg_cache partitioned to verify compact_values clears it
  let mut marked_cache = false
  for st in eng.strata {
    for c in st.agg_caches {
      c.partitioned = true
      marked_cache = true
    }
  }
  assert_true(marked_cache)

  let before_cells = eng.stats().arena_cells()
  let before_bytes = eng.stats().string_bytes()
  let before_ext = eng.vt.ext_arena_cells
  let before_out = eng.query("Out")
  let before_high = eng.query("High")
  let before_agg = eng.query("AggOut")
  let before_tags = eng.query("Tags")
  let before_blob = eng.query("Blob")
  let before_bound = eng.query("Bound")
  let before_neg = eng.query("NegMismatch")

  // Snapshot explain() JSON across ALL 6 ProofNode variants before compact_values()
  let exp_edb = eng.explain("Item", [Str("keep"), Str("live_val"), Int(live_big)])
  let exp_out = eng.explain("Out", [Str("keep"), Str("live_val_ok")])
  let exp_agg = eng.explain("AggOut", [Str("keep"), Int(1L)])
  let exp_join = eng.explain("Tags", [Str("keep")])
  let exp_bound = eng.explain("Bound", [Int(2L)])
  let exp_neg = eng.explain("NegMismatch", [Str("keep")])
  assert_true(exp_edb is Some(_))
  assert_true(exp_out is Some(_))
  assert_true(exp_agg is Some(_))
  assert_true(exp_join is Some(_))
  assert_true(exp_bound is Some(_))
  assert_true(exp_neg is Some(_))
  let bound_str = exp_bound.unwrap().stringify()
  assert_true(bound_str.contains("\"type\":\"Widened\""))
  assert_true(bound_str.contains("\"type\":\"Narrowed\""))
  assert_true(exp_out.unwrap().stringify().contains("\"type\":\"NegatedAbsence\""))
  assert_true(exp_neg.unwrap().stringify().contains("\"reason\":\"value_mismatch\""))
  assert_true(exp_join.unwrap().stringify().contains("\"type\":\"LatticeJoin\""))

  // Fork child & capture escaped RowViews BEFORE compacting parent
  let child = eng.fork()
  let escaped_item : Array[RowView] = []
  eng.query_rows("Item", rv => escaped_item.push(rv))
  let escaped_tags : Array[RowView] = []
  eng.query_rows("Tags", rv => escaped_tags.push(rv))

  eng.compact_values()

  // 1. Memory strictly reclaimed & ext_arena_cells preserved accurately
  assert_true(eng.stats().arena_cells() < before_cells)
  assert_true(eng.stats().string_bytes() < before_bytes)
  assert_eq(eng.vt.ext_arena_cells, before_ext)

  // 2. ValTable set invariants (strictly ascending ValId.0 + slot-0 sentinels)
  assert_vt_set_invariants(eng.vt)

  // 3. StratumState.agg_caches cleared, FlatHashIndex cleared & refunded, ZoneMap invalidated
  for st in eng.strata {
    for c in st.agg_caches {
      assert_false(c.partitioned)
    }
  }
  let mut expected_pk_slots = 0
  for tbl in eng.tables {
    expected_pk_slots += tbl.pk_slots.length()
    for idx in tbl.indexes {
      assert_eq(idx.charged_entries(), 0)
    }
    for zm in tbl.zone_maps {
      match zm {
        Some(IntZone(_, _, valid)) | Some(FloatZone(_, _, valid)) =>
          for v in valid {
            assert_false(v)
          }
        None => ()
      }
    }
  }
  assert_eq(eng.idx_budget.used_entries, expected_pk_slots)

  // 4. All query() & 6-variant explain() JSON byte-identical before vs after
  assert_eq(eng.query("Out"), before_out)
  assert_eq(eng.query("High"), before_high)
  assert_eq(eng.query("AggOut"), before_agg)
  assert_eq(eng.query("Tags"), before_tags)
  assert_eq(eng.query("Blob"), before_blob)
  assert_eq(eng.query("Bound"), before_bound)
  assert_eq(eng.query("NegMismatch"), before_neg)
  assert_eq(
    eng.explain("Item", [Str("keep"), Str("live_val"), Int(live_big)]),
    exp_edb,
  )
  assert_eq(eng.explain("Out", [Str("keep"), Str("live_val_ok")]), exp_out)
  assert_eq(eng.explain("AggOut", [Str("keep"), Int(1L)]), exp_agg)
  assert_eq(eng.explain("Tags", [Str("keep")]), exp_join)
  assert_eq(eng.explain("Bound", [Int(2L)]), exp_bound)
  assert_eq(eng.explain("NegMismatch", [Str("keep")]), exp_neg)

  // 5. Escaped RowViews captured before compact_values remain valid
  assert_eq(escaped_item.length(), 1)
  assert_eq(escaped_item[0].get_str(0), "keep")
  assert_eq(escaped_item[0].get_str(1), "live_val")
  assert_eq(escaped_item[0].get_int64(2), live_big)
  assert_eq(escaped_tags.length(), 1)
  assert_eq(escaped_tags[0].to_values(), before_tags[0])

  // 6. Forked child has ZERO aliasing with parent's compacted CompiledProgram & ProofArena
  assert_eq(child.query("Out"), before_out)
  assert_eq(child.explain("Out", [Str("keep"), Str("live_val_ok")]), exp_out)
  assert_true(
    child.add_fact("Item", [Str("c2"), Str("child_val"), Int(6_000_000_000L)]),
  )
  ignore(child.run())
  assert_true(child.query("Out").contains([Str("c2"), Str("child_val_ok")]))
  assert_true(child.query("High").contains([Str("c2"), Int(6_000_000_000L)]))
  assert_false(eng.query("Out").contains([Str("c2"), Str("child_val_ok")]))

  // 7. Parent post-compact incremental add_fact + ZoneMap + Filter(Const) + retract work cleanly
  assert_true(
    eng.add_fact("Item", [Str("p2"), Str("drop_me"), Int(7_000_000_000L)]),
  )
  assert_true(
    eng.add_fact("Item", [Str("p3"), Str("ok_val"), Int(7_000_000_001L)]),
  )
  ignore(eng.run())
  assert_false(eng.query("Out").contains([Str("p2"), Str("drop_me_ok")]))
  assert_true(eng.query("Out").contains([Str("p3"), Str("ok_val_ok")]))
  assert_true(eng.query("High").contains([Str("p3"), Int(7_000_000_001L)]))
  // Duplicate add_fact returns false & retract finds remapped PK/EdbStore rows
  assert_false(
    eng.add_fact("Item", [Str("keep"), Str("live_val"), Int(live_big)]),
  )
  assert_true(
    eng.retract("Item", [Str("keep"), Str("live_val"), Int(live_big)]),
  )
  ignore(eng.run())
  assert_false(eng.query("Out").contains([Str("keep"), Str("live_val_ok")]))
}

///|
fn collect_compiled_const_vids(cp : CompiledProgram) -> Array[UInt] {
  let out : Array[UInt] = []
  cp.for_each_const(v => out.push(v.0))
  out
}

///|
test "issue96: non-vacuous CompiledProgram constant ValId shift, fork isolation & Engine::run epoch headroom" {
  // Step 1: Load ONLY base schemas first so garbage facts advance pool indices BEFORE rules compile
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Item(k: Str, s: Str, big: Int, f: Float).
      #|rel Matched(k: Str, tag: Str).
      #|rel HighBig(k: Str, big: Int).
      #|rel HighFloat(k: Str).
    ),
  )

  // Step 2: Insert & retract 64 garbage rows so str_pool, big_int_pool, and float_pool reach index >= 64
  for i = 0; i < 64; i = i + 1 {
    let row : Array[Value] = [
      Str("dead_k_\{i}"),
      Str("dead_s_\{i}"),
      Int(4_000_000_000L + i.to_int64()),
      Float(10.5 + i.to_double()),
    ]
    ignore(eng.add_fact("Item", row))
    assert_true(eng.retract("Item", row))
  }

  // Step 3: Incrementally load rules whose constants land at pool slots >= 64
  // (body pattern literal -> CompiledRule.const_vals; BigInt/Float/Str exprs -> CompiledExpr::Const + ZonePred)
  eng.load_program(
    (
      #|Matched(k, tag) :-
      #|  Item(k, "live_pat", _, _),
      #|  let tag = str_concat(k, "_suf").
      #|HighBig(k, b) :-
      #|  Item(k, _, b, _),
      #|  b > 9000000000.
      #|HighFloat(k) :-
      #|  Item(k, _, _, f),
      #|  f > 999.25.
    ),
  )
  assert_true(
    eng.add_fact("Item", [
      Str("row1"),
      Str("live_pat"),
      Int(9_500_000_000L),
      Float(1000.5),
    ]),
  )
  ignore(eng.run())
  assert_eq(eng.query("Matched"), [[Str("row1"), Str("row1_suf")]])
  assert_eq(eng.query("HighBig"), [[Str("row1"), Int(9_500_000_000L)]])
  assert_eq(eng.query("HighFloat"), [[Str("row1")]])

  // Step 4: Snapshot compiled ValIds BEFORE compact_values & fork child
  let old_vids = collect_compiled_const_vids(eng.compiled.unwrap())
  assert_true(old_vids.length() >= 4)
  let child = eng.fork()

  // Step 5: Compact parent -> MUST numerically shift compiled ValIds while child keeps old ValIds intact!
  eng.compact_values()
  let new_vids = collect_compiled_const_vids(eng.compiled.unwrap())
  let child_vids = collect_compiled_const_vids(child.compiled.unwrap())
  assert_eq(new_vids.length(), old_vids.length())
  assert_eq(child_vids, old_vids)
  let mut shifted_count = 0
  for i = 0; i < old_vids.length(); i = i + 1 {
    if new_vids[i] != old_vids[i] {
      shifted_count += 1
    }
  }
  // Strictly non-vacuous proof that const_vals & CompiledExpr::Const were remapped (not identity!)
  assert_true(shifted_count >= 4)

  // Step 6: Both compacted parent AND uncompacted forked child evaluate new facts identically
  let new_match : Array[Value] = [
    Str("row2"),
    Str("live_pat"),
    Int(9_800_000_000L),
    Float(1200.5),
  ]
  let new_miss : Array[Value] = [
    Str("row3"),
    Str("other_pat"),
    Int(8_000_000_000L),
    Float(500.5),
  ]
  assert_true(eng.add_fact("Item", new_match))
  assert_true(eng.add_fact("Item", new_miss))
  assert_true(child.add_fact("Item", new_match))
  assert_true(child.add_fact("Item", new_miss))
  ignore(eng.run())
  ignore(child.run())
  assert_eq(eng.query("Matched"), child.query("Matched"))
  assert_eq(eng.query("HighBig"), child.query("HighBig"))
  assert_eq(eng.query("HighFloat"), child.query("HighFloat"))
  assert_eq(eng.query("Matched").length(), 2)
  assert_eq(eng.query("HighBig").length(), 2)
  assert_eq(eng.query("HighFloat").length(), 2)

  // Step 7: Exercise Engine::run() pre-run epoch headroom renormalization directly
  let shift = 2_147_483_642 - eng.global_epoch
  eng.global_epoch = 2_147_483_642
  for st in eng.strata {
    if st.last_seen_epoch > 0 {
      st.last_seen_epoch = st.last_seen_epoch + shift
    }
  }
  for tbl in eng.tables {
    let mut mx = 0
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let ne = tbl.epochs.get(tid) + shift
      tbl.epochs.set(tid, ne)
      if ne > mx {
        mx = ne
      }
    }
    tbl.max_epoch = mx
  }
  ignore(eng.run())
  assert_true(eng.global_epoch > 0 && eng.global_epoch < 100)
  assert_eq(eng.query("Matched").length(), 2)
}
