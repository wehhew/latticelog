///|
/// Whitebox Stage 7B tests:
/// 1. Physical zero-aliasing proof for `Engine::fork()` across every mutable
///    `FixedArray` page, `ValTable` pool/slot table, `EdbStore`, `FlatHashIndex`,
///    `StratumState`, `ProofArena`, and all 6 mutable registries/containers.
/// 2. Full lifecycle isolation: child `add_fact`, `retract`, `clear_derived`,
///    `load_program`, `register_fn`, `register_lattice`, `load_json_str_doc`,
///    `ProofArena` compaction, and `aborted` lock leave parent 100% untouched.
/// 3. `PlanSummary` defensive cloning isolation across `explain_plan()`.
/// 4. Strict zero-`ValTable`-allocation proof for `explain_json[_str]` and
///    `retract_key_json[_str]` across all `ColType`s.

///|
fn assert_vt_snap_eq(a : ValTableSnapshot, b : ValTableSnapshot) -> Unit raise {
  assert_eq(a.arena_cells, b.arena_cells)
  assert_eq(a.string_bytes, b.string_bytes)
  assert_eq(a.strings_len, b.strings_len)
  assert_eq(a.int64s_len, b.int64s_len)
  assert_eq(a.floats_len, b.floats_len)
  assert_eq(a.sets_len, b.sets_len)
  assert_eq(a.set_elems_len, b.set_elems_len)
  assert_eq(a.ivs_len, b.ivs_len)
  assert_eq(a.exts_len, b.exts_len)
}

