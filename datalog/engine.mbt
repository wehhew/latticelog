// 【文件说明】`Engine` 主体：引擎的状态容器与对外生命周期 API。
// - 持有表结构、值驻留池（ValTable）、各分层运行状态、溯源证据池与资源预算。
// - 事务模型：`run()` 开始时挂上 `aborted` 安全锁，正常收敛才解锁；
//   运行期出错后只允许 `retract*` / `clear_derived()` / `reset()` 等恢复操作，
//   杜绝读到算了一半的结果。

///|
/// Per-stratum runtime evaluation state.
priv struct StratumState {
  mut initialized : Bool
  mut needs_recompute : Bool
  mut last_seen_epoch : Int32
  mut proof_alloc_bound : Int32
  agg_caches : Array[LazyGroupCache]
}

///|
fn new_stratum_state(agg_slot_count : Int32) -> StratumState {
  {
    initialized: false,
    needs_recompute: false,
    last_seen_epoch: 0,
    proof_alloc_bound: 0,
    agg_caches: Array::makei(agg_slot_count, _ => new_lazy_group_cache()),
  }
}

///|
fn StratumState::clone(self : StratumState) -> StratumState {
  {
    initialized: self.initialized,
    needs_recompute: self.needs_recompute,
    last_seen_epoch: self.last_seen_epoch,
    proof_alloc_bound: self.proof_alloc_bound,
    agg_caches: Array::makei(self.agg_caches.length(), i => {
      self.agg_caches[i].clone()
    }),
  }
}

///|
/// Round-barrier staging buffer deduplicating candidate facts per primary key within one round.
/// Uses flat contiguous `data` storage (`stride = total_cols`) for zero per-row heap allocations.
priv struct StagedTable {
  rel_id : Int32
  key_arity : Int32
  total_cols : Int32
  lat_kind : LatticeKind?
  data : Array[ValId]
  mut row_count : Int32
  proofs : Array[Int32]
  mut slots : FixedArray[Int32]
  mut mask : Int32
}

///|
fn new_staged_table_raw(
  rel_id : Int32,
  key_arity : Int32,
  total_cols : Int32,
  lat_kind : LatticeKind?,
) -> StagedTable {
  {
    rel_id,
    key_arity,
    total_cols,
    lat_kind,
    data: [],
    row_count: 0,
    proofs: [],
    slots: [],
    mask: -1,
  }
}

///|
fn new_staged_table(tbl : Table) -> StagedTable {
  new_staged_table_raw(tbl.id, tbl.key_arity, tbl.cols.length(), tbl.lat_kind)
}

///|
fn StagedTable::clear(self : StagedTable) -> Unit {
  self.data.clear()
  self.row_count = 0
  self.proofs.clear()
  self.slots = []
  self.mask = -1
}

///|
fn StagedTable::row_view(self : StagedTable, ri : Int32) -> ArrayView[ValId] {
  let base = ri * self.total_cols
  self.data[base:base + self.total_cols]
}

///|
fn StagedTable::get_val(self : StagedTable, ri : Int32, col : Int32) -> ValId {
  self.data.unsafe_get(ri * self.total_cols + col)
}

///|
fn StagedTable::set_val(
  self : StagedTable,
  ri : Int32,
  col : Int32,
  v : ValId,
) -> Unit {
  self.data.unsafe_set(ri * self.total_cols + col, v)
}

///|
fn StagedTable::hash_staged_key(self : StagedTable, ri : Int32) -> UInt32 {
  let base = ri * self.total_cols
  let mut h = HASH_SEED
  for c = 0; c < self.key_arity; c = c + 1 {
    h = mix_u32(h, self.data.unsafe_get(base + c).0)
  }
  finalize_hash(h)
}

///|
fn StagedTable::rebuild_slots(self : StagedTable, cap : Int32) -> Unit {
  let mask = cap - 1
  let slots = FixedArray::make(cap, -1)
  for i = 0; i < self.row_count; i = i + 1 {
    let h = self.hash_staged_key(i)
    let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots.unsafe_get(pos) != -1 {
      pos = (pos + 1) & mask
    }
    slots.unsafe_set(pos, i)
  }
  self.slots = slots
  self.mask = mask
}

