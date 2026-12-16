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
