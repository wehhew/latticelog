///|
/// Configuration and hard resource budgets for a `latticelog` `Engine`.
///
/// All fields are private to keep the `.mbti` ABI forward-compatible across stages.
pub struct EngineConfig {
  priv max_iterations : Int32
  priv max_facts : Int32
  priv max_arena_cells : Int32
  priv max_index_entries : Int32
  priv max_string_bytes : Int32
  priv max_proof_nodes : Int32
  priv widen_delay : Int32
  priv enable_provenance : Bool
}

///|
/// Returns the default Wasm32-safe `EngineConfig`.
pub fn EngineConfig::default() -> EngineConfig {
  {
    max_iterations: 10_000,
    max_facts: 1_000_000,
    max_arena_cells: 4_000_000,
    max_index_entries: 4_000_000,
    max_string_bytes: 32_000_000,
    max_proof_nodes: 1_000_000,
    widen_delay: 3,
    enable_provenance: false,
  }
}

///|
/// Constructs a customized `EngineConfig` with explicit resource budgets and widening delay.
pub fn EngineConfig::new(
  max_iterations~ : Int32 = 10_000,
  max_facts~ : Int32 = 1_000_000,
  max_arena_cells~ : Int32 = 4_000_000,
  max_index_entries~ : Int32 = 4_000_000,
  max_string_bytes~ : Int32 = 32_000_000,
  max_proof_nodes~ : Int32 = 1_000_000,
  widen_delay~ : Int32 = 3,
  enable_provenance~ : Bool = false,
) -> EngineConfig {
  let clamp = fn(x : Int32) -> Int32 { if x < 0 { 0 } else { x } }
  {
    max_iterations: clamp(max_iterations),
    max_facts: clamp(max_facts),
    max_arena_cells: clamp(max_arena_cells),
    max_index_entries: clamp(max_index_entries),
    max_string_bytes: clamp(max_string_bytes),
    max_proof_nodes: clamp(max_proof_nodes),
    widen_delay: clamp(widen_delay),
    enable_provenance,
  }
}

///|
/// Maximum total fixpoint rounds allowed in a single `run()` call.
pub fn EngineConfig::max_iterations(self : EngineConfig) -> Int32 {
  self.max_iterations
}

///|
/// Maximum live facts (distinct primary keys) allowed across all tables.
pub fn EngineConfig::max_facts(self : EngineConfig) -> Int32 {
  self.max_facts
}

///|
/// Shared arena cell cap covering `ValTable` pools, columnar SoA pages, and `edb_raw`.
pub fn EngineConfig::max_arena_cells(self : EngineConfig) -> Int32 {
  self.max_arena_cells
}

///|
/// Cap on primary-key hash slots and secondary `FlatHashIndex` entries.
pub fn EngineConfig::max_index_entries(self : EngineConfig) -> Int32 {
  self.max_index_entries
}

///|
/// Maximum total UTF-16 byte size of interned strings.
pub fn EngineConfig::max_string_bytes(self : EngineConfig) -> Int32 {
  self.max_string_bytes
}

///|
/// Maximum provenance derivation nodes allowed when `enable_provenance` is true.
pub fn EngineConfig::max_proof_nodes(self : EngineConfig) -> Int32 {
  self.max_proof_nodes
}

///|
/// Number of per-key lattice upgrades allowed before applying `widen` inside recursive strata.
pub fn EngineConfig::widen_delay(self : EngineConfig) -> Int32 {
  self.widen_delay
}

///|
/// Whether provenance node accounting / tracking is enabled.
pub fn EngineConfig::enable_provenance(self : EngineConfig) -> Bool {
  self.enable_provenance
}

///|
/// Execution telemetry and live resource usage snapshot returned by `run()` and `stats()`.
pub struct RunStats {
  priv iterations : Int32
  priv total_facts : Int32
  priv widening_applied : Int32
  priv strata_evaluated : Int32
  priv index_entries : Int32
  priv arena_cells : Int32
  priv string_bytes : Int32
  priv proof_nodes : Int32
}

///|
/// Total fixpoint rounds executed in the most recent `run()` call.
pub fn RunStats::iterations(self : RunStats) -> Int32 {
  self.iterations
}

///|
/// Current total live facts (distinct primary keys) across all relations and lattices.
pub fn RunStats::total_facts(self : RunStats) -> Int32 {
  self.total_facts
}

///|
/// Number of widening applications performed in the most recent `run()` call.
pub fn RunStats::widening_applied(self : RunStats) -> Int32 {
  self.widening_applied
}

///|
/// Number of strata actually evaluated (not skipped) in the most recent `run()` call.
pub fn RunStats::strata_evaluated(self : RunStats) -> Int32 {
  self.strata_evaluated
}

///|
/// Current total allocated entries across primary-key hash tables and secondary indexes.
pub fn RunStats::index_entries(self : RunStats) -> Int32 {
  self.index_entries
}

///|
/// Current total arena cells used across `ValTable`, SoA table pages, and `edb_raw`.
pub fn RunStats::arena_cells(self : RunStats) -> Int32 {
  self.arena_cells
}

///|
/// Current total UTF-16 bytes of interned strings.
pub fn RunStats::string_bytes(self : RunStats) -> Int32 {
  self.string_bytes
}

///|
/// Current live provenance proof nodes stored in `ProofArena` (`0` when disabled).
pub fn RunStats::proof_nodes(self : RunStats) -> Int32 {
  self.proof_nodes
}

///|
/// Callbacks defining a user-registered custom lattice (framework lifts `Bottom` automatically).
pub struct LatticeOps {
  priv join : (Value, Value) -> Value raise DatalogError
  priv leq : ((Value, Value) -> Bool raise DatalogError)?
  priv widen : ((Value, Value) -> Value raise DatalogError)?
}

///|
/// Constructs a `LatticeOps` descriptor for `Engine::register_lattice`.
pub fn LatticeOps::new(
  join~ : (Value, Value) -> Value raise DatalogError,
  leq? : (Value, Value) -> Bool raise DatalogError,
  widen? : (Value, Value) -> Value raise DatalogError,
) -> LatticeOps {
  { join, leq, widen, }
}

///|
/// Escape-safe, zero-JSON typed cursor over a single queried row.
///
/// Holds an immutable `FixedArray[ValId]` snapshot and its owning `ValTable`,
/// so escaped `RowView` instances stay valid even after `clear_derived()` or `reset()`.
pub struct RowView {
  priv vt : ValTable
  priv vals : FixedArray[ValId]
  priv col_names : Array[String]
}

///|
/// Number of columns in this row (includes the lattice value column for `lat` relations).
pub fn RowView::len(self : RowView) -> Int32 {
  self.vals.length()
}

///|
/// Resolves a column name to its 0-based column index, or `None` if not found.
pub fn RowView::col_index(self : RowView, name : String) -> Int32? {
  for i = 0; i < self.col_names.length(); i = i + 1 {
    if self.col_names[i] == name {
      return Some(i)
    }
  }
  None
}

///|
fn RowView::vid_at(self : RowView, col : Int32) -> ValId raise DatalogError {
  if col < 0 || col >= self.vals.length() {
    raise DatalogError::make(
      DecodeError,
      "column index \{col} out of bounds (row width \{self.vals.length()})",
    )
  }
  self.vals.unsafe_get(col)
}

///|
/// Decodes column `col` as a range-checked `Int32` (`[-2147483648, 2147483647]`).
pub fn RowView::get_int32(
  self : RowView,
  col : Int32,
) -> Int32 raise DatalogError {
  let vid = self.vid_at(col)
  match self.vt.as_int(vid) {
    Some(v) =>
      if v < -2147483648L || v > 2147483647L {
        raise DatalogError::make(
          DecodeError,
          "column \{col} value \{v} out of Int32 range",
        )
      } else {
        v.to_int()
      }
    None =>
      raise DatalogError::make(
        DecodeError,
        "column \{col} expected Int for `get_int32`, got \{self.vt.format_val(vid)}",
      )
  }
}

///|
/// Decodes column `col` as an exact `Int64`.
pub fn RowView::get_int64(
  self : RowView,
  col : Int32,
) -> Int64 raise DatalogError {
  let vid = self.vid_at(col)
  match self.vt.as_int(vid) {
    Some(v) => v
    None =>
      raise DatalogError::make(
        DecodeError,
        "column \{col} expected Int for `get_int64`, got \{self.vt.format_val(vid)}",
      )
  }
}

///|
/// Decodes column `col` as a finite `Double`.
pub fn RowView::get_float(
  self : RowView,
  col : Int32,
) -> Double raise DatalogError {
  let vid = self.vid_at(col)
  match self.vt.as_float(vid) {
    Some(d) => d
    None =>
      raise DatalogError::make(
        DecodeError,
        "column \{col} expected Float for `get_float`, got \{self.vt.format_val(vid)}",
      )
  }
}

///|
/// Decodes column `col` as a `Bool`.
pub fn RowView::get_bool(
  self : RowView,
  col : Int32,
) -> Bool raise DatalogError {
  let vid = self.vid_at(col)
  match ValTable::as_bool(vid) {
    Some(b) => b
    None =>
      raise DatalogError::make(
        DecodeError,
        "column \{col} expected Bool for `get_bool`, got \{self.vt.format_val(vid)}",
      )
  }
}

///|
/// Decodes column `col` as a `String`.
pub fn RowView::get_str(
  self : RowView,
  col : Int32,
) -> String raise DatalogError {
  let vid = self.vid_at(col)
  match self.vt.as_str(vid) {
    Some(s) => s
    None =>
      raise DatalogError::make(
        DecodeError,
        "column \{col} expected Str for `get_str`, got \{self.vt.format_val(vid)}",
      )
  }
}