///|
fn StagedTable::find_key(self : StagedTable, row : FixedArray[ValId]) -> Int32 {
  if self.row_count == 0 {
    return -1
  }
  if self.key_arity == 0 {
    return 0
  }
  let h = hash_valids_fixed(row, self.key_arity)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let idx = self.slots.unsafe_get(pos)
    if idx == -1 {
      return -1
    }
    let base = idx * self.total_cols
    let mut eq = true
    for c = 0; c < self.key_arity; c = c + 1 {
      if self.data.unsafe_get(base + c) != row.unsafe_get(c) {
        eq = false
        break
      }
    }
    if eq {
      return idx
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
fn StagedTable::check_can_insert(
  self : StagedTable,
  max_index_entries : Int32,
) -> Unit raise DatalogError {
  if self.key_arity == 0 || self.slots.length() == 0 {
    return
  }
  let next_len = self.row_count + 1
  let cap = self.slots.length()
  if next_len >= cap - (cap >> 2) && cap >= MAX_SLOT_CAP {
    raise DatalogError::resource_limit("max_index_entries", max_index_entries)
  }
}

///|
fn StagedTable::insert_new(
  self : StagedTable,
  row : FixedArray[ValId],
  proof_id : Int32,
  has_proofs : Bool,
  max_index_entries : Int32,
) -> Unit raise DatalogError {
  self.check_can_insert(max_index_entries)
  let idx = self.row_count
  for c = 0; c < self.total_cols; c = c + 1 {
    self.data.push(row.unsafe_get(c))
  }
  self.row_count = idx + 1
  if has_proofs {
    self.proofs.push(proof_id)
  }
  if self.key_arity == 0 {
    return
  }
  let next_len = idx + 1
  if self.slots.length() == 0 {
    self.rebuild_slots(16)
    return
  }
  let cap = self.slots.length()
  if next_len >= cap - (cap >> 2) {
    self.rebuild_slots(cap * 2)
    return
  }
  let h = hash_valids_fixed(row, self.key_arity)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while self.slots.unsafe_get(pos) != -1 {
    pos = (pos + 1) & mask
  }
  self.slots.unsafe_set(pos, idx)
}

///|
fn StagedTable::find_key_vals(
  self : StagedTable,
  row : ArrayView[ValId],
) -> Int32 {
  if self.row_count == 0 {
    return -1
  }
  if self.key_arity == 0 {
    return 0
  }
  let h = hash_valids(row, self.key_arity)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let idx = self.slots.unsafe_get(pos)
    if idx == -1 {
      return -1
    }
    let base = idx * self.total_cols
    let mut eq = true
    for c = 0; c < self.key_arity; c = c + 1 {
      if self.data.unsafe_get(base + c) != row[c] {
        eq = false
        break
      }
    }
    if eq {
      return idx
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
fn StagedTable::insert_new_vals(
  self : StagedTable,
  row : ArrayView[ValId],
  max_index_entries : Int32,
) -> Unit raise DatalogError {
  self.check_can_insert(max_index_entries)
  let idx = self.row_count
  for c = 0; c < self.total_cols; c = c + 1 {
    self.data.push(row[c])
  }
  self.row_count = idx + 1
  if self.key_arity == 0 {
    return
  }
  let next_len = idx + 1
  if self.slots.length() == 0 {
    self.rebuild_slots(16)
    return
  }
  let cap = self.slots.length()
  if next_len >= cap - (cap >> 2) {
    self.rebuild_slots(cap * 2)
    return
  }
  let h = hash_valids(row, self.key_arity)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while self.slots.unsafe_get(pos) != -1 {
    pos = (pos + 1) & mask
  }
  self.slots.unsafe_set(pos, idx)
}

///|
/// Per-round execution context passed through `exec_ops` and `emit_head` (`Cut 5` seam).
priv struct EvalCtx {
  windows : BranchWindows
  rule : CompiledRule
  agg_caches : Array[LazyGroupCache]
  staged_by_rel : Array[StagedTable?]
  staged_list : Array[StagedTable]
  matched_tids : FixedArray[Int32]
  agg_counts : FixedArray[Int32]
  row_buf : FixedArray[ValId]
  enable_provenance : Bool
  isolated_rhs : Bool
  dedup_sets : Array[DedupSet]
  mut dedup_base : Int32
  mut staged_novel : Int32
}

///|
/// Production Lattice Datalog execution engine supporting stratified negation,
/// Soufflé-style aggregates, monotone lattice recursion, delayed widening,
/// incremental `add_fact` / `retract`, why-provenance, JSON bridge, and Wasm32 budgets.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program(
///     (
///       #|rel Link(u: Str, v: Str, w: Int).
///       #|lat Dist(u: Str, v: Str; cost: Min<Int>).
///       #|Link("a", "b", 4). Link("b", "c", 5). Link("a", "c", 20).
///       #|Dist(u, v; w) :- Link(u, v, w).
///       #|Dist(u, z; d + w) :- Dist(u, v; d), Link(v, z, w).
///     ),
///   )
///   ignore(eng.run())
///   let rows = eng.query("Dist")
///   assert_true(rows.contains([Str("a"), Str("c"), Int(9L)]))
/// }
/// ```
struct Engine {
  config : EngineConfig
  mut vt : ValTable
  mut idx_budget : IndexBudget
  custom_lattices : CustomLatticeRegistry
  custom_fns : CustomFnRegistry
  mut schemas : Array[RelSchema]
  mut name_to_id : Map[String, Int32]
  mut rules : Array[RuleStmt]
  mut rule_sources : Array[String]
  mut compiled : CompiledProgram?
  mut tables : Array[Table]
  mut strata : Array[StratumState]
  mut stratum_has_widen : Array[Bool]
  mut global_epoch : Int32
  mut total_facts : Int32
  proofs : ProofArena
  mut next_json_node_id : Int64
  mut aborted : Bool
  mut pre_run_snap : ValTableSnapshot
  mut last_iterations : Int32
  mut last_widening : Int32
  mut last_narrowing : Int32
  mut last_strata_evaluated : Int32
  mut join_budget : JoinBudget
}

///|
/// Creates a fresh empty `Engine` with the given optional `EngineConfig`.
pub fn Engine::new(config~ : EngineConfig = EngineConfig::default()) -> Engine {
  let vt = new_val_table(
    max_arena_cells=config.max_arena_cells,
    max_string_bytes=config.max_string_bytes,
  )
  let snap = vt.snapshot()
  {
    config,
    vt,
    idx_budget: new_index_budget(config.max_index_entries),
    custom_lattices: CustomLatticeRegistry::new(),
    custom_fns: CustomFnRegistry::new(),
    schemas: [],
    name_to_id: Map([]),
    rules: [],
    rule_sources: [],
    compiled: None,
    tables: [],
    strata: [],
    stratum_has_widen: [],
    global_epoch: 0,
    total_facts: 0,
    proofs: new_proof_arena(config.max_proof_nodes),
    next_json_node_id: 0L,
    aborted: false,
    pre_run_snap: snap,
    last_iterations: 0,
    last_widening: 0,
    last_narrowing: 0,
    last_strata_evaluated: 0,
    join_budget: new_join_budget(config.max_join_steps),
  }
}

///|
fn Engine::ensure_not_aborted(self : Engine) -> Unit raise DatalogError {
  if self.aborted {
    raise DatalogError::engine_aborted()
  }
}

///|
fn Engine::ensure_provenance_enabled(self : Engine) -> Unit raise DatalogError {
  if !self.config.enable_provenance {
    raise DatalogError::make(
      ProvenanceDisabled,
      "provenance tracking is disabled on this engine",
      hint="Construct the engine with `EngineConfig::new(enable_provenance=true)` to enable `explain()`.",
    )
  }
}

///|
/// Creates an isolated deep-copied branch of this `Engine` for What-If simulations.
///
/// Deep-copies all mutable storage (`ValTable`, `IndexBudget`, every `Table` and
/// every columnar `FixedArray` page, `EdbStore`, `FlatHashIndex`, `StratumState`,
/// `ProofArena`, custom registries, schemas, and rule lists) so subsequent mutations
/// on the child never affect the parent. Raises `EngineAborted` (`E018`) if `self`
/// is currently aborted.
///
/// ```mbt check
/// test {
///   let base = @latticelog.Engine::new()
///   base.load_program(
///     (
///       #|rel Edge(u: Str, v: Str).
///       #|rel Reach(u: Str, v: Str).
///       #|Edge("a", "b"). Edge("b", "c").
///       #|Reach(u, v) :- Edge(u, v).
///       #|Reach(u, w) :- Reach(u, v), Edge(v, w).
///     ),
///   )
///   ignore(base.run())
///   let what_if = base.fork()
///   ignore(what_if.retract("Edge", [Str("b"), Str("c")]))
///   ignore(what_if.run())
///   assert_eq(what_if.query("Reach").length(), 1)
///   assert_eq(base.query("Reach").length(), 3)
/// }
/// ```
pub fn Engine::fork(self : Engine) -> Engine raise DatalogError {
  self.ensure_not_aborted()
  let vt = self.vt.clone()
  let pre_run_snap = vt.snapshot()
  let custom_lattices = self.custom_lattices.clone()
  let custom_fns = self.custom_fns.clone()
  let schemas = Array::makei(self.schemas.length(), i => {
    let s = self.schemas[i]
    { name: s.name, id: s.id, key_cols: s.key_cols.copy(), lattice: s.lattice, }
  })
  let name_to_id : Map[String, Int32] = Map([])
  self.name_to_id.each((k, v) => name_to_id[k] = v)
  {
    config: self.config,
    vt,
    idx_budget: self.idx_budget.clone(),
    custom_lattices,
    custom_fns,
    schemas,
    name_to_id,
    rules: self.rules.copy(),
    rule_sources: self.rule_sources.copy(),
    compiled: self.compiled,
    tables: Array::makei(self.tables.length(), i => self.tables[i].clone()),
    strata: Array::makei(self.strata.length(), i => self.strata[i].clone()),
    stratum_has_widen: self.stratum_has_widen.copy(),
    global_epoch: self.global_epoch,
    total_facts: self.total_facts,
    proofs: self.proofs.clone(),
    next_json_node_id: self.next_json_node_id,
    aborted: false,
    pre_run_snap,
    last_iterations: self.last_iterations,
    last_widening: self.last_widening,
    last_narrowing: self.last_narrowing,
    last_strata_evaluated: self.last_strata_evaluated,
    join_budget: {
      steps: self.join_budget.steps,
      limit: self.config.max_join_steps,
      eff_limit: self.join_budget.eff_limit,
    },
  }
}

///|
fn Engine::resolve_rel_id(
  self : Engine,
  rel : String,
  context~ : String = "",
) -> Int32 raise DatalogError {
  match self.name_to_id.get(rel) {
    Some(id) => id
    None => {
      let names = Array::makei(self.schemas.length(), i => self.schemas[i].name)
      let hint = match suggest_closest(rel, names) {
        Some(sug) => Some("did you mean `\{sug}`?")
        None => None
      }
      let msg = if context.length() > 0 {
        "unknown relation `\{rel}` \{context}"
      } else {
        "unknown relation `\{rel}`"
      }
      raise DatalogError::make(UnknownRelation, msg, hint?)
    }
  }
}

///|
const MAX_EPOCH : Int32 = 2_147_483_647

///|
fn Engine::next_epoch(self : Engine) -> Int32 raise DatalogError {
  if self.global_epoch >= MAX_EPOCH {
    raise DatalogError::resource_limit("max_epoch", MAX_EPOCH)
  }
  self.global_epoch = self.global_epoch + 1
  self.global_epoch
}

///|
/// Quiescent rank-compression of all live positive epochs onto `1 ..= K`,
/// preserving `0 -> 0` and strict `<`/`<=`/`==` order across `global_epoch`,
/// `StratumState.last_seen_epoch`, `Table.{epochs,max_epoch,delta_epoch,delta_tids}`,
/// and `ProofNode` epochs (`EdbFact.epoch` / `NegatedAbsence.epoch`).
fn Engine::renormalize_epochs(self : Engine) -> Unit {
  let eps : Array[Int32] = []
  if self.global_epoch > 0 {
    eps.push(self.global_epoch)
  }
  for st in self.strata {
    if st.last_seen_epoch > 0 {
      eps.push(st.last_seen_epoch)
    }
  }
  for tbl in self.tables {
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let e = tbl.epochs.get(tid)
      if e > 0 {
        eps.push(e)
      }
    }
  }
  for node in self.proofs.nodes {
    match node {
      EdbFact(epoch~, ..) | NegatedAbsence(epoch~, ..) =>
        if epoch > 0 {
          eps.push(epoch)
        }
      _ => ()
    }
  }
  eps.sort_by((a, b) => a.compare(b))
  let mut uniq_len = 0
  for i = 0; i < eps.length(); i = i + 1 {
    let v = eps[i]
    if uniq_len == 0 || v != eps[uniq_len - 1] {
      eps[uniq_len] = v
      uniq_len += 1
    }
  }
  while eps.length() > uniq_len {
    ignore(eps.pop())
  }
  let map_ep = fn(e : Int32) -> Int32 {
    if e <= 0 {
      return 0
    }
    let mut lo = 0
    let mut hi = eps.length() - 1
    while lo <= hi {
      let mid = lo + ((hi - lo) >> 1)
      let v = eps[mid]
      if v == e {
        return mid + 1
      } else if v < e {
        lo = mid + 1
      } else {
        hi = mid - 1
      }
    }
    0
  }
  self.global_epoch = map_ep(self.global_epoch)
  for st in self.strata {
    st.last_seen_epoch = map_ep(st.last_seen_epoch)
  }
  for tbl in self.tables {
    let mut mx = 0
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let ne = map_ep(tbl.epochs.get(tid))
      tbl.epochs.set(tid, ne)
      if ne > mx {
        mx = ne
      }
    }
    tbl.max_epoch = mx
    tbl.delta_tids.clear()
    tbl.delta_epoch = -1
  }
  for i = 0; i < self.proofs.nodes.length(); i = i + 1 {
    self.proofs.nodes[i] = remap_proof_node_epochs(self.proofs.nodes[i], map_ep)
  }
}

///|
/// Guarantees at least `need` epochs of headroom before an infallible commit,
/// compacting live epochs at quiescent boundaries before raising `E017`.
fn Engine::ensure_epoch_headroom(
  self : Engine,
  need : Int32,
) -> Unit raise DatalogError {
  if need <= 0 {
    return
  }
  if self.global_epoch <= MAX_EPOCH - need {
    return
  }
  self.renormalize_epochs()
  if self.global_epoch > MAX_EPOCH - need {
    raise DatalogError::resource_limit("max_epoch", MAX_EPOCH)
  }
}

///|
/// Reclaims unreferenced strings, `BigInt`s, `Float`s, `SetUnion` sets,
/// `Interval`s, and `Custom(Bytes)` blobs from `ValTable` while preserving all
/// live tables, `EdbStore` facts, compiled constants, and why-provenance DAGs.
///
/// - Raises `EngineAborted` (`E018`) if `self.is_aborted()` is true.
/// - Fork-safe: deep-clones `CompiledProgram` and `ProofNode` payloads before
///   remapping so sibling `Engine::fork()` instances suffer zero aliasing.
/// - Escaped `RowView` safe: swaps in a fresh `ValTable` instead of mutating
///   the old pools in place.
pub fn Engine::compact_values(self : Engine) -> Unit raise DatalogError {
  self.ensure_not_aborted()
  // Pre-compact ProofArena BEFORE marking ValId roots so dead proofs cannot pin garbage
  if self.config.enable_provenance {
    self.compact_proofs(None)
  }
  let old_vt = self.vt
  let n_str = old_vt.strings.length()
  let n_i64 = old_vt.int64s.length()
  let n_f64 = old_vt.floats.length()
  let n_set = old_vt.set_offsets.length() - 1
  let n_iv = old_vt.iv_flags.length()
  let n_ext = old_vt.exts.length()

  let live_str = FixedArray::make(n_str, false)
  let live_i64 = FixedArray::make(n_i64, false)
  let live_f64 = FixedArray::make(n_f64, false)
  let live_set = FixedArray::make(n_set, false)
  let live_iv = FixedArray::make(n_iv, false)
  let live_ext = FixedArray::make(n_ext, false)
  if n_set > 0 {
    live_set.unsafe_set(0, true) // pinned slot 0: val_empty_set
  }
  if n_iv > 0 {
    live_iv.unsafe_set(0, true) // pinned slot 0: val_interval_top
  }

  let set_work : Array[Int32] = []
  let mark_one = fn(v : ValId) -> Unit {
    let t = v.tag()
    if t == TAG_INLINE_INT || t == TAG_SPECIAL {
      return
    }
    let idx = v.payload()
    if t == TAG_STR {
      live_str.unsafe_set(idx, true)
    } else if t == TAG_BIG_INT {
      live_i64.unsafe_set(idx, true)
    } else if t == TAG_FLOAT {
      live_f64.unsafe_set(idx, true)
    } else if t == TAG_SET {
      if idx > 0 && !live_set.unsafe_get(idx) {
        live_set.unsafe_set(idx, true)
        set_work.push(idx)
      }
    } else if t == TAG_INTERVAL {
      if idx > 0 {
        live_iv.unsafe_set(idx, true)
      }
    } else if t == TAG_EXT {
      live_ext.unsafe_set(idx, true)
    }
  }

  // Mark exhaustive ValId roots: CompiledProgram, Tables, EdbStores, ProofArena
  if self.compiled is Some(cp) {
    cp.for_each_const(mark_one)
  }
  for tbl in self.tables {
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      let col = tbl.cols.unsafe_get(c)
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        mark_one(col.get(tid))
      }
    }
    if tbl.edb is Some(edb) {
      for row in edb.entries {
        for c = 0; c < edb.row_width; c = c + 1 {
          mark_one(row.unsafe_get(c))
        }
      }
    }
  }
  for node in self.proofs.nodes {
    for_each_proof_valids(node, mark_one)
  }

  // Iteratively mark transitive elements of nested TAG_SETs
  while set_work.length() > 0 {
    let sid = set_work.pop().unwrap()
    let start = old_vt.set_offsets[sid]
    let end = old_vt.set_offsets[sid + 1]
    for i = start; i < end; i = i + 1 {
      mark_one(old_vt.set_elems[i])
    }
  }

  // Build fresh ValTable carrying ext_arena_cells accurately
  let new_vt = new_val_table(
    max_arena_cells=old_vt.max_arena_cells,
    max_string_bytes=old_vt.max_string_bytes,
  )
  new_vt.ext_arena_cells = old_vt.ext_arena_cells

  let map_str = FixedArray::make(n_str, val_bottom)
  let map_i64 = FixedArray::make(n_i64, val_bottom)
  let map_f64 = FixedArray::make(n_f64, val_bottom)
  let map_set = FixedArray::make(n_set, val_bottom)
  let map_iv = FixedArray::make(n_iv, val_bottom)
  let map_ext = FixedArray::make(n_ext, val_bottom)
  if n_set > 0 {
    map_set.unsafe_set(0, val_empty_set)
  }
  if n_iv > 0 {
    map_iv.unsafe_set(0, val_interval_top)
  }

  for i = 0; i < n_str; i = i + 1 {
    if live_str.unsafe_get(i) {
      map_str.unsafe_set(i, new_vt.intern_str(old_vt.strings[i]))
    }
  }
  for i = 0; i < n_i64; i = i + 1 {
    if live_i64.unsafe_get(i) {
      map_i64.unsafe_set(i, new_vt.intern_int(old_vt.int64s[i]))
    }
  }
  for i = 0; i < n_f64; i = i + 1 {
    if live_f64.unsafe_get(i) {
      map_f64.unsafe_set(i, new_vt.intern_float(old_vt.floats[i]))
    }
  }
  for i = 1; i < n_iv; i = i + 1 {
    if live_iv.unsafe_get(i) {
      map_iv.unsafe_set(
        i,
        new_vt.intern_interval_raw(
          old_vt.iv_flags[i],
          old_vt.iv_lo[i],
          old_vt.iv_hi[i],
        ),
      )
    }
  }
  for i = 0; i < n_ext; i = i + 1 {
    if live_ext.unsafe_get(i) {
      let e = old_vt.exts[i]
      map_ext.unsafe_set(i, new_vt.intern_custom(e.tag, e.payload))
    }
  }

  let remap_vid = fn(v : ValId) -> ValId {
    let t = v.tag()
    if t == TAG_INLINE_INT || t == TAG_SPECIAL {
      v
    } else if t == TAG_STR {
      map_str.unsafe_get(v.payload())
    } else if t == TAG_BIG_INT {
      map_i64.unsafe_get(v.payload())
    } else if t == TAG_FLOAT {
      map_f64.unsafe_get(v.payload())
    } else if t == TAG_SET {
      map_set.unsafe_get(v.payload())
    } else if t == TAG_INTERVAL {
      map_iv.unsafe_get(v.payload())
    } else {
      map_ext.unsafe_get(v.payload())
    }
  }

  // Bottom-up TAG_SET re-interning by depth (1..MAX_SET_DEPTH) via `new_vt.intern_set`,
  // preserving strictly ascending unsigned `ValId.0` (`UInt32`) order and CSR metadata
  let by_depth : Array[Array[Int32]] = Array::makei(MAX_SET_DEPTH + 1, _ => [])
  for sid = 1; sid < n_set; sid = sid + 1 {
    if live_set.unsafe_get(sid) {
      let d = old_vt.set_depths[sid]
      by_depth[d].push(sid)
    }
  }
  let elem_buf : Array[ValId] = []
  for d = 1; d <= MAX_SET_DEPTH; d = d + 1 {
    for sid in by_depth[d] {
      elem_buf.clear()
      let start = old_vt.set_offsets[sid]
      let end = old_vt.set_offsets[sid + 1]
      for i = start; i < end; i = i + 1 {
        elem_buf.push(remap_vid(old_vt.set_elems[i]))
      }
      map_set.unsafe_set(sid, new_vt.intern_set(elem_buf))
    }
  }

  // Construct deep-cloned remapped CompiledProgram & ProofNodes BEFORE atomic swap
  let new_compiled : CompiledProgram? = match self.compiled {
    Some(cp) => Some(cp.remap_valids(remap_vid))
    None => None
  }
  let new_proofs : Array[ProofNode] = Array::makei(self.proofs.nodes.length(), i => {
    remap_proof_node_valids(self.proofs.nodes[i], remap_vid)
  })

  // Atomic infallible commit (old_vt stays intact for any escaped RowView)
  self.vt = new_vt
  self.pre_run_snap = new_vt.snapshot()
  self.compiled = new_compiled
  for i = 0; i < new_proofs.length(); i = i + 1 {
    self.proofs.nodes[i] = new_proofs[i]
  }
  for st in self.strata {
    for c in st.agg_caches {
      c.clear()
    }
  }
  for tbl in self.tables {
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      let col = tbl.cols.unsafe_get(c)
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        col.set(tid, remap_vid(col.get(tid)))
      }
    }
    tbl.rehash_pk_slots_in_place()
    tbl.zone_invalidate_all()
    for idx in tbl.indexes {
      idx.clear_release(self.idx_budget)
    }
    tbl.val_version += 1
    if tbl.edb is Some(edb) {
      for row in edb.entries {
        for c = 0; c < edb.row_width; c = c + 1 {
          row.unsafe_set(c, remap_vid(row.unsafe_get(c)))
        }
      }
      edb.fit_slots()
    }
  }
}

