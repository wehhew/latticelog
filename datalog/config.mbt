///|
const DEFAULT_MAX_JOIN_STEPS : Int64 = 50_000_000L

///|
/// Configuration and hard resource budgets for a `latticelog` `Engine`.
///
/// All fields are private to keep the `.mbti` ABI forward-compatible across stages.
struct EngineConfig {
  max_iterations : Int32
  max_facts : Int32
  max_arena_cells : Int32
  max_index_entries : Int32
  max_string_bytes : Int32
  max_proof_nodes : Int32
  max_join_steps : Int64
  widen_delay : Int32
  narrow_iterations : Int32
  widen_thresholds : FixedArray[Int64]
  enable_provenance : Bool
}

///|
fn normalize_widen_thresholds(ts : ArrayView[Int64]) -> FixedArray[Int64] {
  if ts.length() == 0 {
    return []
  }
  let idx : Array[Int32] = Array(capacity=ts.length())
  for i = 0; i < ts.length(); i = i + 1 {
    idx.push(i)
  }
  idx.sort_by((a, b) => ts[a].compare(ts[b]))
  let dedup : Array[Int64] = Array(capacity=ts.length())
  for k in idx {
    let x = ts[k]
    if dedup.length() == 0 || dedup[dedup.length() - 1] != x {
      dedup.push(x)
    }
  }
  FixedArray::makei(dedup.length(), i => dedup[i])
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
    max_join_steps: DEFAULT_MAX_JOIN_STEPS,
    widen_delay: 3,
    narrow_iterations: 0,
    widen_thresholds: [],
    enable_provenance: false,
  }
}

///|
/// Constructs a customized `EngineConfig` with explicit resource budgets,
/// widening delay/thresholds, and bounded narrowing iterations.
pub fn EngineConfig::new(
  max_iterations~ : Int32 = 10_000,
  max_facts~ : Int32 = 1_000_000,
  max_arena_cells~ : Int32 = 4_000_000,
  max_index_entries~ : Int32 = 4_000_000,
  max_string_bytes~ : Int32 = 32_000_000,
  max_proof_nodes~ : Int32 = 1_000_000,
  widen_delay~ : Int32 = 3,
  enable_provenance~ : Bool = false,
  narrow_iterations~ : Int32 = 0,
  widen_thresholds~ : ArrayView[Int64] = [],
) -> EngineConfig {
  let clamp = fn(x : Int32) -> Int32 { if x < 0 { 0 } else { x } }
  {
    max_iterations: clamp(max_iterations),
    max_facts: clamp(max_facts),
    max_arena_cells: clamp(max_arena_cells),
    max_index_entries: clamp(max_index_entries),
    max_string_bytes: clamp(max_string_bytes),
    max_proof_nodes: clamp(max_proof_nodes),
    max_join_steps: DEFAULT_MAX_JOIN_STEPS,
    widen_delay: clamp(widen_delay),
    narrow_iterations: clamp(narrow_iterations),
    widen_thresholds: normalize_widen_thresholds(widen_thresholds),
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
/// Maximum inner join/probe/scan/negation/aggregation steps allowed in a single `run()` call (`0L` = unlimited).
pub fn EngineConfig::max_join_steps(self : EngineConfig) -> Int64 {
  self.max_join_steps
}

///|
/// Returns a copy of `self` with `max_join_steps` set (`<= 0L` disables the cap).
pub fn EngineConfig::with_max_join_steps(
  self : EngineConfig,
  limit : Int64,
) -> EngineConfig {
  { ..self, max_join_steps: if limit <= 0L { 0L } else { limit } }
}

///|
/// Number of per-key lattice upgrades allowed before applying `widen` inside recursive strata.
pub fn EngineConfig::widen_delay(self : EngineConfig) -> Int32 {
  self.widen_delay
}

///|
/// Maximum descending narrowing iterations executed per widened recursive stratum (`0` disables narrowing).
pub fn EngineConfig::narrow_iterations(self : EngineConfig) -> Int32 {
  self.narrow_iterations
}

///|
/// Canonical sorted, deduplicated widening thresholds applied to built-in `Interval` widening.
pub fn EngineConfig::widen_thresholds(self : EngineConfig) -> ArrayView[Int64] {
  self.widen_thresholds
}

///|
/// Whether provenance node accounting / tracking is enabled.
pub fn EngineConfig::enable_provenance(self : EngineConfig) -> Bool {
  self.enable_provenance
}

///|
/// Internal per-run join step counter and CPU DoS guard (`limit == 0L` = unlimited).
priv struct JoinBudget {
  mut steps : Int64
  limit : Int64
  eff_limit : Int64
}

///|
fn new_join_budget(limit : Int64) -> JoinBudget {
  let eff_limit = if limit > 0L { limit } else { 9_223_372_036_854_775_807L }
  { steps: 0L, limit, eff_limit }
}

///|
fn JoinBudget::fail(self : JoinBudget) -> Unit raise DatalogError {
  raise DatalogError::resource_limit_i64("max_join_steps", self.limit)
}

///|
fn JoinBudget::charge(self : JoinBudget, n : Int64) -> Unit raise DatalogError {
  if n <= 0L {
    return
  }
  let next = self.steps + n
  self.steps = if next < self.steps { 9_223_372_036_854_775_807L } else { next }
  if self.steps > self.eff_limit {
    self.fail()
  }
}

///|
/// Execution telemetry and live resource usage snapshot returned by `run()` and `stats()`.
struct RunStats {
  iterations : Int32
  total_facts : Int32
  widening_applied : Int32
  narrowing_applied : Int32
  strata_evaluated : Int32
  index_entries : Int32
  arena_cells : Int32
  string_bytes : Int32
  proof_nodes : Int32
  join_steps : Int64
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
/// Number of strict narrowing refinements applied in the most recent `run()` call.
pub fn RunStats::narrowing_applied(self : RunStats) -> Int32 {
  self.narrowing_applied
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
/// Total inner join/probe/scan/negation/aggregation steps executed in the most recent `run()` call.
pub fn RunStats::join_steps(self : RunStats) -> Int64 {
  self.join_steps
}

///|
/// Callbacks defining a user-registered custom lattice (framework lifts `Bottom` automatically).
struct LatticeOps {
  join : (Value, Value) -> Value raise DatalogError
  leq : ((Value, Value) -> Bool raise DatalogError)?
  widen : ((Value, Value) -> Value raise DatalogError)?
  narrow : ((Value, Value) -> Value raise DatalogError)?
}

///|
/// Constructs a `LatticeOps` descriptor for `Engine::register_lattice`.
///
/// When `narrow` is supplied, the engine validates the sandwich law
/// `rhs <= narrow(old, rhs) <= old` at runtime, raising `InvalidLatticeResult`
/// on violation.
pub fn LatticeOps::new(
  join~ : (Value, Value) -> Value raise DatalogError,
  leq? : (Value, Value) -> Bool raise DatalogError,
  widen? : (Value, Value) -> Value raise DatalogError,
  narrow? : (Value, Value) -> Value raise DatalogError,
) -> LatticeOps {
  { join, leq, widen, narrow, }
}