///|
/// Returns `true` iff column `col` holds `Value::Top` (from a `Flat<T>` lattice).
pub fn RowView::is_top(self : RowView, col : Int32) -> Bool raise DatalogError {
  self.vid_at(col) == val_top
}

///|
/// Materializes column `col` as a public `Value`.
pub fn RowView::get_value(
  self : RowView,
  col : Int32,
) -> Value raise DatalogError {
  self.vt.materialize(self.vid_at(col))
}

///|
/// Materializes the entire row as an `Array[Value]`.
pub fn RowView::to_values(self : RowView) -> Array[Value] {
  let n = self.vals.length()
  let out : Array[Value] = Array(capacity=n)
  for i = 0; i < n; i = i + 1 {
    out.push(self.vt.materialize(self.vals.unsafe_get(i)))
  }
  out
}

///|
/// Trait implemented by user structs for zero-JSON typed querying via `Engine::query_typed_rows`.
pub(open) trait FromRow {
  fn from_row(RowView) -> Self raise DatalogError
}

///|
/// Per-stratum runtime evaluation state.
priv struct StratumState {
  mut initialized : Bool
  mut needs_recompute : Bool
  mut last_seen_epoch : Int32
  agg_caches : Array[LazyGroupCache]
}

///|
fn new_stratum_state(agg_slot_count : Int32) -> StratumState {
  {
    initialized: false,
    needs_recompute: false,
    last_seen_epoch: 0,
    agg_caches: Array::makei(agg_slot_count, _ => new_lazy_group_cache()),
  }
}

///|
/// Round-barrier staging buffer deduplicating candidate facts per primary key within one round.
priv struct StagedTable {
  rel_id : Int32
  key_arity : Int32
  total_cols : Int32
  lat_kind : LatticeKind?
  rows : Array[FixedArray[ValId]]
  proofs : Array[Int32]
  mut slots : FixedArray[Int32]
  mut mask : Int32
}

///|
fn new_staged_table(tbl : Table) -> StagedTable {
  {
    rel_id: tbl.id,
    key_arity: tbl.key_arity,
    total_cols: tbl.cols.length(),
    lat_kind: tbl.lat_kind,
    rows: [],
    proofs: [],
    slots: [],
    mask: -1,
  }
}

///|
fn StagedTable::clear(self : StagedTable) -> Unit {
  self.rows.clear()
  self.proofs.clear()
  self.slots = []
  self.mask = -1
}