///|
/// Releases a table's rows/pages/indexes, accounts for invalidated proof roots,
/// and returns the count of cleared rows that owned proofs.
fn Engine::clear_table_release(self : Engine, rid : Int32) -> Int32 {
  let tbl = self.tables[rid]
  let old_len = tbl.clear_release(self.vt, self.idx_budget)
  self.total_facts -= old_len
  if tbl.has_proofs && old_len > 0 {
    self.proofs.bump_dead_hint(old_len)
    old_len
  } else {
    0
  }
}

///|
fn Engine::credit_stratum_proofs(
  self : Engine,
  s : Int32,
  alloc_before : Int64,
) -> Unit {
  if self.config.enable_provenance {
    let delta = self.proofs.total_allocated - alloc_before
    if delta > 0L {
      self.strata[s].proof_alloc_bound = if delta >= 2_147_483_647L {
        2_147_483_647
      } else {
        sat_add_i32(self.strata[s].proof_alloc_bound, delta.to_int())
      }
    }
  }
}

///|
fn Engine::compact_proofs(
  self : Engine,
  extra_staged : Array[StagedTable]?,
) -> Unit {
  if !self.config.enable_provenance {
    return
  }
  compact_proof_arena(self.proofs, self.tables, extra_staged)
}

///|
/// Reserve-before-read guard: guarantees at least `need` slots exist in `self.proofs`
/// BEFORE callers read any `Table.proofs` / `StagedTable.proofs` IDs, compacting
/// on demand so subsequent `alloc_unchecked` calls never dangle local `ProofNodeId`s.
fn Engine::ensure_proof_capacity(
  self : Engine,
  need : Int32,
  extra_staged : Array[StagedTable]?,
) -> Unit raise DatalogError {
  if !self.config.enable_provenance || need <= 0 {
    return
  }
  if self.proofs.has_room(need) {
    return
  }
  self.compact_proofs(extra_staged)
  if !self.proofs.has_room(need) {
    raise DatalogError::resource_limit(
      "max_proof_nodes",
      self.config.max_proof_nodes,
    )
  }
}