///|
test "stage7b wb: Engine::fork zero physical aliasing across all backing pages and pools" {
  let parent = Engine::new(
    config=EngineConfig::new(
      widen_delay=2,
      enable_provenance=true,
      max_proof_nodes=8000,
    ),
  )
  parent.register_lattice(
    "BitOr",
    LatticeOps::new(join=(a, b) => {
      match (a, b) {
        (Int(x), Int(y)) => Int(x | y)
        _ => raise DatalogError::type_mismatch("BitOr expects Int")
      }
    }),
  )
  parent.register_fn("mk_bit", 1, is_monotone=true, args => {
    match args[0] {
      Int(x) => Int(x)
      _ => raise DatalogError::type_mismatch("mk_bit expects Int")
    }
  })
  parent.load_program(
    (
      #|rel Node(id: Int, tag: Str).
      #|rel Edge(u: Int, v: Int).
      #|rel Reach(u: Int, v: Int).
      #|lat Range(k: Str; iv: Interval).
      #|lat Flags(k: Str; mask: BitOr).
      #|rel CountDeg(u: Int, deg: Int).
      #|Edge(0, 1). Edge(1, 2). Edge(2, 0).
      #|Reach(u, v) :- Edge(u, v).
      #|Reach(u, w) :- Reach(u, v), Edge(v, w).
      #|Range("x"; iv(0, 0)).
      #|Range("x"; iv_add(r, iv(1, 1))) :- Range("x"; r).
      #|Flags("a"; mk_bit(1)). Flags("a"; mk_bit(4)).
      #|CountDeg(u, n) :- Node(u, _), let n = agg count() over Edge(u, _).
    ),
  )
  // Populate > 1024 rows in pure-EDB `Node` so Page-0 AND Page-1 both exist!
  for i = 0; i < 1050; i = i + 1 {
    ignore(parent.add_fact("Node", [Int(i.to_int64()), Str("node_\{i}")]))
  }
  ignore(parent.load_json_str_doc("{\"k\": [1, 2]}"))
  ignore(parent.run())

  // Ensure secondary index exists on Edge (`Edge[u]` or `Edge[v]`) and is populated
  let node_rid = parent.name_to_id["Node"]
  let edge_rid = parent.name_to_id["Edge"]
  let range_rid = parent.name_to_id["Range"]
  let reach_rid = parent.name_to_id["Reach"]
  assert_true(parent.tables[node_rid].cols[0].pages.length() >= 2)
  assert_true(parent.tables[edge_rid].indexes.length() >= 1)
  assert_true(parent.tables[edge_rid].indexes[0].buckets.length() > 0)
  assert_true(parent.tables[range_rid].upgrades.pages.length() >= 1)
  assert_true(parent.tables[range_rid].proofs.pages.length() >= 1)
  assert_true(parent.tables[range_rid].edb is Some(_))

  // Snapshot parent internal cells before fork + child corruption
  let p_node_p0_0 = parent.tables[node_rid].cols[0].pages[0][0]
  let p_node_p1_0 = parent.tables[node_rid].cols[0].pages[1][0]
  let p_node_ep_0 = parent.tables[node_rid].epochs.pages[0][0]
  let p_node_pk_0 = parent.tables[node_rid].pk_slots[0]
  let p_edge_bkt_0 = parent.tables[edge_rid].indexes[0].buckets[0]
  let p_edge_nxt_0 = parent.tables[edge_rid].indexes[0].next_tid.pages[0][0]
  let p_rng_up_0 = parent.tables[range_rid].upgrades.pages[0][0]
  let p_rng_pf_0 = parent.tables[range_rid].proofs.pages[0][0]
  let p_rng_edb_0 = parent.tables[range_rid].edb.unwrap().entries[0][0].0
  let p_rng_edb_slot_0 = parent.tables[range_rid].edb.unwrap().slots[0]
  let p_str_slot_0 = parent.vt.str_slots[0]
  let p_str_len = parent.vt.strings.length()
  let p_proof_len = parent.proofs.len()
  let p_proof_total_alloc = parent.proofs.total_allocated
  let p_stratum0_bound = parent.strata[0].proof_alloc_bound
  let p_reach_rows = parent.query("Reach")
  let p_range_rows = parent.query("Range")
  let p_flags_rows = parent.query("Flags")
  let p_dag = parent.explain("Range", [Str("x")])

  // Fork and aggressively mutate child's backing arrays IN PLACE
  let child = parent.fork()
  child.tables[node_rid].cols[0].pages[0][0] = 0xDEAD_BEEFU
  child.tables[node_rid].cols[0].pages[1][0] = 0xCAFE_BABEU
  child.tables[node_rid].epochs.pages[0][0] = -777
  child.tables[node_rid].pk_slots[0] = -888
  child.tables[edge_rid].indexes[0].buckets[0] = -999
  child.tables[edge_rid].indexes[0].next_tid.pages[0][0] = -555
  child.tables[range_rid].upgrades.pages[0][0] = -444
  child.tables[range_rid].proofs.pages[0][0] = -333
  child.tables[range_rid].edb.unwrap().entries[0][0] = ValId(0x1234U)
  child.tables[range_rid].edb.unwrap().slots[0] = -222
  child.tables[reach_rid].delta_tids.push(99999)
  child.vt.strings.push("corrupted_child_only")
  child.vt.str_slots[0] = -123
  child.vt.arena_cells = 0
  child.idx_budget.used_entries = 0
  child.proofs.nodes.clear()
  child.proofs.total_allocated = 999_999L
  child.strata[0].proof_alloc_bound = 888_888
  child.custom_lattices.idx.clear()
  child.custom_lattices.ops.clear()
  child.custom_fns.idx.clear()
  child.custom_fns.entries.clear()
  child.schemas[0].key_cols.clear()
  child.schemas.clear()
  child.name_to_id.clear()
  child.rules.clear()
  child.rule_sources.clear()
  child.stratum_has_widen.clear()

  // Verify parent physical cells & observables are 100% UNCHANGED
  assert_eq(parent.tables[node_rid].cols[0].pages[0][0], p_node_p0_0)
  assert_eq(parent.tables[node_rid].cols[0].pages[1][0], p_node_p1_0)
  assert_eq(parent.tables[node_rid].epochs.pages[0][0], p_node_ep_0)
  assert_eq(parent.tables[node_rid].pk_slots[0], p_node_pk_0)
  assert_eq(parent.tables[edge_rid].indexes[0].buckets[0], p_edge_bkt_0)
  assert_eq(
    parent.tables[edge_rid].indexes[0].next_tid.pages[0][0],
    p_edge_nxt_0,
  )
  assert_eq(parent.tables[range_rid].upgrades.pages[0][0], p_rng_up_0)
  assert_eq(parent.tables[range_rid].proofs.pages[0][0], p_rng_pf_0)
  assert_eq(parent.tables[range_rid].edb.unwrap().entries[0][0].0, p_rng_edb_0)
  assert_eq(parent.tables[range_rid].edb.unwrap().slots[0], p_rng_edb_slot_0)
  assert_eq(parent.vt.str_slots[0], p_str_slot_0)
  assert_eq(parent.vt.strings.length(), p_str_len)
  assert_eq(parent.proofs.len(), p_proof_len)
  assert_eq(parent.proofs.total_allocated, p_proof_total_alloc)
  assert_eq(parent.strata[0].proof_alloc_bound, p_stratum0_bound)
  assert_eq(parent.query("Reach"), p_reach_rows)
  assert_eq(parent.query("Range"), p_range_rows)
  assert_eq(parent.query("Flags"), p_flags_rows)
  assert_eq(parent.explain("Range", [Str("x")]), p_dag)
}