///|
fn StagedTable::rebuild_slots(self : StagedTable, cap : Int32) -> Unit {
  let mask = cap - 1
  let slots = FixedArray::make(cap, -1)
  for i = 0; i < self.rows.length(); i = i + 1 {
    let h = hash_valids_fixed(self.rows[i], self.key_arity)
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
  if self.rows.length() == 0 {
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
    let existing = self.rows[idx]
    let mut eq = true
    for c = 0; c < self.key_arity; c = c + 1 {
      if existing.unsafe_get(c) != row.unsafe_get(c) {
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
  let next_len = self.rows.length() + 1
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
  let cp = FixedArray::make(self.total_cols, val_bottom)
  for c = 0; c < self.total_cols; c = c + 1 {
    cp.unsafe_set(c, row.unsafe_get(c))
  }
  let idx = self.rows.length()
  self.rows.push(cp)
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
  let h = hash_valids_fixed(cp, self.key_arity)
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
pub struct Engine {
  priv config : EngineConfig
  priv mut vt : ValTable
  priv mut idx_budget : IndexBudget
  priv custom_lattices : Map[String, LatticeOps]
  priv custom_fns : Map[
    String,
    (Int32, Bool, (ArrayView[Value]) -> Value raise DatalogError),
  ]
  priv mut schemas : Array[RelSchema]
  priv mut name_to_id : Map[String, Int32]
  priv mut rules_with_sources : Array[(RuleStmt, String)]
  priv mut compiled : CompiledProgram?
  priv mut tables : Array[Table]
  priv mut strata : Array[StratumState]
  priv mut stratum_has_widen : Array[Bool]
  priv mut global_epoch : Int32
  priv mut total_facts : Int32
  priv proofs : ProofArena
  priv mut next_json_node_id : Int64
  priv mut aborted : Bool
  priv mut pre_run_snap : ValTableSnapshot
  priv mut last_iterations : Int32
  priv mut last_widening : Int32
  priv mut last_strata_evaluated : Int32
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
    custom_lattices: Map([]),
    custom_fns: Map([]),
    schemas: [],
    name_to_id: Map([]),
    rules_with_sources: [],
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
    last_strata_evaluated: 0,
  }
}

///|
fn Engine::ensure_not_aborted(self : Engine) -> Unit raise DatalogError {
  if self.aborted {
    raise DatalogError::engine_aborted()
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
fn Engine::next_epoch(self : Engine) -> Int32 {
  self.global_epoch = self.global_epoch + 1
  self.global_epoch
}

///|
/// Releases a table's rows/pages/indexes and accounts for invalidated proof roots.
fn Engine::clear_table_release(self : Engine, rid : Int32) -> Unit {
  let tbl = self.tables[rid]
  let old_len = tbl.clear_release(self.vt, self.idx_budget)
  self.total_facts -= old_len
  if tbl.has_proofs && old_len > 0 {
    self.proofs.dead_hint += old_len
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
fn snap_key_fixed(row : FixedArray[ValId], klen : Int32) -> FixedArray[ValId] {
  FixedArray::makei(klen, i => row.unsafe_get(i))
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
  let premises = FixedArray::makei(rule.pos_count, i => {
    let ptbl = self.tables[rule.pos_rel_ids.unsafe_get(i)]
    ptbl.proofs.get(ctx.matched_tids.unsafe_get(i))
  })
  let negations = FixedArray::makei(rule.neg_specs.length(), i => {
    let ns = rule.neg_specs.unsafe_get(i)
    let ntbl = self.tables[ns.rel_id]
    let key_pattern = FixedArray::makei(ns.key_pat_regs.length(), c => {
      let r = ns.key_pat_regs.unsafe_get(c)
      if r >= 0 {
        Some(regs.unsafe_get(r))
      } else {
        None
      }
    })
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
    self.proofs.alloc_unchecked(
      NegatedAbsence(
        rel_id=ns.rel_id,
        key_pattern~,
        val_pattern~,
        stratum=ns.stratum,
        epoch=neg_ep,
        reason~,
      ),
    )
  })
  let aggregates = FixedArray::makei(rule.agg_specs.length(), i => {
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
fn Engine::build_check_env(self : Engine) -> CheckEnv {
  let lats : Map[String, Bool] = Map([])
  self.custom_lattices.each((k, _) => lats[k] = true)
  let fns : Map[String, (Int32, Bool)] = Map([])
  self.custom_fns.each((k, v) => fns[k] = (v.0, v.1))
  { custom_lattices: lats, custom_fns: fns, }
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
  if is_builtin_lattice_name(name) || self.custom_lattices.contains(name) {
    raise DatalogError::make(
      DuplicateDeclaration,
      "lattice `\{name}` is already registered or built-in",
    )
  }
  self.custom_lattices[name] = ops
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
  self.custom_fns[name] = (arity, is_monotone, f)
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
    strata_evaluated: self.last_strata_evaluated,
    index_entries: self.idx_budget.used_entries,
    arena_cells: self.vt.total_arena_cells(),
    string_bytes: self.vt.string_bytes,
    proof_nodes: self.proofs.len(),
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
      let edges = cp.checked.stratum_edges
      let queue : Array[Int32] = [start]
      let mut head = 0
      while head < queue.length() {
        let s = queue[head]
        head += 1
        if self.strata[s].needs_recompute {
          continue
        }
        self.strata[s].needs_recompute = true
        for edge in edges[s] {
          let dst = edge.0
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
      let edges = cp.checked.stratum_edges
      let n = self.strata.length()
      let visited = Array::make(n, false)
      visited[start] = true
      let queue : Array[Int32] = [start]
      let mut head = 0
      while head < queue.length() {
        let u = queue[head]
        head += 1
        for edge in edges[u] {
          let (v, is_strict) = edge
          if is_strict || self.stratum_has_widen[v] {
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
fn Engine::eval_ground_fact(
  self : Engine,
  f : FactStmt,
  sch : RelSchema,
) -> Array[ValId]? raise DatalogError {
  let empty_vars : Map[String, Int32] = Map([])
  let empty_regs : FixedArray[ValId] = []
  let klen = sch.key_cols.length()
  let total_cols = match sch.lattice {
    None => klen
    Some(_) => klen + 1
  }
  let row : Array[ValId] = Array(capacity=total_cols)
  for ci = 0; ci < klen; ci = ci + 1 {
    let ce = compile_expr(f.keys[ci], empty_vars, self.vt)
    match eval_compiled_expr(ce, empty_regs, self.vt, self.custom_fns) {
      Skip => return None
      Val(vid) => {
        check_valid_col_type(sch.key_cols[ci].1, vid, sch.name)
        row.push(vid)
      }
    }
  }
  match (sch.lattice, f.lat_val) {
    (Some((_, lk)), Some(ve)) => {
      let ce = compile_expr(ve, empty_vars, self.vt)
      match eval_compiled_expr(ce, empty_regs, self.vt, self.custom_fns) {
        Skip => return None
        Val(vid) => {
          check_valid_lattice_type(lk, vid, sch.name)
          row.push(vid)
        }
      }
    }
    _ => ()
  }
  Some(row)
}

///|
/// Parses, validates, compiles, and atomically loads declarations, rules, and ground facts.
///
/// Any failure during parsing, checking, ground-fact evaluation, or budget pre-flight
/// rolls back `ValTable` cleanly without mutating existing state or setting `aborted`.
pub fn Engine::load_program(
  self : Engine,
  source : StringView,
) -> Unit raise DatalogError {
  self.ensure_not_aborted()
  // Phase 1: Parse + static check (zero state mutation)
  let ast = parse_program(source.to_owned())
  let checked = check_program(
    ast,
    self.schemas,
    self.rules_with_sources,
    self.build_check_env(),
  )
  let old_rel_count = self.schemas.length()
  let old_rule_count = self.rules_with_sources.length()
  let new_rel_count = checked.schemas.length()
  let new_rule_count = checked.rules.length()
  let topology_changed = new_rel_count > old_rel_count ||
    new_rule_count > old_rule_count
  let rules_added = new_rule_count > old_rule_count

  // Phase 2 & 3: Evaluate facts, compile rules, pre-join custom lattices, pre-check budgets.
  // Any error rolls back `vt` via `errdefer` without mutating state or setting `aborted`.
  let load_snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(load_snap)
  let eval_facts : Array[(Int32, Array[ValId])] = []
  let has_rule_head = Array::make(new_rel_count, false)
  for r in checked.rules {
    has_rule_head[checked.name_to_id[r.head.rel]] = true
  }
  for f in checked.facts {
    let rid = checked.name_to_id[f.rel]
    match self.eval_ground_fact(f, checked.schemas[rid]) {
      Some(row) => eval_facts.push((rid, row))
      None => ()
    }
  }
  let new_compiled : CompiledProgram? = if topology_changed {
    Some(compile_program(checked, self.vt))
  } else {
    None
  }

  // Pre-flight exact budget calculation + eager lattice joins (catch errors BEFORE commit)
  let per_rel_added_edb = Array::make(new_rel_count, 0)
  let per_rel_added_edb_rows = Array::make(new_rel_count, 0)
  let per_rel_added_pks = Array::make(new_rel_count, 0)
  let mut pre_proof_needed = 0
  let batch_edb_seen : Array[StagedTable] = Array::makei(new_rel_count, rid => {
    let sch = checked.schemas[rid]
    let w = sch.key_cols.length() + (if sch.lattice is Some(_) { 1 } else { 0 })
    {
      rel_id: rid,
      key_arity: w,
      total_cols: w,
      lat_kind: None,
      rows: [],
      proofs: [],
      slots: [],
      mask: -1,
    }
  })
  let batch_pk_seen : Array[StagedTable] = Array::makei(new_rel_count, rid => {
    let sch = checked.schemas[rid]
    let klen = sch.key_cols.length()
    let w = klen + (if sch.lattice is Some(_) { 1 } else { 0 })
    let lk = match sch.lattice {
      Some((_, k)) => Some(k)
      None => None
    }
    {
      rel_id: rid,
      key_arity: klen,
      total_cols: w,
      lat_kind: lk,
      rows: [],
      proofs: [],
      slots: [],
      mask: -1,
    }
  })

  for pair in eval_facts {
    let (rid, row) = pair
    let sch = checked.schemas[rid]
    let klen = sch.key_cols.length()
    let row_fixed = FixedArray::makei(row.length(), i => row[i])
    let is_pure_after = !has_rule_head[rid]
    let will_have_edb = sch.lattice is Some(_) || !is_pure_after

    let in_existing_edb = if rid < old_rel_count {
      match self.tables[rid].edb {
        Some(edb) => edb.contains(row)
        None =>
          self.tables[rid].lat_kind is None &&
          self.tables[rid].pk_lookup_vals(row) >= 0
      }
    } else {
      false
    }
    if will_have_edb &&
      !in_existing_edb &&
      batch_edb_seen[rid].find_key(row_fixed) < 0 {
      per_rel_added_edb[rid] += if row.length() > 0 { row.length() } else { 1 }
      per_rel_added_edb_rows[rid] += 1
      batch_edb_seen[rid].insert_new(
        row_fixed,
        -1,
        false,
        self.idx_budget.max_entries,
      )
    }

    let is_pure_rel_after = is_pure_after && sch.lattice is None
    let will_live_insert = if is_pure_rel_after {
      true
    } else if rules_added {
      is_pure_after &&
      !(rid < old_rel_count &&
      self.strata[self.compiled.unwrap().checked.rel_stratum[rid]].needs_recompute)
    } else if rid < old_rel_count {
      let os = self.compiled.unwrap().checked.rel_stratum[rid]
      !self.strata[os].needs_recompute && !self.stratum_has_widen[os]
    } else {
      true
    }
    if will_live_insert {
      let existing_tid = if rid < old_rel_count {
        self.tables[rid].pk_lookup_vals(row)
      } else {
        -1
      }
      let sidx = batch_pk_seen[rid].find_key(row_fixed)
      match sch.lattice {
        None =>
          if existing_tid < 0 && sidx < 0 {
            batch_pk_seen[rid].insert_new(
              row_fixed,
              -1,
              false,
              self.idx_budget.max_entries,
            )
            per_rel_added_pks[rid] += 1
            if self.config.enable_provenance {
              pre_proof_needed += 1
            }
          }
        Some((_, lk)) => {
          let cand = row[klen]
          if sidx >= 0 {
            let prev = batch_pk_seen[rid].rows[sidx].unsafe_get(klen)
            let merged = lattice_join_vid(
              lk,
              prev,
              cand,
              self.vt,
              self.custom_lattices,
            )
            if merged != prev {
              batch_pk_seen[rid].rows[sidx].unsafe_set(klen, merged)
              if self.config.enable_provenance {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
            }
          } else {
            let init_v = if existing_tid >= 0 {
              let old_v = self.tables[rid].cols
                .unsafe_get(klen)
                .get(existing_tid)
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                self.vt,
                self.custom_lattices,
              )
              if merged != old_v && self.config.enable_provenance {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
              merged
            } else {
              per_rel_added_pks[rid] += 1
              if self.config.enable_provenance {
                pre_proof_needed += 1
              }
              cand
            }
            row_fixed.unsafe_set(klen, init_v)
            batch_pk_seen[rid].insert_new(
              row_fixed,
              -1,
              false,
              self.idx_budget.max_entries,
            )
          }
        }
      }
    }
  }

  let mut pre_ext_needed = 0
  let mut pre_idx_needed = 0
  let mut pre_net_facts = 0
  let mut freed_ext = 0
  let mut freed_idx = 0
  let mut freed_facts = 0
  let max_edb_fit = MAX_SLOT_CAP - (MAX_SLOT_CAP >> 2) - 1
  for rid = 0; rid < old_rel_count; rid = rid + 1 {
    let tbl = self.tables[rid]
    if topology_changed {
      for idx in tbl.indexes {
        freed_idx += idx.buckets.length() + idx.next_cap
      }
    }
    if rules_added && has_rule_head[rid] {
      if tbl.is_pure_edb && tbl.lat_kind is None {
        let ec = if tbl.cols.length() > 0 { tbl.cols.length() } else { 1 }
        pre_ext_needed += tbl.len * ec
        if tbl.cols.length() > 0 &&
          tbl.len + per_rel_added_edb_rows[rid] > max_edb_fit {
          raise DatalogError::resource_limit(
            "max_arena_cells",
            self.vt.max_arena_cells,
          )
        }
      }
      freed_ext += tbl.row_cap * tbl.col_count_for_arena()
      freed_idx += tbl.pk_slots.length()
      freed_facts += tbl.len
    }
    if per_rel_added_edb_rows[rid] > 0 {
      if tbl.edb is Some(edb) {
        edb.check_can_insert(per_rel_added_edb_rows[rid], self.vt)
      }
    }
  }
  for rid = 0; rid < new_rel_count; rid = rid + 1 {
    if rid >= old_rel_count && per_rel_added_edb_rows[rid] > 0 {
      let sch = checked.schemas[rid]
      let w = sch.key_cols.length() +
        (if sch.lattice is Some(_) { 1 } else { 0 })
      if w > 0 && per_rel_added_edb_rows[rid] > max_edb_fit {
        raise DatalogError::resource_limit(
          "max_arena_cells",
          self.vt.max_arena_cells,
        )
      }
    }
    pre_ext_needed += per_rel_added_edb[rid]
    let add_pks = per_rel_added_pks[rid]
    if add_pks > 0 {
      pre_net_facts += add_pks
      let sch = checked.schemas[rid]
      let klen = sch.key_cols.length()
      let lat_k = match sch.lattice {
        Some((_, lk)) => Some(lk)
        None => None
      }
      let keep_old = rid < old_rel_count && !(rules_added && has_rule_head[rid])
      let cur_len = if keep_old { self.tables[rid].len } else { 0 }
      let cur_cap = if keep_old { self.tables[rid].row_cap } else { 0 }
      let cur_pk = if keep_old { self.tables[rid].pk_slots.length() } else { 0 }
      let target_len = cur_len + add_pks
      let target_cap = compute_paged_cap_for(target_len)
      let arena_cols = klen +
        (if lat_k is Some(_) { 1 } else { 0 }) +
        1 +
        (if self.lattice_has_widen(lat_k) { 1 } else { 0 }) +
        (if self.config.enable_provenance { 1 } else { 0 })
      if target_cap > cur_cap {
        pre_ext_needed += (target_cap - cur_cap) * arena_cols
      }
      if klen > 0 {
        let target_pk = needed_pow2_cap(target_len, self.idx_budget)
        if target_pk > cur_pk {
          pre_idx_needed += target_pk - cur_pk
        }
      }
    }
  }
  if pre_ext_needed > freed_ext {
    self.vt.check_ext_budget(pre_ext_needed - freed_ext)
  }
  if pre_idx_needed > freed_idx {
    self.idx_budget.check_delta(pre_idx_needed - freed_idx)
  }
  if self.total_facts - freed_facts + pre_net_facts > self.config.max_facts {
    raise DatalogError::resource_limit("max_facts", self.config.max_facts)
  }
  if self.config.enable_provenance &&
    pre_proof_needed > 0 &&
    !self.proofs.has_room(pre_proof_needed) {
    let skip_rel = Array::make(old_rel_count, false)
    if rules_added {
      for rid = 0; rid < old_rel_count; rid = rid + 1 {
        if has_rule_head[rid] {
          skip_rel[rid] = true
        }
      }
    }
    let surviving = count_surviving_proofs(self.proofs, self.tables, skip_rel)
    let total_after = surviving + pre_proof_needed
    if total_after < surviving || total_after > self.config.max_proof_nodes {
      raise DatalogError::resource_limit(
        "max_proof_nodes",
        self.config.max_proof_nodes,
      )
    }
  }

  // Phase 4: Infallible commit (all validations, joins, and budget checks already passed!)
  if topology_changed {
    let cp = new_compiled.unwrap()
    // Capture per-relation stratum state before re-indexing strata
    let old_rel_init = Array::make(old_rel_count, false)
    let old_rel_recomp = Array::make(old_rel_count, false)
    let old_rel_seen = Array::make(old_rel_count, 0)
    match self.compiled {
      Some(old_cp) =>
        for rid = 0; rid < old_rel_count; rid = rid + 1 {
          let os = old_cp.checked.rel_stratum[rid]
          old_rel_init[rid] = self.strata[os].initialized
          old_rel_recomp[rid] = self.strata[os].needs_recompute
          old_rel_seen[rid] = self.strata[os].last_seen_epoch
        }
      None => ()
    }

    // Release old secondary indexes across existing tables
    for rid = 0; rid < old_rel_count; rid = rid + 1 {
      for idx in self.tables[rid].indexes {
        idx.clear_release(self.idx_budget)
      }
      self.tables[rid].indexes.clear()
    }

    // Promote existing pure-EDB `rel`s and clear all rule-headed tables BEFORE charging EdbStore
    // so refunded `freed_ext`/`freed_idx`/`freed_facts` are realized first (infallible Phase 4).
    if rules_added {
      let promoted_snaps : Array[(Int32, Array[Array[ValId]])] = []
      for rid = 0; rid < old_rel_count; rid = rid + 1 {
        let tbl = self.tables[rid]
        if has_rule_head[rid] && tbl.is_pure_edb && tbl.lat_kind is None {
          let rows : Array[Array[ValId]] = Array(capacity=tbl.len)
          let w = tbl.cols.length()
          for tid = 0; tid < tbl.len; tid = tid + 1 {
            rows.push(Array::makei(w, c => tbl.cols.unsafe_get(c).get(tid)))
          }
          promoted_snaps.push((rid, rows))
        }
      }
      for rid = 0; rid < old_rel_count; rid = rid + 1 {
        if has_rule_head[rid] {
          let tbl = self.tables[rid]
          tbl.is_pure_edb = false
          self.clear_table_release(rid)
        }
      }
      for pair in promoted_snaps {
        let (rid, rows) = pair
        let tbl = self.tables[rid]
        let store = new_edb_store(tbl.cols.length())
        for r in rows {
          ignore(store.insert(r, self.vt))
        }
        tbl.edb = Some(store)
      }
    }

    // Append new Table objects for newly declared schemas
    for rid = old_rel_count; rid < new_rel_count; rid = rid + 1 {
      let sch = checked.schemas[rid]
      let lat_k = match sch.lattice {
        Some((_, lk)) => Some(lk)
        None => None
      }
      let tbl = new_table(
        rid,
        sch.name,
        sch.key_cols.length(),
        lat_k,
        self.lattice_has_widen(lat_k),
        self.config.enable_provenance,
        !has_rule_head[rid],
      )
      self.tables.push(tbl)
    }

    // Attach fresh empty `FlatHashIndex`es from new `IndexRegistry`
    for rid = 0; rid < new_rel_count; rid = rid + 1 {
      for spec in cp.index_reg.per_rel[rid] {
        self.tables[rid].indexes.push(
          new_flat_hash_index(spec.cols, spec.includes_val_col),
        )
      }
    }

    // Rebuild StratumState array and `stratum_has_widen`
    let n_strata = checked.strata_rels.length()
    let next_strata = Array::makei(n_strata, s => {
      new_stratum_state(cp.stratum_agg_slots[s])
    })
    let next_has_widen = Array::make(n_strata, false)
    for s = 0; s < n_strata; s = s + 1 {
      if checked.strata_recursive[s] {
        for rid in checked.strata_rels[s] {
          if self.tables[rid].has_widen {
            next_has_widen[s] = true
            break
          }
        }
      }
      if rules_added {
        if checked.strata_rules[s].length() > 0 {
          next_strata[s].needs_recompute = true
          next_strata[s].initialized = false
          next_strata[s].last_seen_epoch = 0
        } else {
          // 0-rule pure-EDB stratum: carry forward any pending retract reseed!
          let rid0 = checked.strata_rels[s][0]
          if rid0 < old_rel_count {
            next_strata[s].needs_recompute = old_rel_recomp[rid0]
            next_strata[s].initialized = old_rel_init[rid0]
            next_strata[s].last_seen_epoch = old_rel_seen[rid0]
          }
        }
      } else {
        // 0 new rules: preserve existing strata states cleanly
        let rid0 = checked.strata_rels[s][0]
        if rid0 < old_rel_count {
          next_strata[s].needs_recompute = old_rel_recomp[rid0]
          next_strata[s].initialized = old_rel_init[rid0]
          next_strata[s].last_seen_epoch = old_rel_seen[rid0]
        }
      }
    }

    self.schemas = checked.schemas
    self.name_to_id = checked.name_to_id
    self.rules_with_sources = Array::makei(checked.rules.length(), i => {
      (checked.rules[i], checked.rule_sources[i])
    })
    self.compiled = Some(cp)
    self.strata = next_strata
    self.stratum_has_widen = next_has_widen
  }

  // Realize reclaimed proof slots from cleared rule-headed tables BEFORE inserting new facts (infallible Phase 4)
  if self.config.enable_provenance &&
    pre_proof_needed > 0 &&
    !self.proofs.has_room(pre_proof_needed) {
    self.compact_proofs(None)
  }

  // Insert evaluated ground facts into `edb` and (when live & not needs_recompute) live `Table`
  if eval_facts.length() > 0 {
    let cp = self.compiled.unwrap()
    let ep = self.next_epoch()
    for pair in eval_facts {
      let (rid, row) = pair
      let tbl = self.tables[rid]
      let s = cp.checked.rel_stratum[rid]
      let mut edb_novel = false
      match tbl.edb {
        Some(edb) => edb_novel = edb.insert(row, self.vt)
        None => ()
      }
      if tbl.edb is None ||
        (!self.strata[s].needs_recompute && !self.stratum_has_widen[s]) {
        match tbl.lat_kind {
          None =>
            if tbl.pk_lookup_vals(row) < 0 {
              let pid = if tbl.has_proofs {
                self.alloc_edb_proof_unchecked(
                  rid,
                  row,
                  tbl.key_arity,
                  false,
                  ep,
                )
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
              edb_novel = true
            }
          Some(lk) => {
            let existing_tid = tbl.pk_lookup_vals(row)
            if existing_tid < 0 {
              let pid = if tbl.has_proofs {
                self.alloc_edb_proof_unchecked(
                  rid,
                  row,
                  tbl.key_arity,
                  true,
                  ep,
                )
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
            } else {
              let klen = tbl.key_arity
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
                  let old_pid = tbl.proofs.get(existing_tid)
                  let edb_pid = self.alloc_edb_proof_unchecked(
                    rid, row, klen, true, ep,
                  )
                  if merged == cand {
                    self.proofs.dead_hint += 1
                    edb_pid
                  } else {
                    self.proofs.alloc_unchecked(
                      LatticeJoin(
                        rel_id=rid,
                        key=snap_key_slice(row, klen),
                        val=merged,
                        prev_id=old_pid,
                        contrib_id=edb_pid,
                      ),
                    )
                  }
                } else {
                  -1
                }
                tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
              }
            }
          }
        }
      }
      if edb_novel {
        self.propagate_dirty_from_add(s)
      }
    }
  }
}

///|
/// Inserts a single EDB fact tuple into `rel`, returning `true` iff newly added to EDB.
///
/// Atomic on error (validation, `NaN`, or budget exceeded rolls back `ValTable` cleanly).
pub fn Engine::add_fact(
  self : Engine,
  rel : String,
  tuple : ArrayView[Value],
) -> Bool raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let sch = self.schemas[rid]
  let tbl = self.tables[rid]
  let expected_len = tbl.cols.length()
  if tuple.length() != expected_len {
    raise DatalogError::type_mismatch(
      "arity mismatch for `\{rel}`: expected \{expected_len}, got \{tuple.length()}",
    )
  }

  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)
  let row : Array[ValId] = Array(capacity=expected_len)
  for c = 0; c < sch.key_cols.length(); c = c + 1 {
    let vid = self.vt.intern_value(tuple[c])
    check_valid_col_type(sch.key_cols[c].1, vid, rel)
    row.push(vid)
  }
  if sch.lattice is Some((_, lk)) {
    let vid = self.vt.intern_value(tuple[tbl.key_arity])
    check_valid_lattice_type(lk, vid, rel)
    row.push(vid)
  }

  // Duplicate check
  let already_in_edb = match tbl.edb {
    Some(edb) => edb.contains(row)
    None => tbl.pk_lookup_vals(row) >= 0
  }
  if already_in_edb {
    return false
  }

  let cp = self.compiled.unwrap()
  let s = cp.checked.rel_stratum[rid]
  let will_live = tbl.edb is None ||
    (!self.strata[s].needs_recompute && !self.stratum_has_widen[s])

  let mut pre_joined : ValId? = None
  let mut need_new_live_row = false
  if will_live {
    let existing_tid = tbl.pk_lookup_vals(row)
    if existing_tid < 0 {
      need_new_live_row = true
    } else if tbl.lat_kind is Some(lk) {
      let old_v = tbl.cols.unsafe_get(tbl.key_arity).get(existing_tid)
      pre_joined = Some(
        lattice_join_vid(
          lk,
          old_v,
          row[tbl.key_arity],
          self.vt,
          self.custom_lattices,
        ),
      )
    }
  }

  // Atomic budget pre-checks BEFORE any mutation
  let mut need_ext = 0
  if tbl.edb is Some(edb) {
    edb.check_can_insert(1, self.vt)
    need_ext = edb.entry_cells()
  }
  let mut need_idx = 0
  let mut need_proofs = 0
  if need_new_live_row {
    if self.total_facts + 1 > self.config.max_facts {
      raise DatalogError::resource_limit("max_facts", self.config.max_facts)
    }
    if tbl.len >= tbl.row_cap {
      need_ext += next_paged_delta(tbl.row_cap) * tbl.col_count_for_arena()
    }
    if tbl.key_arity > 0 {
      let req_cap = needed_pow2_cap(tbl.len + 1, self.idx_budget)
      if req_cap > tbl.pk_slots.length() {
        need_idx = req_cap - tbl.pk_slots.length()
      }
    }
    if tbl.has_proofs {
      need_proofs = 1
    }
  } else if pre_joined is Some(merged) && tbl.has_proofs {
    let existing_tid = tbl.pk_lookup_vals(row)
    let old_v = tbl.cols.unsafe_get(tbl.key_arity).get(existing_tid)
    if merged != old_v {
      need_proofs = if merged == row[tbl.key_arity] { 1 } else { 2 }
    }
  }
  if need_ext > 0 {
    self.vt.check_ext_budget(need_ext)
  }
  if need_idx > 0 {
    self.idx_budget.check_delta(need_idx)
  }
  if need_proofs > 0 {
    self.ensure_proof_capacity(need_proofs, None)
  }

  // Infallible commit
  if tbl.edb is Some(edb) {
    ignore(edb.insert(row, self.vt))
  }
  if will_live {
    let ep = self.next_epoch()
    if need_new_live_row {
      let pid = if tbl.has_proofs {
        self.alloc_edb_proof_unchecked(
          rid,
          row,
          tbl.key_arity,
          tbl.lat_kind is Some(_),
          ep,
        )
      } else {
        -1
      }
      ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
      self.total_facts += 1
    } else if pre_joined is Some(merged) {
      let existing_tid = tbl.pk_lookup_vals(row)
      let klen = tbl.key_arity
      let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
      if merged != old_v {
        let new_pid = if tbl.has_proofs {
          let old_pid = tbl.proofs.get(existing_tid)
          let edb_pid = self.alloc_edb_proof_unchecked(rid, row, klen, true, ep)
          if merged == row[klen] {
            self.proofs.dead_hint += 1
            edb_pid
          } else {
            self.proofs.alloc_unchecked(
              LatticeJoin(
                rel_id=rid,
                key=snap_key_slice(row, klen),
                val=merged,
                prev_id=old_pid,
                contrib_id=edb_pid,
              ),
            )
          }
        } else {
          -1
        }
        tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
      }
    }
  }
  self.propagate_dirty_from_add(s)
  true
}

///|
/// Atomically commits a pre-interned multi-relation EDB batch (used by JSON loaders).
///
/// Pre-checks all budgets (`max_facts`, `max_arena_cells`, `max_index_entries`,
/// `max_proof_nodes`, `EdbStore` `MAX_SLOT_CAP`) and executes custom lattice joins
/// BEFORE mutating any table, returning the count of newly added EDB rows.
fn Engine::commit_fact_batch(
  self : Engine,
  batch : Array[(Int32, Array[ValId])],
) -> Int32 raise DatalogError {
  if batch.length() == 0 {
    return 0
  }
  let cp = self.compiled.unwrap()
  let touched_rids : Array[Int32] = []
  let rid_to_slot : Map[Int32, Int32] = Map([])
  let edb_seen : Array[StagedTable] = []
  let pk_seen : Array[StagedTable] = []
  let add_edb_cells : Array[Int32] = []
  let add_edb_rows : Array[Int32] = []
  let add_pks : Array[Int32] = []

  let get_slot = fn(rid : Int32) -> Int32 {
    match rid_to_slot.get(rid) {
      Some(slot) => slot
      None => {
        let slot = touched_rids.length()
        rid_to_slot[rid] = slot
        touched_rids.push(rid)
        let tbl = self.tables[rid]
        let w = tbl.cols.length()
        edb_seen.push({
          rel_id: rid,
          key_arity: w,
          total_cols: w,
          lat_kind: None,
          rows: [],
          proofs: [],
          slots: [],
          mask: -1,
        })
        pk_seen.push(new_staged_table(tbl))
        add_edb_cells.push(0)
        add_edb_rows.push(0)
        add_pks.push(0)
        slot
      }
    }
  }

  let mut pre_proof_needed = 0
  let mut added_count = 0
  for pair in batch {
    let (rid, row) = pair
    let slot = get_slot(rid)
    let tbl = self.tables[rid]
    let klen = tbl.key_arity
    let row_fixed = FixedArray::makei(row.length(), i => row[i])
    let s = cp.checked.rel_stratum[rid]

    let in_existing_edb = match tbl.edb {
      Some(edb) => edb.contains(row)
      None => tbl.pk_lookup_vals(row) >= 0
    }
    if !in_existing_edb && edb_seen[slot].find_key(row_fixed) < 0 {
      edb_seen[slot].insert_new(
        row_fixed,
        -1,
        false,
        self.idx_budget.max_entries,
      )
      added_count += 1
      if tbl.edb is Some(edb) {
        add_edb_cells[slot] += edb.entry_cells()
        add_edb_rows[slot] += 1
      }
    }

    let will_live = tbl.edb is None ||
      (!self.strata[s].needs_recompute && !self.stratum_has_widen[s])
    if will_live {
      let existing_tid = tbl.pk_lookup_vals(row)
      let sidx = pk_seen[slot].find_key(row_fixed)
      match tbl.lat_kind {
        None =>
          if existing_tid < 0 && sidx < 0 {
            pk_seen[slot].insert_new(
              row_fixed,
              -1,
              false,
              self.idx_budget.max_entries,
            )
            add_pks[slot] += 1
            if tbl.has_proofs {
              pre_proof_needed += 1
            }
          }
        Some(lk) => {
          let cand = row[klen]
          if sidx >= 0 {
            let prev = pk_seen[slot].rows[sidx].unsafe_get(klen)
            let merged = lattice_join_vid(
              lk,
              prev,
              cand,
              self.vt,
              self.custom_lattices,
            )
            if merged != prev {
              pk_seen[slot].rows[sidx].unsafe_set(klen, merged)
              if tbl.has_proofs {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
            }
          } else {
            let init_v = if existing_tid >= 0 {
              let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                self.vt,
                self.custom_lattices,
              )
              if merged != old_v && tbl.has_proofs {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
              merged
            } else {
              add_pks[slot] += 1
              if tbl.has_proofs {
                pre_proof_needed += 1
              }
              cand
            }
            row_fixed.unsafe_set(klen, init_v)
            pk_seen[slot].insert_new(
              row_fixed,
              -1,
              false,
              self.idx_budget.max_entries,
            )
          }
        }
      }
    }
  }
  if added_count == 0 {
    return 0
  }

  // Atomic budget pre-checks BEFORE any table mutation
  let mut pre_ext = 0
  let mut pre_idx = 0
  let mut pre_facts = 0
  for slot = 0; slot < touched_rids.length(); slot = slot + 1 {
    let rid = touched_rids[slot]
    let tbl = self.tables[rid]
    if add_edb_rows[slot] > 0 {
      if tbl.edb is Some(edb) {
        edb.check_can_insert(add_edb_rows[slot], self.vt)
      }
      pre_ext += add_edb_cells[slot]
    }
    let ap = add_pks[slot]
    if ap > 0 {
      pre_facts += ap
      let target_len = tbl.len + ap
      let target_cap = compute_paged_cap_for(target_len)
      if target_cap > tbl.row_cap {
        pre_ext += (target_cap - tbl.row_cap) * tbl.col_count_for_arena()
      }
      if tbl.key_arity > 0 {
        let target_pk = needed_pow2_cap(target_len, self.idx_budget)
        if target_pk > tbl.pk_slots.length() {
          pre_idx += target_pk - tbl.pk_slots.length()
        }
      }
    }
  }
  if self.total_facts + pre_facts > self.config.max_facts {
    raise DatalogError::resource_limit("max_facts", self.config.max_facts)
  }
  if pre_ext > 0 {
    self.vt.check_ext_budget(pre_ext)
  }
  if pre_idx > 0 {
    self.idx_budget.check_delta(pre_idx)
  }
  if pre_proof_needed > 0 {
    self.ensure_proof_capacity(pre_proof_needed, None)
  }

  // Infallible commit
  let ep = self.next_epoch()
  let dirty_strata : Map[Int32, Bool] = Map([])
  for pair in batch {
    let (rid, row) = pair
    let tbl = self.tables[rid]
    let s = cp.checked.rel_stratum[rid]
    let mut edb_novel = false
    match tbl.edb {
      Some(edb) => edb_novel = edb.insert(row, self.vt)
      None => ()
    }
    if tbl.edb is None ||
      (!self.strata[s].needs_recompute && !self.stratum_has_widen[s]) {
      match tbl.lat_kind {
        None =>
          if tbl.pk_lookup_vals(row) < 0 {
            let pid = if tbl.has_proofs {
              self.alloc_edb_proof_unchecked(rid, row, tbl.key_arity, false, ep)
            } else {
              -1
            }
            ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
            self.total_facts += 1
            edb_novel = true
          }
        Some(lk) => {
          let existing_tid = tbl.pk_lookup_vals(row)
          let klen = tbl.key_arity
          if existing_tid < 0 {
            let pid = if tbl.has_proofs {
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
                let old_pid = tbl.proofs.get(existing_tid)
                let edb_pid = self.alloc_edb_proof_unchecked(
                  rid, row, klen, true, ep,
                )
                if merged == cand {
                  self.proofs.dead_hint += 1
                  edb_pid
                } else {
                  self.proofs.alloc_unchecked(
                    LatticeJoin(
                      rel_id=rid,
                      key=snap_key_slice(row, klen),
                      val=merged,
                      prev_id=old_pid,
                      contrib_id=edb_pid,
                    ),
                  )
                }
              } else {
                -1
              }
              tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
            }
          }
        }
      }
    }
    if edb_novel {
      dirty_strata[s] = true
    }
  }
  dirty_strata.each((s, _) => self.propagate_dirty_from_add(s))
  added_count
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
/// Retracts an exact EDB fact tuple from `rel`, returning `true` iff it existed in EDB.
///
/// Allowed even when `engine.is_aborted()` is `true` (so bad facts can be removed before
/// calling `clear_derived()`). Never interns new values into `ValTable`.
pub fn Engine::retract(
  self : Engine,
  rel : String,
  tuple : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  if tuple.length() != tbl.cols.length() {
    raise DatalogError::type_mismatch(
      "arity mismatch for `\{rel}`: expected \{tbl.cols.length()}, got \{tuple.length()}",
    )
  }
  let ids = match self.lookup_values_readonly(tuple) {
    Some(xs) => xs
    None => return false
  }
  let s = self.compiled.unwrap().checked.rel_stratum[rid]
  match tbl.edb {
    Some(edb) => {
      let removed = edb.remove_exact(ids, self.vt)
      if removed {
        self.mark_recompute_closure(s)
      }
      removed
    }
    None => {
      let tid = tbl.pk_lookup_vals(ids)
      if tid < 0 {
        return false
      }
      tbl.remove_tid(tid, self.vt, self.idx_budget)
      self.total_facts -= 1
      if tbl.has_proofs {
        self.proofs.dead_hint += 1
      }
      self.mark_recompute_closure(s)
      true
    }
  }
}

///|
/// Retracts all EDB facts in `rel` matching primary `key`, returning `true` iff >= 1 removed.
///
/// Allowed even when `engine.is_aborted()` is `true`. Never interns new values into `ValTable`.
pub fn Engine::retract_key(
  self : Engine,
  rel : String,
  key : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  if key.length() != tbl.key_arity {
    raise DatalogError::type_mismatch(
      "key arity mismatch for `\{rel}`: expected \{tbl.key_arity}, got \{key.length()}",
    )
  }
  let ids = match self.lookup_values_readonly(key) {
    Some(xs) => xs
    None => return false
  }
  let s = self.compiled.unwrap().checked.rel_stratum[rid]
  match tbl.edb {
    Some(edb) => {
      let removed = edb.remove_key(ids, tbl.key_arity, self.vt)
      if removed {
        self.mark_recompute_closure(s)
      }
      removed
    }
    None => {
      let tid = tbl.pk_lookup_vals(ids)
      if tid < 0 {
        return false
      }
      tbl.remove_tid(tid, self.vt, self.idx_budget)
      self.total_facts -= 1
      if tbl.has_proofs {
        self.proofs.dead_hint += 1
      }
      self.mark_recompute_closure(s)
      true
    }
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
      self.clear_table_release(rid)
    }
  }
  for st in self.strata {
    st.needs_recompute = true
    st.initialized = false
    st.last_seen_epoch = 0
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
  self.last_strata_evaluated = 0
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
  self.rules_with_sources = []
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
  self.last_strata_evaluated = 0
}

///|
/// Single leaf emission seam (`Cut 5`) for all rule derivations into round-barrier `StagedTable`.
fn Engine::emit_head(
  self : Engine,
  head_rel_id : Int32,
  key_exprs : FixedArray[CompiledExpr],
  lat_expr : CompiledExpr?,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let klen = key_exprs.length()
  let rule = ctx.rule
  let sch_name = self.tables[head_rel_id].name
  for c = 0; c < klen; c = c + 1 {
    match
      eval_compiled_expr(
        key_exprs.unsafe_get(c),
        regs,
        self.vt,
        self.custom_fns,
      ) {
      Skip => return
      Val(vid) => {
        check_valid_col_type(rule.head_key_types.unsafe_get(c), vid, sch_name)
        ctx.row_buf.unsafe_set(c, vid)
      }
    }
  }
  match (lat_expr, rule.head_lat_kind) {
    (Some(le), Some(lk)) =>
      match eval_compiled_expr(le, regs, self.vt, self.custom_fns) {
        Skip => return
        Val(vid) => {
          check_valid_lattice_type(lk, vid, sch_name)
          ctx.row_buf.unsafe_set(klen, vid)
        }
      }
    _ => ()
  }
  self.stage_merge(head_rel_id, regs, ctx)
}

///|
fn Engine::stage_merge(
  self : Engine,
  head_rel_id : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let tbl = self.tables[head_rel_id]
  let staged = ctx.staged_by_rel[head_rel_id].unwrap()
  let row = ctx.row_buf
  let existing_tid = tbl.pk_lookup_vals(row)
  match tbl.lat_kind {
    None => {
      if existing_tid >= 0 {
        return
      }
      if staged.find_key(row) >= 0 {
        return
      }
      if self.total_facts + ctx.staged_novel + 1 > self.config.max_facts {
        raise DatalogError::resource_limit("max_facts", self.config.max_facts)
      }
      staged.check_can_insert(self.idx_budget.max_entries)
      let pid = if ctx.enable_provenance {
        let need = ctx.rule.neg_specs.length() + 1
        self.ensure_proof_capacity(need, Some(ctx.staged_list))
        self.alloc_rule_derivation_unchecked(head_rel_id, row, regs, ctx)
      } else {
        -1
      }
      ctx.staged_novel += 1
      staged.insert_new(
        row,
        pid,
        ctx.enable_provenance,
        self.idx_budget.max_entries,
      )
    }
    Some(lk) => {
      let klen = tbl.key_arity
      let cand = row.unsafe_get(klen)
      if existing_tid >= 0 {
        let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
        if lattice_leq_vid(lk, cand, old_v, self.vt, self.custom_lattices) {
          return
        }
      }
      let sidx = staged.find_key(row)
      if sidx >= 0 {
        let prev = staged.rows[sidx].unsafe_get(klen)
        let merged = lattice_join_vid(
          lk,
          prev,
          cand,
          self.vt,
          self.custom_lattices,
        )
        if merged == prev {
          return
        }
        if ctx.enable_provenance {
          let need = ctx.rule.neg_specs.length() +
            1 +
            (if merged == cand { 0 } else { 1 })
          self.ensure_proof_capacity(need, Some(ctx.staged_list))
          let prev_pid = staged.proofs[sidx]
          let deriv_pid = self.alloc_rule_derivation_unchecked(
            head_rel_id, row, regs, ctx,
          )
          if merged == cand {
            self.proofs.dead_hint += 1
            staged.proofs[sidx] = deriv_pid
          } else {
            let join_pid = self.proofs.alloc_unchecked(
              LatticeJoin(
                rel_id=head_rel_id,
                key=snap_key_fixed(row, klen),
                val=merged,
                prev_id=prev_pid,
                contrib_id=deriv_pid,
              ),
            )
            staged.proofs[sidx] = join_pid
          }
        }
        staged.rows[sidx].unsafe_set(klen, merged)
      } else {
        if existing_tid < 0 {
          if self.total_facts + ctx.staged_novel + 1 > self.config.max_facts {
            raise DatalogError::resource_limit(
              "max_facts",
              self.config.max_facts,
            )
          }
        }
        staged.check_can_insert(self.idx_budget.max_entries)
        let deriv_pid = if ctx.enable_provenance {
          let need = ctx.rule.neg_specs.length() + 1
          self.ensure_proof_capacity(need, Some(ctx.staged_list))
          self.alloc_rule_derivation_unchecked(head_rel_id, row, regs, ctx)
        } else {
          -1
        }
        if existing_tid < 0 {
          ctx.staged_novel += 1
        }
        staged.insert_new(
          row,
          deriv_pid,
          ctx.enable_provenance,
          self.idx_budget.max_entries,
        )
      }
    }
  }
}

///|
/// Linear `PlanOp` executor (`Cut 4`): uses a flat `while` loop for non-branching
/// steps and recurses ONLY across looping joins (`ScanFull` / `ProbeIndex`).
fn Engine::exec_ops(
  self : Engine,
  ops : FixedArray[PlanOp],
  start_idx : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let mut idx = start_idx
  while idx < ops.length() {
    match ops.unsafe_get(idx) {
      ScanFull(rel_id~, pos_idx~, role~, eq_checks~, intra_eq~, binds~) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        if win.use_delta_tids {
          if tbl.delta_epoch != win.hi_incl {
            return
          }
          for tid in tbl.delta_tids {
            if check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              bind_row_cols(tbl, tid, regs, binds)
              self.exec_ops(ops, idx + 1, regs, ctx)
            }
          }
        } else {
          for tid = 0; tid < tbl.len; tid = tid + 1 {
            if win.matches(tbl.epochs.get(tid)) &&
              check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              bind_row_cols(tbl, tid, regs, binds)
              self.exec_ops(ops, idx + 1, regs, ctx)
            }
          }
        }
        return
      }
      ProbePk(
        rel_id~,
        pos_idx~,
        role~,
        key_regs~,
        eq_checks~,
        intra_eq~,
        binds~,
      ) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        let tid = tbl.pk_lookup_regs(regs, key_regs)
        if tid < 0 ||
          !win.matches(tbl.epochs.get(tid)) ||
          !check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
          return
        }
        ctx.matched_tids.unsafe_set(pos_idx, tid)
        bind_row_cols(tbl, tid, regs, binds)
        idx += 1
      }
      ProbeIndex(
        rel_id~,
        pos_idx~,
        role~,
        idx_id~,
        probe_regs~,
        eq_checks~,
        intra_eq~,
        binds~,
      ) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        let fidx = tbl.indexes[idx_id]
        fidx.ensure_ready(tbl, self.idx_budget)
        let mut tid = fidx.probe_head(regs, probe_regs)
        while tid != -1 {
          if win.matches(tbl.epochs.get(tid)) &&
            check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
            ctx.matched_tids.unsafe_set(pos_idx, tid)
            bind_row_cols(tbl, tid, regs, binds)
            self.exec_ops(ops, idx + 1, regs, ctx)
          }
          tid = fidx.next_tid.get(tid)
        }
        return
      }
      NegCheck(rel_id~, mode~, eq_checks~) => {
        let tbl = self.tables[rel_id]
        let empty_intra : FixedArray[(Int32, Int32)] = []
        let mut matched = false
        match mode {
          NegPk(key_regs) => {
            let tid = tbl.pk_lookup_regs(regs, key_regs)
            if tid >= 0 &&
              check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
              matched = true
            }
          }
          NegIndex(idx_id, probe_regs) => {
            let fidx = tbl.indexes[idx_id]
            fidx.ensure_ready(tbl, self.idx_budget)
            let mut tid = fidx.probe_head(regs, probe_regs)
            while tid != -1 {
              if check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
                matched = true
                break
              }
              tid = fidx.next_tid.get(tid)
            }
          }
          NegScan =>
            for tid = 0; tid < tbl.len; tid = tid + 1 {
              if check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
                matched = true
                break
              }
            }
        }
        if matched {
          return
        }
        idx += 1
      }
      Filter(expr) =>
        match eval_compiled_expr(expr, regs, self.vt, self.custom_fns) {
          Val(v) if v == val_true => idx += 1
          Val(v) if v == val_false => return
          Skip => return
          _ => raise DatalogError::type_mismatch("filter expects Bool")
        }
      EvalLet(dst_reg~, expr~) =>
        match eval_compiled_expr(expr, regs, self.vt, self.custom_fns) {
          Skip => return
          Val(v) => {
            regs.unsafe_set(dst_reg, v)
            idx += 1
          }
        }
      CheckLetEq(dst_reg~, expr~) =>
        match eval_compiled_expr(expr, regs, self.vt, self.custom_fns) {
          Skip => return
          Val(v) =>
            if regs.unsafe_get(dst_reg) != v {
              return
            } else {
              idx += 1
            }
        }
      Agg(
        cache_slot~,
        agg_idx~,
        dst_reg~,
        rel_id~,
        op~,
        col_idx~,
        static_ty~,
        agg_col_outer_reg~,
        group_cols~,
        group_regs~,
        eq_checks~,
        intra_eq~,
      ) => {
        let (outcome, cnt) = eval_agg_step(
          ctx.agg_caches[cache_slot],
          self.tables[rel_id],
          op,
          col_idx,
          static_ty,
          agg_col_outer_reg,
          group_cols,
          group_regs,
          eq_checks,
          intra_eq,
          regs,
          self.vt,
          self.idx_budget.max_entries,
        )
        ctx.agg_counts.unsafe_set(agg_idx, cnt)
        match outcome {
          Skip => return
          Val(v) => {
            regs.unsafe_set(dst_reg, v)
            idx += 1
          }
        }
      }
      EmitHead(head_rel_id~, key_exprs~, lat_expr~) => {
        self.emit_head(head_rel_id, key_exprs, lat_expr, regs, ctx)
        return
      }
    }
  }
}

///|
fn Engine::branch_is_active(
  self : Engine,
  br : CompiledBranch,
  windows : BranchWindows,
) -> Bool {
  for i = 0; i < br.atom_checks.length(); i = i + 1 {
    let (rid, role) = br.atom_checks.unsafe_get(i)
    let win = windows.for_role(role)
    if win.is_empty() {
      return false
    }
    let tbl = self.tables[rid]
    if tbl.len == 0 {
      return false
    }
    if win.use_delta_tids {
      if tbl.delta_epoch != win.hi_incl || tbl.delta_tids.length() == 0 {
        return false
      }
    } else if tbl.max_epoch <= win.lo_excl {
      return false
    }
  }
  true
}

///|
fn Engine::clear_and_reseed_stratum(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
) -> Unit raise DatalogError {
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    if tbl.is_pure_edb && tbl.lat_kind is None {
      continue
    }
    self.clear_table_release(rid)
  }
  let mut seeded_any = false
  let mut ep = 0
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    if tbl.is_pure_edb && tbl.lat_kind is None {
      continue
    }
    if tbl.edb is Some(edb) && edb.entries.length() > 0 {
      if !seeded_any {
        ep = self.next_epoch()
        seeded_any = true
      }
      for row in edb.entries {
        match tbl.lat_kind {
          None =>
            if tbl.pk_lookup_vals(row) < 0 {
              if self.total_facts + 1 > self.config.max_facts {
                raise DatalogError::resource_limit(
                  "max_facts",
                  self.config.max_facts,
                )
              }
              let pid = if tbl.has_proofs {
                self.ensure_proof_capacity(1, None)
                self.alloc_edb_proof_unchecked(
                  rid,
                  row,
                  tbl.key_arity,
                  false,
                  ep,
                )
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
            }
          Some(lk) => {
            let klen = tbl.key_arity
            let existing_tid = tbl.pk_lookup_vals(row)
            if existing_tid < 0 {
              if self.total_facts + 1 > self.config.max_facts {
                raise DatalogError::resource_limit(
                  "max_facts",
                  self.config.max_facts,
                )
              }
              let pid = if tbl.has_proofs {
                self.ensure_proof_capacity(1, None)
                self.alloc_edb_proof_unchecked(rid, row, klen, true, ep)
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
            } else {
              let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
              let cand = row.unsafe_get(klen)
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                self.vt,
                self.custom_lattices,
              )
              if merged != old_v {
                let new_pid = if tbl.has_proofs {
                  let need = if merged == cand { 1 } else { 2 }
                  self.ensure_proof_capacity(need, None)
                  let old_pid = tbl.proofs.get(existing_tid)
                  let edb_pid = self.alloc_edb_proof_unchecked(
                    rid, row, klen, true, ep,
                  )
                  if merged == cand {
                    self.proofs.dead_hint += 1
                    edb_pid
                  } else {
                    self.proofs.alloc_unchecked(
                      LatticeJoin(
                        rel_id=rid,
                        key=snap_key_fixed(row, klen),
                        val=merged,
                        prev_id=old_pid,
                        contrib_id=edb_pid,
                      ),
                    )
                  }
                } else {
                  -1
                }
                tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
              }
            }
          }
        }
      }
    }
  }
  self.strata[s].needs_recompute = false
  self.strata[s].initialized = false
  self.strata[s].last_seen_epoch = 0
}

///|
fn Engine::commit_staged_round(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
  is_rec : Bool,
  staged_list : Array[StagedTable],
) -> (Bool, Int32) raise DatalogError {
  // Always clear stale `delta_tids` on EVERY table in stratum `s` first
  for rid in cp.checked.strata_rels[s] {
    self.tables[rid].delta_tids.clear()
    self.tables[rid].delta_epoch = -1
  }
  let mut has_any_staged = false
  for st in staged_list {
    if st.rows.length() > 0 {
      has_any_staged = true
      break
    }
  }
  if !has_any_staged {
    return (false, -1)
  }
  let round_ep = self.next_epoch()
  let mut changed = false
  for st in staged_list {
    if st.rows.length() == 0 {
      continue
    }
    let tbl = self.tables[st.rel_id]
    match st.lat_kind {
      None =>
        for ri = 0; ri < st.rows.length(); ri = ri + 1 {
          let row = st.rows[ri]
          if tbl.pk_lookup_vals(row) < 0 {
            let pid = if tbl.has_proofs {
              let p = st.proofs[ri]
              st.proofs[ri] = -1
              p
            } else {
              -1
            }
            let tid = tbl.insert_new_row(
              row,
              round_ep,
              pid,
              self.vt,
              self.idx_budget,
            )
            self.total_facts += 1
            tbl.delta_tids.push(tid)
            tbl.delta_epoch = round_ep
            changed = true
          } else if tbl.has_proofs {
            st.proofs[ri] = -1
            self.proofs.dead_hint += 1
          }
        }
      Some(lk) => {
        let klen = tbl.key_arity
        for ri = 0; ri < st.rows.length(); ri = ri + 1 {
          let row = st.rows[ri]
          let cand = row.unsafe_get(klen)
          let existing_tid = tbl.pk_lookup_vals(row)
          if existing_tid < 0 {
            let pid = if tbl.has_proofs {
              let p = st.proofs[ri]
              st.proofs[ri] = -1
              p
            } else {
              -1
            }
            let tid = tbl.insert_new_row(
              row,
              round_ep,
              pid,
              self.vt,
              self.idx_budget,
            )
            self.total_facts += 1
            tbl.delta_tids.push(tid)
            tbl.delta_epoch = round_ep
            changed = true
          } else {
            let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
            let joined = lattice_join_vid(
              lk,
              old_v,
              cand,
              self.vt,
              self.custom_lattices,
            )
            if joined != old_v {
              let next_up = if tbl.has_widen {
                let old_up = tbl.upgrades.get(existing_tid)
                if old_up <= self.config.widen_delay {
                  old_up + 1
                } else {
                  old_up
                }
              } else {
                0
              }
              let final_v = if is_rec &&
                tbl.has_widen &&
                next_up > self.config.widen_delay {
                let w = lattice_widen_vid(
                  lk,
                  old_v,
                  joined,
                  self.vt,
                  self.custom_lattices,
                )
                self.last_widening += 1
                w
              } else {
                joined
              }
              let new_pid = if tbl.has_proofs {
                let was_widened = final_v != joined
                let need = if was_widened || joined != cand { 1 } else { 0 }
                self.ensure_proof_capacity(need, Some(staged_list))
                let old_pid = tbl.proofs.get(existing_tid)
                let cand_pid = st.proofs[ri]
                st.proofs[ri] = -1
                if was_widened {
                  self.proofs.alloc_unchecked(
                    Widened(
                      rel_id=tbl.id,
                      key=snap_key_fixed(row, klen),
                      prev_id=old_pid,
                      trigger_id=cand_pid,
                      prev_val=old_v,
                      trigger_val=cand,
                      joined_val=joined,
                      widened_val=final_v,
                      upgrades_count=next_up,
                      threshold_k=self.config.widen_delay,
                    ),
                  )
                } else if joined == cand {
                  self.proofs.dead_hint += 1
                  cand_pid
                } else {
                  self.proofs.alloc_unchecked(
                    LatticeJoin(
                      rel_id=tbl.id,
                      key=snap_key_fixed(row, klen),
                      val=joined,
                      prev_id=old_pid,
                      contrib_id=cand_pid,
                    ),
                  )
                }
              } else {
                -1
              }
              tbl.overwrite_lat_val(
                existing_tid, final_v, round_ep, next_up, new_pid,
              )
              tbl.delta_tids.push(existing_tid)
              tbl.delta_epoch = round_ep
              changed = true
            } else if tbl.has_proofs {
              st.proofs[ri] = -1
              self.proofs.dead_hint += 1
            }
          }
        }
      }
    }
    st.clear()
  }
  if self.config.enable_provenance &&
    self.proofs.len() >= self.proofs.next_gc_at &&
    self.proofs.dead_hint > self.proofs.len() / 2 {
    self.compact_proofs(None)
  }
  (changed, round_ep)
}

///|
fn Engine::run_stratum(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
) -> Bool raise DatalogError {
  // Re-seed BEFORE the 0-rule skip so 0-rule pure-EDB `lat` retracts re-seed properly!
  let mut did_recompute = false
  if self.strata[s].needs_recompute {
    self.clear_and_reseed_stratum(cp, s)
    did_recompute = true
  }
  let rule_ids = cp.checked.strata_rules[s]
  if rule_ids.length() == 0 {
    self.strata[s].initialized = true
    self.strata[s].last_seen_epoch = self.global_epoch
    return did_recompute
  }

  // Unified Round 1 window: `(0, seen]` / `(seen, frozen_limit]` / `(0, frozen_limit]`
  let seen = self.strata[s].last_seen_epoch
  let frozen_limit = self.global_epoch
  let r1_windows : BranchWindows = {
    old_win: { lo_excl: 0, hi_incl: seen, use_delta_tids: false, },
    delta_win: { lo_excl: seen, hi_incl: frozen_limit, use_delta_tids: false, },
    total_win: { lo_excl: 0, hi_incl: frozen_limit, use_delta_tids: false, },
  }

  // O(1) incremental skip: if already initialized and NO rule branch can fire, skip stratum!
  if self.strata[s].initialized {
    let mut any_active = false
    for r_idx in rule_ids {
      let rule = cp.rules[r_idx]
      if rule.pos_count == 0 {
        continue
      }
      for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
        if self.branch_is_active(rule.branches.unsafe_get(bi), r1_windows) {
          any_active = true
          break
        }
      }
      if any_active {
        break
      }
    }
    if !any_active {
      self.strata[s].last_seen_epoch = self.global_epoch
      return did_recompute
    }
  }

  self.last_strata_evaluated += 1
  let is_rec = cp.checked.strata_recursive[s]
  let n_rels = self.tables.length()
  let staged_by_rel : Array[StagedTable?] = Array::make(n_rels, None)
  let staged_list : Array[StagedTable] = []
  for rid in cp.checked.strata_rels[s] {
    let st = new_staged_table(self.tables[rid])
    staged_by_rel[rid] = Some(st)
    staged_list.push(st)
  }
  let agg_caches = self.strata[s].agg_caches

  // Pre-allocate reusable per-rule register frames (`var_count + const_vals.length()`)
  let rule_frames : Array[FixedArray[ValId]] = Array::makei(rule_ids.length(), i => {
    let r = cp.rules[rule_ids[i]]
    let f = FixedArray::make(r.var_count + r.const_vals.length(), val_bottom)
    for ci = 0; ci < r.const_vals.length(); ci = ci + 1 {
      f.unsafe_set(r.var_count + ci, r.const_vals.unsafe_get(ci))
    }
    f
  })

  let mut round_no = 1
  let mut prev_delta_ep = -1
  while true {
    self.last_iterations += 1
    if self.last_iterations > self.config.max_iterations {
      raise DatalogError::resource_limit(
        "max_iterations",
        self.config.max_iterations,
      )
    }

    let windows : BranchWindows = if round_no == 1 {
      r1_windows
    } else {
      {
        old_win: {
          lo_excl: 0,
          hi_incl: prev_delta_ep - 1,
          use_delta_tids: false,
        },
        delta_win: {
          lo_excl: prev_delta_ep - 1,
          hi_incl: prev_delta_ep,
          use_delta_tids: true,
        },
        total_win: {
          lo_excl: 0,
          hi_incl: prev_delta_ep,
          use_delta_tids: false,
        },
      }
    }

    let mut staged_novel_round = 0
    for ri = 0; ri < rule_ids.length(); ri = ri + 1 {
      let rule = cp.rules[rule_ids[ri]]
      let regs = rule_frames[ri]
      let head_width = self.tables[rule.head_rel_id].cols.length()
      let ctx : EvalCtx = {
        windows,
        rule,
        agg_caches,
        staged_by_rel,
        staged_list,
        matched_tids: FixedArray::make(rule.pos_count, -1),
        agg_counts: FixedArray::make(rule.agg_count, 0),
        row_buf: FixedArray::make(head_width, val_bottom),
        enable_provenance: self.config.enable_provenance,
        staged_novel: staged_novel_round,
      }
      if rule.pos_count == 0 {
        if round_no == 1 && !self.strata[s].initialized {
          self.exec_ops(rule.branches.unsafe_get(0).ops, 0, regs, ctx)
        }
      } else {
        for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
          let br = rule.branches.unsafe_get(bi)
          if round_no > 1 && !br.drive_in_stratum {
            continue
          }
          if !self.branch_is_active(br, windows) {
            continue
          }
          self.exec_ops(br.ops, 0, regs, ctx)
        }
      }
      staged_novel_round = ctx.staged_novel
    }

    let (changed, committed_ep) = self.commit_staged_round(
      cp, s, is_rec, staged_list,
    )
    if !changed || !is_rec {
      break
    }
    prev_delta_ep = committed_ep
    round_no += 1
  }

  // End-of-stratum cleanup: clear LazyGroupCaches & reset per-key upgrades
  for c in agg_caches {
    c.clear()
  }
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    tbl.delta_tids.clear()
    tbl.delta_epoch = -1
    if tbl.has_widen {
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        tbl.upgrades.set(tid, 0)
      }
    }
  }
  self.strata[s].initialized = true
  self.strata[s].last_seen_epoch = self.global_epoch
  did_recompute
}

///|
/// Evaluates all strata to fixpoint using semi-naive epoch-windowed execution.
///
/// Sets the transaction lock (`aborted = true`) before mutating derived state and clears
/// it only on normal completion; on any runtime error call `clear_derived()` or `reset()`.
pub fn Engine::run(self : Engine) -> RunStats raise DatalogError {
  self.ensure_not_aborted()
  self.last_iterations = 0
  self.last_widening = 0
  self.last_strata_evaluated = 0
  match self.compiled {
    None => return self.stats()
    Some(cp) => {
      self.pre_run_snap = self.vt.snapshot()
      self.aborted = true
      let mut any_recomputed = false
      for s = 0; s < cp.checked.strata_rels.length(); s = s + 1 {
        if self.run_stratum(cp, s) {
          any_recomputed = true
        }
      }
      if self.config.enable_provenance &&
        self.proofs.dead_hint > 0 &&
        (
          any_recomputed ||
          self.proofs.len() <= 4096 ||
          (
            self.proofs.len() >= self.proofs.next_gc_at &&
            self.proofs.dead_hint > self.proofs.len() / 2
          )
        ) {
        self.compact_proofs(None)
      }
      self.aborted = false
      self.stats()
    }
  }
}

///|
fn Engine::sorted_tids(self : Engine, tbl : Table) -> Array[Int32] {
  let tids = Array::makei(tbl.len, i => i)
  if tbl.len > 1 && tbl.key_arity > 0 {
    let memo : Map[Int32, Array[ValId]] = Map([])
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
  for tid in tids {
    let row : Array[Value] = Array(capacity=tbl.cols.length())
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      row.push(self.vt.materialize(tbl.cols.unsafe_get(c).get(tid)))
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
  if !self.config.enable_provenance {
    raise DatalogError::make(
      ProvenanceDisabled,
      "provenance tracking is disabled on this engine",
      hint="Construct the engine with `EngineConfig::new(enable_provenance=true)` to enable `explain()`.",
    )
  }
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
  let rules = match self.compiled {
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