///|
fn snap_key_slice(row : ArrayView[ValId], klen : Int32) -> FixedArray[ValId] {
  FixedArray::makei(klen, i => row[i])
}

///|
let empty_proof_ids : FixedArray[Int32] = []

///|
let empty_agg_proofs : FixedArray[AggProofSummary] = []

///|
fn snap_key_fixed(row : FixedArray[ValId], klen : Int32) -> FixedArray[ValId] {
  let out = FixedArray::make(klen, val_bottom)
  for i = 0; i < klen; i = i + 1 {
    out.unsafe_set(i, row.unsafe_get(i))
  }
  out
}

///|
fn Engine::alloc_edb_proof_unchecked(
  self : Engine,
  rid : Int32,
  row : ArrayView[ValId],
  klen : Int32,
  is_lat : Bool,
  ep : Int32,
) -> Int32 {
  let key = snap_key_slice(row, klen)
  let val : ValId? = if is_lat { Some(row[klen]) } else { None }
  self.proofs.alloc_unchecked(EdbFact(rel_id=rid, key~, val~, epoch=ep))
}

///|
/// Allocates a `LatticeJoin` proof node (or replaces `prev_id` directly with
/// `contrib_id` when `merged == cand`, bumping `dead_hint`).
/// Caller MUST have reserved capacity via `ensure_proof_capacity` beforehand.
fn Engine::alloc_join_proof_unchecked(
  self : Engine,
  rel_id : Int32,
  row : ArrayView[ValId],
  klen : Int32,
  merged : ValId,
  cand : ValId,
  prev_id : Int32,
  contrib_id : Int32,
) -> Int32 {
  if merged == cand {
    self.proofs.bump_dead_hint(1)
    contrib_id
  } else {
    self.proofs.alloc_unchecked(
      LatticeJoin(
        rel_id~,
        key=snap_key_slice(row, klen),
        val=merged,
        prev_id~,
        contrib_id~,
      ),
    )
  }
}