///|
test "stage7b wb: Engine::fork full lifecycle isolation (mutate, register, load, compact, abort)" {
  let parent = Engine::new(
    config=EngineConfig::new(enable_provenance=true, max_proof_nodes=120),
  )
  parent.load_program(
    (
      #|rel Edge(u: Str, v: Str).
      #|rel Reach(u: Str, v: Str).
      #|rel DivInput(k: Str, d: Int).
      #|rel DivOut(k: Str, q: Int).
      #|Edge("a", "b"). Edge("b", "c").
      #|Reach(u, v) :- Edge(u, v).
      #|Reach(u, w) :- Reach(u, v), Edge(v, w).
      #|DivInput("ok", 2).
      #|DivOut(k, 10 / d) :- DivInput(k, d).
    ),
  )
  ignore(parent.run())
  let p_vt_snap = parent.vt.snapshot()
  let p_ext = parent.vt.ext_arena_cells
  let p_idx = parent.idx_budget.used_entries
  let p_stats = parent.stats()
  let p_plan = parent.explain_plan()
  let p_reach = parent.query("Reach")
  let p_dag = parent.explain("Reach", [Str("a"), Str("c")])
  let p_next_json = parent.next_json_node_id

  // Also test PlanSummary defensive cloning isolation
  let p_plan_mut = parent.explain_plan()
  p_plan_mut.relations[0].key_cols.push(("injected", Int))
  p_plan_mut.relations.clear()

  let child = parent.fork()
  // 1. Mutate facts, run, trigger ProofArena compaction via repeated add/retract cycles
  for i = 0; i < 15; i = i + 1 {
    let k = "ephemeral_\{i}"
    ignore(child.add_fact("Edge", [Str("c"), Str(k)]))
    ignore(child.run())
    ignore(child.retract("Edge", [Str("c"), Str(k)]))
    ignore(child.run())
  }
  // 2. Register child-only custom fn & lattice + load_program + load_json_str_doc
  child.register_lattice("ChildOnlyLat", LatticeOps::new(join=(a, _) => a))
  child.register_fn("child_fn", 1, args => args[0])
  child.load_program(
    (
      #|lat ChildLat(k: Str; v: ChildOnlyLat).
      #|ChildLat("z"; child_fn(42)).
    ),
  )
  ignore(child.load_json_str_doc("{\"child\": true}"))
  ignore(child.run())
  // 3. Clear derived and re-run on child
  child.clear_derived()
  ignore(child.run())
  assert_eq(child.query("ChildLat"), [[Str("z"), Int(42L)]])
  // 4. Trigger runtime abort on child and verify child.fork() raises E018
  ignore(child.add_fact("DivInput", [Str("bad"), Int(0L)]))
  let child_aborted = try {
    ignore(child.run())
    false
  } catch {
    e => e.kind() == DivisionByZero
  }
  assert_true(child_aborted)
  assert_true(child.is_aborted())
  let fork_aborted = try {
    ignore(child.fork())
    false
  } catch {
    e => e.kind() == EngineAborted && e.code() == "E018"
  }
  assert_true(fork_aborted)

  // Verify parent is 100% untouched across every observable and internal counter
  assert_false(parent.is_aborted())
  assert_vt_snap_eq(parent.vt.snapshot(), p_vt_snap)
  assert_eq(parent.vt.ext_arena_cells, p_ext)
  assert_eq(parent.idx_budget.used_entries, p_idx)
  assert_eq(parent.stats().total_facts(), p_stats.total_facts())
  assert_eq(parent.stats().arena_cells(), p_stats.arena_cells())
  assert_eq(parent.stats().index_entries(), p_stats.index_entries())
  assert_eq(parent.stats().proof_nodes(), p_stats.proof_nodes())
  assert_eq(parent.stats().string_bytes(), p_stats.string_bytes())
  assert_eq(parent.next_json_node_id, p_next_json)
  assert_eq(parent.custom_lattices.idx.length(), 0)
  assert_eq(parent.custom_lattices.ops.length(), 0)
  assert_eq(parent.custom_fns.idx.length(), 0)
  assert_eq(parent.custom_fns.entries.length(), 0)
  assert_eq(parent.explain_plan(), p_plan)
  assert_eq(parent.query("Reach"), p_reach)
  assert_eq(parent.explain("Reach", [Str("a"), Str("c")]), p_dag)
  // Parent can still load & run cleanly without seeing ChildOnlyLat / child_fn
  let unknown_in_parent = try {
    parent.load_program("lat X(k: Str; v: ChildOnlyLat).")
    false
  } catch {
    e => e.kind() == UnknownLattice
  }
  assert_true(unknown_in_parent)
}