///|
/// Releases an unconsumed staged proof slot and records it as dead for GC.
fn Engine::mark_staged_dead_proof(
  self : Engine,
  st : StagedTable,
  ri : Int32,
) -> Unit {
  st.proofs[ri] = -1
  self.proofs.bump_dead_hint(1)
}

///|
/// Inserts or lattice-joins a live EDB row into `self.tables[rid]` in stratum `s`.
/// When `prechecked == true` (`load_program` Phase 4 / `FactBatchStager::commit`),
/// all budgets and proof slots were pre-validated so no `max_facts` re-check or
/// proof compaction runs here. When `prechecked == false` (`clear_and_reseed_stratum`),
/// checks `max_facts` and obeys reserve-before-read BEFORE reading `tbl.proofs`.
/// Returns `true` iff a novel non-lattice (`rel`) row was inserted.
fn Engine::insert_or_join_live_edb_row(
  self : Engine,
  rid : Int32,
  s : Int32,
  row : ArrayView[ValId],
  ep : Int32,
  prechecked~ : Bool = false,
) -> Bool raise DatalogError {
  let tbl = self.tables[rid]
  let klen = tbl.key_arity
  let alloc_before = self.proofs.total_allocated
  let mut novel_rel = false
  match tbl.lat_kind {
    None =>
      if tbl.pk_lookup_vals(row) < 0 {
        if !prechecked && self.total_facts + 1 > self.config.max_facts {
          raise DatalogError::resource_limit("max_facts", self.config.max_facts)
        }
        let pid = if tbl.has_proofs {
          if !prechecked {
            self.ensure_proof_capacity(1, None)
          }
          self.alloc_edb_proof_unchecked(rid, row, klen, false, ep)
        } else {
          -1
        }
        ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
        self.total_facts += 1
        novel_rel = true
      }
    Some(lk) => {
      let existing_tid = tbl.pk_lookup_vals(row)
      if existing_tid < 0 {
        if !prechecked && self.total_facts + 1 > self.config.max_facts {
          raise DatalogError::resource_limit("max_facts", self.config.max_facts)
        }
        let pid = if tbl.has_proofs {
          if !prechecked {
            self.ensure_proof_capacity(1, None)
          }
          self.alloc_edb_proof_unchecked(rid, row, klen, true, ep)
        } else {
          -1
        }
        ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
        self.total_facts += 1
      } else {
        let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
        let cand = row[klen]
        let merged = lattice_join_vid(
          lk,
          old_v,
          cand,
          self.vt,
          self.custom_lattices,
        )
        if merged != old_v {
          let new_pid = if tbl.has_proofs {
            if !prechecked {
              let need = if merged == cand { 1 } else { 2 }
              self.ensure_proof_capacity(need, None)
            }
            let old_pid = tbl.proofs.get(existing_tid)
            let edb_pid = self.alloc_edb_proof_unchecked(
              rid, row, klen, true, ep,
            )
            self.alloc_join_proof_unchecked(
              rid, row, klen, merged, cand, old_pid, edb_pid,
            )
          } else {
            -1
          }
          tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
        }
      }
    }
  }
  if tbl.edb is Some(_) {
    self.credit_stratum_proofs(s, alloc_before)
  }
  novel_rel
}

///|
/// Allocates `NegatedAbsence` nodes + `RuleDerivation` node via infallible `alloc_unchecked`.
/// Caller MUST have invoked `ensure_proof_capacity(rule.neg_specs.length() + 1 + extra, ...)` first!
fn Engine::alloc_rule_derivation_unchecked(
  self : Engine,
  head_rel_id : Int32,
  row : FixedArray[ValId],
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Int32 {
  let rule = ctx.rule
  let tbl = self.tables[head_rel_id]
  let klen = tbl.key_arity
  let head_key = snap_key_fixed(row, klen)
  let head_val : ValId? = if tbl.lat_kind is Some(_) {
    Some(row.unsafe_get(klen))
  } else {
    None
  }
  let npos = rule.pos_count
  let premises = if npos == 0 {
    empty_proof_ids
  } else {
    let arr = FixedArray::make(npos, -1)
    for i = 0; i < npos; i = i + 1 {
      let ptbl = self.tables[rule.pos_rel_ids.unsafe_get(i)]
      arr.unsafe_set(i, ptbl.proofs.get(ctx.matched_tids.unsafe_get(i)))
    }
    arr
  }
  let nneg = rule.neg_specs.length()
  let negations = if nneg == 0 {
    empty_proof_ids
  } else {
    let narr = FixedArray::make(nneg, -1)
    for i = 0; i < nneg; i = i + 1 {
      let ns = rule.neg_specs.unsafe_get(i)
      let ntbl = self.tables[ns.rel_id]
      let klen_n = ns.key_pat_regs.length()
      let key_pattern = FixedArray::make(klen_n, val_bottom)
      for c = 0; c < klen_n; c = c + 1 {
        let r = ns.key_pat_regs.unsafe_get(c)
        if r >= 0 {
          key_pattern.unsafe_set(c, regs.unsafe_get(r))
        }
      }
      let val_pattern : ValId? = if ns.val_pat_reg >= 0 {
        Some(regs.unsafe_get(ns.val_pat_reg))
      } else {
        None
      }
      let reason : NegReason = if !ns.is_lat || !ns.all_keys_bound {
        AbsentInStratum
      } else {
        let tid = ntbl.pk_lookup_regs(regs, ns.key_pat_regs)
        if tid < 0 {
          BottomValue
        } else {
          let actual = ntbl.cols.unsafe_get(ntbl.key_arity).get(tid)
          let expected = match val_pattern {
            Some(v) => v
            None =>
              abort(
                "internal invariant violated: NegAtom matched lat row without val pattern",
              )
          }
          ValueMismatch(expected~, actual~)
        }
      }
      let neg_ep = self.strata[ns.stratum].last_seen_epoch
      narr.unsafe_set(
        i,
        self.proofs.alloc_unchecked(
          NegatedAbsence(
            rel_id=ns.rel_id,
            key_pattern~,
            val_pattern~,
            stratum=ns.stratum,
            epoch=neg_ep,
            reason~,
          ),
        ),
      )
    }
    narr
  }
  let aggregates = if rule.agg_specs.length() == 0 {
    empty_agg_proofs
  } else {
    FixedArray::makei(rule.agg_specs.length(), i => {
      let aspec = rule.agg_specs.unsafe_get(i)
      let group_key = FixedArray::makei(aspec.group_regs.length(), j => {
        regs.unsafe_get(aspec.group_regs.unsafe_get(j))
      })
      {
        op: aspec.op,
        rel_id: aspec.rel_id,
        group_key,
        matched_count: ctx.agg_counts.unsafe_get(aspec.agg_idx),
        result: regs.unsafe_get(aspec.dst_reg),
      }
    })
  }
  self.proofs.alloc_unchecked(
    RuleDerivation(
      rule_id=rule.rule_id,
      head_rel_id~,
      head_key~,
      head_val~,
      premises~,
      negations~,
      aggregates~,
    ),
  )
}

///|
/// Reuses an uncommitted `StagedTable` slot's `RuleDerivation` in place when a
/// dominating lattice derivation (`merged == cand`) arrives in the same round
/// with no negations/aggregates. Preserves strict `child_id < parent_id` order
/// because all premises belong to committed tables from earlier rounds.
fn Engine::try_overwrite_staged_derivation(
  self : Engine,
  prev_pid : Int32,
  head_rel_id : Int32,
  cand : ValId,
  ctx : EvalCtx,
) -> Bool {
  let rule = ctx.rule
  if prev_pid < 0 || rule.neg_specs.length() > 0 || rule.agg_specs.length() > 0 {
    return false
  }
  match self.proofs.nodes[prev_pid] {
    RuleDerivation(head_key~, premises~, negations~, ..) if negations.length() ==
      0 => {
      let npos = rule.pos_count
      let new_premises = if npos == 0 {
        empty_proof_ids
      } else {
        let arr = if premises.length() == npos {
          premises
        } else {
          FixedArray::make(npos, -1)
        }
        for i = 0; i < npos; i = i + 1 {
          let ptbl = self.tables[rule.pos_rel_ids.unsafe_get(i)]
          arr.unsafe_set(i, ptbl.proofs.get(ctx.matched_tids.unsafe_get(i)))
        }
        arr
      }
      self.proofs.nodes[prev_pid] = RuleDerivation(
        rule_id=rule.rule_id,
        head_rel_id~,
        head_key~,
        head_val=Some(cand),
        premises=new_premises,
        negations=empty_proof_ids,
        aggregates=empty_agg_proofs,
      )
      true
    }
    _ => false
  }
}

///|
fn Engine::lattice_has_widen(self : Engine, lk : LatticeKind?) -> Bool {
  match lk {
    Some(Interval) => true
    Some(Custom(name)) =>
      match self.custom_lattices.get(name) {
        Some(ops) => ops.widen is Some(_)
        None => false
      }
    _ => false
  }
}

///|
fn Engine::lattice_has_narrow(self : Engine, lk : LatticeKind?) -> Bool {
  match lk {
    Some(Interval) => true
    Some(Custom(name)) =>
      match self.custom_lattices.get(name) {
        Some(ops) => ops.narrow is Some(_)
        None => false
      }
    _ => false
  }
}

///|
fn Engine::build_check_env(self : Engine) -> CheckEnv {
  let env = empty_check_env()
  self.custom_lattices.each_name(k => env.add_lattice(k))
  self.custom_fns.each_meta((k, ar, mono) => env.add_fn(k, ar, mono))
  env
}

///|
fn is_builtin_lattice_name(name : String) -> Bool {
  match name {
    "Min" | "Max" | "BoolOr" | "BoolAnd" | "SetUnion" | "Flat" | "Interval" =>
      true
    _ => false
  }
}

///|
/// Registers a custom lattice under `name` before loading programs that reference it.
///
/// The engine automatically lifts `VAL_BOTTOM` (absent keys), so `join` and optional
/// `leq`/`widen` callbacks only receive concrete non-bottom `Value` arguments.
/// Populate custom lattice facts via `add_fact` or a registered constructor via `register_fn`.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.register_lattice(
///     "BitOr",
///     @latticelog.LatticeOps::new(join=(a, b) => {
///       match (a, b) {
///         (Int(x), Int(y)) => Int(x | y)
///         _ => raise @latticelog.DatalogError::type_mismatch("expected Int")
///       }
///     }),
///   )
///   eng.load_program("lat Flags(k: Str; mask: BitOr).")
///   ignore(eng.add_fact("Flags", [Str("a"), Int(1L)]))
///   ignore(eng.add_fact("Flags", [Str("a"), Int(4L)]))
///   ignore(eng.run())
///   assert_eq(eng.query("Flags"), [[Str("a"), Int(5L)]])
/// }
/// ```
pub fn Engine::register_lattice(
  self : Engine,
  name : String,
  ops : LatticeOps,
) -> Unit raise DatalogError {
  self.ensure_not_aborted()
  if name.length() == 0 {
    raise DatalogError::type_mismatch("custom lattice name must not be empty")
  }
  if is_builtin_lattice_name(name) || self.custom_lattices.contains(name) {
    raise DatalogError::make(
      DuplicateDeclaration,
      "lattice `\{name}` is already registered or built-in",
    )
  }
  self.custom_lattices.set(name, ops)
}

///|
/// Registers a custom scalar/predicate function callable inside Datalog expressions.
pub fn Engine::register_fn(
  self : Engine,
  name : String,
  arity : Int32,
  is_monotone~ : Bool = false,
  f : (ArrayView[Value]) -> Value raise DatalogError,
) -> Unit raise DatalogError {
  self.ensure_not_aborted()
  if name.length() == 0 {
    raise DatalogError::type_mismatch("custom function name must not be empty")
  }
  if arity < 0 {
    raise DatalogError::type_mismatch(
      "function `\{name}` arity must be non-negative",
    )
  }
  if lookup_builtin_arity(name) is Some(_) ||
    self.custom_fns.contains(name) ||
    self.name_to_id.contains(name) {
    raise DatalogError::make(
      DuplicateDeclaration,
      "function `\{name}` conflicts with an existing function or relation",
    )
  }
  self.custom_fns.set(name, arity, is_monotone, f)
}

///|
/// Returns `true` iff the engine is currently locked after a runtime error.
pub fn Engine::is_aborted(self : Engine) -> Bool {
  self.aborted
}

///|
/// Returns live engine telemetry and resource usage statistics.
pub fn Engine::stats(self : Engine) -> RunStats {
  {
    iterations: self.last_iterations,
    total_facts: self.total_facts,
    widening_applied: self.last_widening,
    narrowing_applied: self.last_narrowing,
    strata_evaluated: self.last_strata_evaluated,
    index_entries: self.idx_budget.used_entries,
    arena_cells: self.vt.total_arena_cells(),
    string_bytes: self.vt.string_bytes,
    proof_nodes: self.proofs.len(),
    join_steps: self.join_budget.steps,
  }
}

///|
/// Returns the static stratification and deduplicated secondary index plan.
pub fn Engine::explain_plan(self : Engine) -> PlanSummary {
  match self.compiled {
    Some(cp) =>
      build_plan_summary(
        cp.checked,
        cp.index_reg.format_summary(cp.checked.schemas),
      )
    None =>
      { relations: [], strata: [], rule_count: 0, fact_count: 0, indexes: [], }
  }
}

///|
fn Engine::mark_recompute_closure(self : Engine, start : Int32) -> Unit {
  match self.compiled {
    None => ()
    Some(cp) => {
      let starts = cp.checked.stratum_edge_starts
      let edge_tos = cp.checked.stratum_edge_tos
      let queue : Array[Int32] = [start]
      let mut head = 0
      while head < queue.length() {
        let s = queue[head]
        head += 1
        if self.strata[s].needs_recompute {
          continue
        }
        self.strata[s].needs_recompute = true
        let lo = starts[s]
        let hi = starts[s + 1]
        for i = lo; i < hi; i = i + 1 {
          let dst = edge_tos[i]
          if !self.strata[dst].needs_recompute {
            queue.push(dst)
          }
        }
      }
    }
  }
}

///|
fn Engine::propagate_dirty_from_add(self : Engine, start : Int32) -> Unit {
  match self.compiled {
    None => ()
    Some(cp) => {
      if self.stratum_has_widen[start] {
        self.mark_recompute_closure(start)
        return
      }
      let starts = cp.checked.stratum_edge_starts
      let edge_tos = cp.checked.stratum_edge_tos
      let edge_strict = cp.checked.stratum_edge_strict
      let n = self.strata.length()
      let visited = Array::make(n, false)
      visited[start] = true
      let queue : Array[Int32] = [start]
      let mut head = 0
      while head < queue.length() {
        let u = queue[head]
        head += 1
        let lo = starts[u]
        let hi = starts[u + 1]
        for i = lo; i < hi; i = i + 1 {
          let v = edge_tos[i]
          if edge_strict[i] || self.stratum_has_widen[v] {
            self.mark_recompute_closure(v)
          } else if !visited[v] {
            visited[v] = true
            queue.push(v)
          }
        }
      }
    }
  }
}

///|
fn Engine::lookup_values_readonly(
  self : Engine,
  values : ArrayView[Value],
) -> Array[ValId]? raise DatalogError {
  // Lookup ALL values before short-circuiting so `NaN`/`±Inf` ALWAYS raises `FloatNonFinite`
  let ids : Array[ValId] = Array(capacity=values.length())
  let mut all_found = true
  for i = 0; i < values.length(); i = i + 1 {
    match self.vt.lookup_value(values[i]) {
      Some(vid) => ids.push(vid)
      None => all_found = false
    }
  }
  if all_found {
    Some(ids)
  } else {
    None
  }
}

///|
/// Clears all derived state, lattice live tables, and ALL secondary `FlatHashIndex`es
/// while keeping EDB facts, pure-EDB `EdbFact` proofs, and compiled rules intact,
/// unlocking `aborted` if set.
///
/// Infallible (`-> Unit`): re-seeding is deferred to the next `run()`.
pub fn Engine::clear_derived(self : Engine) -> Unit {
  for rid = 0; rid < self.tables.length(); rid = rid + 1 {
    let tbl = self.tables[rid]
    if tbl.is_pure_edb && tbl.lat_kind is None {
      for idx in tbl.indexes {
        idx.clear_release(self.idx_budget)
      }
      tbl.delta_tids.clear()
      tbl.delta_epoch = -1
    } else {
      ignore(self.clear_table_release(rid))
    }
  }
  for st in self.strata {
    st.needs_recompute = true
    st.initialized = false
    st.last_seen_epoch = 0
    st.proof_alloc_bound = 0
    for c in st.agg_caches {
      c.clear()
    }
  }
  // Compact ProofArena BEFORE rolling back ValTable so only pre-run pure-EDB proofs survive
  if self.config.enable_provenance {
    self.compact_proofs(None)
  }
  if self.aborted {
    self.vt.rollback_to(self.pre_run_snap)
    self.aborted = false
  }
  self.last_iterations = 0
  self.last_widening = 0
  self.last_narrowing = 0
  self.last_strata_evaluated = 0
  self.join_budget = new_join_budget(self.config.max_join_steps)
}

///|
/// Completely resets schemas, rules, tables, proof arena, and allocates a fresh `ValTable`.
///
/// Preserves `EngineConfig` and registered custom lattices/functions; any previously
/// escaped `RowView` instances retain their old `ValTable` reference safely.
pub fn Engine::reset(self : Engine) -> Unit {
  let vt = new_val_table(
    max_arena_cells=self.config.max_arena_cells,
    max_string_bytes=self.config.max_string_bytes,
  )
  self.vt = vt
  self.pre_run_snap = vt.snapshot()
  self.idx_budget = new_index_budget(self.config.max_index_entries)
  self.schemas = []
  self.name_to_id = Map([])
  self.rules = []
  self.rule_sources = []
  self.compiled = None
  self.tables = []
  self.strata = []
  self.stratum_has_widen = []
  self.global_epoch = 0
  self.total_facts = 0
  self.proofs.clear()
  self.next_json_node_id = 0L
  self.aborted = false
  self.last_iterations = 0
  self.last_widening = 0
  self.last_narrowing = 0
  self.last_strata_evaluated = 0
  self.join_budget = new_join_budget(self.config.max_join_steps)
}

///|
fn Engine::sorted_tids(self : Engine, tbl : Table) -> Array[Int32] {
  let tids = Array::makei(tbl.len, i => i)
  if tbl.len > 1 && tbl.key_arity > 0 {
    let memo = SetSortMemo::new()
    tids.sort_by((a, b) => tbl.compare_keys(self.vt, a, b, memo))
  }
  tids
}

///|
fn Engine::col_names_for(self : Engine, rid : Int32) -> Array[String] {
  let sch = self.schemas[rid]
  let out : Array[String] = Array(capacity=self.tables[rid].cols.length())
  for p in sch.key_cols {
    out.push(p.0)
  }
  if sch.lattice is Some((vn, _)) {
    out.push(vn)
  }
  out
}

///|
fn check_valid_value_col_type(
  ty : ColType,
  v : Value,
  rel_name : String,
) -> Unit raise DatalogError {
  let ok = match ty {
    Any => true
    Int => v is Int(_)
    Float => v is Float(_)
    Bool => v is Bool(_)
    Str => v is Str(_)
    Set => v is Set(_)
    Interval => v is IntervalEmpty || v is Interval(..)
  }
  if !ok {
    raise DatalogError::type_mismatch(
      "runtime column type mismatch in `\{rel_name}`",
    )
  }
}

///|
fn Engine::lookup_live_key_tid(
  self : Engine,
  rel : String,
  keys : ArrayView[Value],
) -> (Int32, Int32) raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  if keys.length() != tbl.key_arity {
    raise DatalogError::type_mismatch(
      "key arity mismatch for `\{rel}`: expected \{tbl.key_arity}, got \{keys.length()}",
    )
  }
  // 1. Validate finite floats / Set depth / budgets across ALL keys (zero ValTable mutation)
  let ids_opt = self.lookup_values_readonly(keys)
  // 2. Validate key column types even on miss (zero ValTable mutation)
  let sch = self.schemas[rid]
  for c = 0; c < sch.key_cols.length(); c = c + 1 {
    check_valid_value_col_type(sch.key_cols[c].1, keys[c], rel)
  }
  match ids_opt {
    None => (rid, -1)
    Some(ids) => (rid, tbl.pk_lookup_vals(ids))
  }
}