///|
test "stage7b wb: explain_json and retract_key_json perform zero ValTable allocation" {
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel KV(s: Str, id: Int, f: Float, tags: Set, iv: Interval, anyv: Any).
      #|KV("hit", 9007199254740993, 1.5, set["x"], iv(1, 5), "ok").
    ),
  )
  ignore(eng.run())

  let before = eng.vt.snapshot()
  // Misses with brand-new strings, big ints, floats, sets, intervals, custom values
  let r1 = eng.explain_json_str(
    "KV", "[\"unseen_str_1\", 9007199254740999, 2.75, [\"new_tag_1\", \"new_tag_2\"], {\"$interval\": {\"lo\": 10, \"hi\": 20}}, {\"$custom\": 9, \"payload\": \"deadbeef\"}]",
  )
  assert_true(r1 is None)
  assert_vt_snap_eq(eng.vt.snapshot(), before)

  // Hit via named object with extra ignored key (strict_keys=false)
  let r2 = eng.explain_json_str(
    "KV", "{\"s\":\"hit\",\"id\":\"9007199254740993\",\"f\":1.5,\"tags\":[\"x\"],\"iv\":{\"$interval\":{\"lo\":1,\"hi\":5}},\"anyv\":\"ok\",\"extra\":\"never_interned\"}",
  )
  assert_true(r2 is Some(_))
  assert_vt_snap_eq(eng.vt.snapshot(), before)

  // Retract miss with brand-new unseen values
  let rem_miss = eng.retract_key_json_str(
    "KV", "[\"unseen_str_2\", -9007199254740999, 9.25, [\"never_seen\"], {\"$interval\": \"empty\"}, {\"$top\": true}]",
  )
  assert_false(rem_miss)
  assert_vt_snap_eq(eng.vt.snapshot(), before)

  // Invalid JSON / strict key failure also performs zero ValTable mutation
  let bad = try {
    ignore(
      eng.explain_json_str(
        "KV",
        "{\"s\":\"unseen_str_3\",\"id\":1,\"f\":1.0,\"tags\":[],\"iv\":{\"$interval\":\"empty\"},\"anyv\":1,\"bogus\":true}",
        strict_keys=true,
      ),
    )
    false
  } catch {
    e => e.kind() == InvalidJson
  }
  assert_true(bad)
  assert_vt_snap_eq(eng.vt.snapshot(), before)
}