///|
/// Returns the live row count of `rel` in `O(1)` time without sorting.
pub fn Engine::count_rows(
  self : Engine,
  rel : String,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  self.tables[rid].len
}

///|
/// Checks in `O(1)` time whether primary key `keys` currently exists in `rel`
/// without sorting and with zero `ValTable` allocation.
///
/// For `lat` relations pass ONLY the key columns (before `;`); for 0-key
/// relations pass `[]`.
pub fn Engine::contains_key(
  self : Engine,
  rel : String,
  keys : ArrayView[Value],
) -> Bool raise DatalogError {
  let (_, tid) = self.lookup_live_key_tid(rel, keys)
  tid >= 0
}

///|
/// Looks up a single live row in `rel` by primary key `keys` in `O(1)` time
/// without sorting and with zero `ValTable` allocation.
///
/// Returns `Some(row)` (key columns followed by lattice value for `lat` relations)
/// if present, or `None` if absent.
pub fn Engine::query_key(
  self : Engine,
  rel : String,
  keys : ArrayView[Value],
) -> Array[Value]? raise DatalogError {
  let (rid, tid) = self.lookup_live_key_tid(rel, keys)
  if tid < 0 {
    return None
  }
  let tbl = self.tables[rid]
  let memo = SetSortMemo::new()
  let budget = new_node_budget(self.vt.materialize_node_limit())
  let row : Array[Value] = Array(capacity=tbl.cols.length())
  for c = 0; c < tbl.cols.length(); c = c + 1 {
    row.push(
      self.vt.materialize_bounded_opt(
        tbl.cols.unsafe_get(c).get(tid),
        memo,
        budget,
      ),
    )
  }
  Some(row)
}

///|
/// Zero-copy `RowView` variant of `Engine::query_key` with `O(1)` lookup
/// and zero `ValTable` allocation.
///
/// Returns an escape-safe `RowView` snapshot if `keys` is present, or `None` if absent.
pub fn Engine::query_key_row(
  self : Engine,
  rel : String,
  keys : ArrayView[Value],
) -> RowView? raise DatalogError {
  let (rid, tid) = self.lookup_live_key_tid(rel, keys)
  if tid < 0 {
    return None
  }
  let tbl = self.tables[rid]
  Some({
    vt: self.vt,
    vals: tbl.snapshot_row(tid),
    col_names: self.col_names_for(rid),
  })
}

///|
/// Queries all live tuples in `rel`, sorted in canonical logical primary-key order.
pub fn Engine::query(
  self : Engine,
  rel : String,
) -> Array[Array[Value]] raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  let tids = self.sorted_tids(tbl)
  let out : Array[Array[Value]] = Array(capacity=tids.length())
  let memo = SetSortMemo::new()
  let budget = new_node_budget(self.vt.materialize_node_limit())
  for tid in tids {
    let row : Array[Value] = Array(capacity=tbl.cols.length())
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      row.push(
        self.vt.materialize_bounded_opt(
          tbl.cols.unsafe_get(c).get(tid),
          memo,
          budget,
        ),
      )
    }
    out.push(row)
  }
  out
}

///|
/// Streams escape-safe `RowView` snapshots for every live row in `rel` in canonical key order.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program(
///     (
///       #|rel Metric(id: Int, name: Str).
///       #|Metric(1, "latency").
///     ),
///   )
///   ignore(eng.run())
///   let names : Array[String] = []
///   eng.query_rows("Metric", rv => names.push(rv.get_str(1)))
///   assert_eq(names, ["latency"])
/// }
/// ```
pub fn Engine::query_rows(
  self : Engine,
  rel : String,
  f : (RowView) -> Unit raise DatalogError,
) -> Unit raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  let tids = self.sorted_tids(tbl)
  let col_names = self.col_names_for(rid)
  for tid in tids {
    let rv : RowView = { vt: self.vt, vals: tbl.snapshot_row(tid), col_names, }
    f(rv)
  }
}

///|
/// Queries all live rows in `rel` directly into typed user structs via `FromRow`.
pub fn[T : FromRow] Engine::query_typed_rows(
  self : Engine,
  rel : String,
) -> Array[T] raise DatalogError {
  self.ensure_not_aborted()
  let out : Array[T] = []
  self.query_rows(rel, rv => out.push(T::from_row(rv)))
  out
}

///|
/// Exports a flat deduplicated JSON Why-Provenance DAG (`{ version: 1, root, nodes }`)
/// explaining why `(rel, key)` is currently derived, or `None` if `key` is absent.
///
/// Requires `EngineConfig::new(enable_provenance=true)` (otherwise raises `ProvenanceDisabled`).
/// For 0-key relations or lattices pass `key = []`.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new(
///     config=@latticelog.EngineConfig::new(enable_provenance=true),
///   )
///   eng.load_program(
///     (
///       #|rel Edge(u: Str, v: Str).
///       #|rel Reach(u: Str, v: Str).
///       #|Edge("a", "b").
///       #|Reach(u, v) :- Edge(u, v).
///     ),
///   )
///   ignore(eng.run())
///   let dag = eng.explain("Reach", [Str("a"), Str("b")])
///   assert_true(dag is Some(_))
/// }
/// ```
pub fn Engine::explain(
  self : Engine,
  rel : String,
  key : ArrayView[Value],
) -> Json? raise DatalogError {
  self.ensure_not_aborted()
  self.ensure_provenance_enabled()
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  if key.length() != tbl.key_arity {
    raise DatalogError::type_mismatch(
      "key arity mismatch for `\{rel}`: expected \{tbl.key_arity}, got \{key.length()}",
    )
  }
  let ids = match self.lookup_values_readonly(key) {
    Some(xs) => xs
    None => return None
  }
  let tid = tbl.pk_lookup_vals(ids)
  if tid < 0 {
    return None
  }
  let rules : FixedArray[CompiledRule] = match self.compiled {
    Some(cp) => cp.rules
    None => []
  }
  Some(
    export_proof_dag_json(
      self.proofs,
      tbl.proofs.get(tid),
      self.vt,
      self.schemas,
      rules,
    ),
  )
}
