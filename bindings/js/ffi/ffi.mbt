///|
/// Handle-table FFI bridge for `@latticelog/core` (JS ESM & Wasm-GC).
///
/// Design invariants:
/// - Monotonic `Int32` handle IDs starting at `1`, never reused; hitting `2147483647`
///   returns an `E017` (`ResourceLimitExceeded`) error envelope without Int32 wraparound.
/// - Every boolean parameter crosses the ABI boundary as `Int32` (`0` / `1`) for
///   exact JS ESM / Wasm-GC parity.
/// - All error envelopes carry `{ ok: false, error: { code, kind, message, diagnostic, hint?, span? } }`.
/// - Hot paths (`abi_engine_query_json`, `abi_engine_explain_json`) return raw JSON
///   (`[...]`, `"null"`, or Proof DAG `{version, root, nodes}`) on success to avoid double encoding.

///|
const MAX_HANDLE_ID : Int32 = 2_147_483_647

///|
let engine_handles : Map[Int32, @latticelog.Engine] = Map([])

///|
let next_handle_id : Ref[Int32] = Ref(1)

///|
fn is_blank(s : String) -> Bool {
  for i = 0; i < s.length(); i = i + 1 {
    let c = s.unsafe_get(i)
    if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
      return false
    }
  }
  true
}

///|
fn error_kind_name(kind : @latticelog.ErrorKind) -> String {
  match kind {
    Syntax => "Syntax"
    UnboundVariable => "UnboundVariable"
    StratificationCycle => "StratificationCycle"
    NonMonotoneLatticeRead => "NonMonotoneLatticeRead"
    TypeMismatch => "TypeMismatch"
    UnknownRelation => "UnknownRelation"
    UnknownLattice => "UnknownLattice"
    UnknownFunction => "UnknownFunction"
    DuplicateDeclaration => "DuplicateDeclaration"
    DivisionByZero => "DivisionByZero"
    IntegerOverflow => "IntegerOverflow"
    FloatNonFinite => "FloatNonFinite"
    InvalidJson => "InvalidJson"
    JsonPrecisionError => "JsonPrecisionError"
    DecodeError => "DecodeError"
    InvalidLatticeResult => "InvalidLatticeResult"
    ResourceLimitExceeded => "ResourceLimitExceeded"
    EngineAborted => "EngineAborted"
    ProvenanceDisabled => "ProvenanceDisabled"
    @latticelog.ErrorKind::.. => "Unknown"
  }
}

///|
fn col_type_name(ty : @latticelog.ColType) -> String {
  match ty {
    Int => "Int"
    Float => "Float"
    Bool => "Bool"
    Str => "Str"
    Set => "Set"
    Interval => "Interval"
    Any => "Any"
    @latticelog.ColType::.. => "Unknown"
  }
}

///|
fn lattice_kind_name(lk : @latticelog.LatticeKind) -> String {
  match lk {
    MinInt => "Min<Int>"
    MaxInt => "Max<Int>"
    MinFloat => "Min<Float>"
    MaxFloat => "Max<Float>"
    BoolOr => "BoolOr"
    BoolAnd => "BoolAnd"
    SetUnion => "SetUnion"
    Flat(ty) => "Flat<\{col_type_name(ty)}>"
    Interval => "Interval"
    Custom(name) => "Custom(\{name})"
    @latticelog.LatticeKind::.. => "Unknown"
  }
}

///|
fn err_envelope(e : @latticelog.DatalogError) -> String {
  let err_obj : Map[String, Json] = Map([])
  err_obj["code"] = Json::string(e.code())
  err_obj["kind"] = Json::string(error_kind_name(e.kind()))
  err_obj["message"] = Json::string(e.message())
  err_obj["diagnostic"] = Json::string(e.format_diagnostic())
  match e.hint() {
    Some(h) => err_obj["hint"] = Json::string(h)
    None => ()
  }
  match e.span() {
    Some(sp) => {
      let sp_obj : Map[String, Json] = Map([])
      sp_obj["offset"] = Json::number(sp.offset.to_double())
      sp_obj["length"] = Json::number(sp.length.to_double())
      sp_obj["line"] = Json::number(sp.line.to_double())
      sp_obj["column"] = Json::number(sp.column.to_double())
      err_obj["span"] = Json::object(sp_obj)
    }
    None => ()
  }
  let root : Map[String, Json] = Map([])
  root["ok"] = Json::boolean(false)
  root["error"] = Json::object(err_obj)
  Json::object(root).stringify()
}

///|
fn custom_err_envelope(
  code : String,
  kind : String,
  message : String,
  hint? : String,
) -> String {
  let err_obj : Map[String, Json] = Map([])
  err_obj["code"] = Json::string(code)
  err_obj["kind"] = Json::string(kind)
  err_obj["message"] = Json::string(message)
  let diag = match hint {
    Some(h) => "error[\{code}]: \{message}\n  = hint: \{h}"
    None => "error[\{code}]: \{message}"
  }
  err_obj["diagnostic"] = Json::string(diag)
  match hint {
    Some(h) => err_obj["hint"] = Json::string(h)
    None => ()
  }
  let root : Map[String, Json] = Map([])
  root["ok"] = Json::boolean(false)
  root["error"] = Json::object(err_obj)
  Json::object(root).stringify()
}

///|
fn closed_handle_envelope(handle : Int32) -> String {
  custom_err_envelope(
    "E_CLOSED",
    "EngineClosed",
    "Engine handle \{handle} is closed or invalid",
    hint="Create a new LatticeEngine instance or avoid calling methods after close().",
  )
}

///|
fn alloc_handle(eng : @latticelog.Engine) -> Int32? {
  let cur = next_handle_id.val
  if cur >= MAX_HANDLE_ID {
    return None
  }
  next_handle_id.val = cur + 1
  engine_handles[cur] = eng
  Some(cur)
}

///|
fn stats_to_json(st : @latticelog.RunStats) -> Json {
  let m : Map[String, Json] = Map([])
  m["iterations"] = Json::number(st.iterations().to_double())
  m["totalFacts"] = Json::number(st.total_facts().to_double())
  m["wideningApplied"] = Json::number(st.widening_applied().to_double())
  m["narrowingApplied"] = Json::number(st.narrowing_applied().to_double())
  m["strataEvaluated"] = Json::number(st.strata_evaluated().to_double())
  m["indexEntries"] = Json::number(st.index_entries().to_double())
  m["arenaCells"] = Json::number(st.arena_cells().to_double())
  m["stringBytes"] = Json::number(st.string_bytes().to_double())
  m["proofNodes"] = Json::number(st.proof_nodes().to_double())
  Json::object(m)
}

///|
fn plan_summary_to_json(plan : @latticelog.PlanSummary) -> Json {
  let rels : Array[Json] = Array(capacity=plan.relations.length())
  for r in plan.relations {
    let ro : Map[String, Json] = Map([])
    ro["name"] = Json::string(r.name)
    ro["id"] = Json::number(r.id.to_double())
    let kcs : Array[Json] = Array(capacity=r.key_cols.length())
    for pair in r.key_cols {
      let (col_name, col_ty) = pair
      let co : Map[String, Json] = Map([])
      co["name"] = Json::string(col_name)
      co["type"] = Json::string(col_type_name(col_ty))
      kcs.push(Json::object(co))
    }
    ro["keyCols"] = Json::array(kcs)
    ro["lattice"] = match r.lattice {
      Some((lat_name, lat_kind)) => {
        let lo : Map[String, Json] = Map([])
        lo["name"] = Json::string(lat_name)
        lo["kind"] = Json::string(lattice_kind_name(lat_kind))
        Json::object(lo)
      }
      None => Json::null()
    }
    rels.push(Json::object(ro))
  }
  let strata : Array[Json] = Array(capacity=plan.strata.length())
  for s in plan.strata {
    let so : Map[String, Json] = Map([])
    so["stratum"] = Json::number(s.stratum.to_double())
    let srels : Array[Json] = Array(capacity=s.relations.length())
    for rn in s.relations {
      srels.push(Json::string(rn))
    }
    so["relations"] = Json::array(srels)
    so["isRecursive"] = Json::boolean(s.is_recursive)
    so["ruleCount"] = Json::number(s.rule_count.to_double())
    strata.push(Json::object(so))
  }
  let idxs : Array[Json] = Array(capacity=plan.indexes.length())
  for idx in plan.indexes {
    idxs.push(Json::string(idx))
  }
  let out : Map[String, Json] = Map([])
  out["relations"] = Json::array(rels)
  out["strata"] = Json::array(strata)
  out["ruleCount"] = Json::number(plan.rule_count.to_double())
  out["factCount"] = Json::number(plan.fact_count.to_double())
  out["indexes"] = Json::array(idxs)
  Json::object(out)
}

///|
fn decode_engine_config(
  config_json : String,
) -> @latticelog.EngineConfig raise @latticelog.DatalogError {
  let def = @latticelog.EngineConfig::default()
  if is_blank(config_json) {
    return def
  }
  let parsed = parse_json_preserve(config_json, "EngineConfig")
  let m = match parsed {
    Null => return def
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "EngineConfig must be a JSON object or null",
      )
  }
  let mut max_iterations = def.max_iterations()
  let mut max_facts = def.max_facts()
  let mut max_arena_cells = def.max_arena_cells()
  let mut max_index_entries = def.max_index_entries()
  let mut max_string_bytes = def.max_string_bytes()
  let mut max_proof_nodes = def.max_proof_nodes()
  let mut widen_delay = def.widen_delay()
  let mut narrow_iterations = def.narrow_iterations()
  let mut enable_provenance = def.enable_provenance()
  let thresholds : Array[Int64] = []

  for entry in m {
    let (k, v) = entry
    match k {
      "maxIterations" =>
        max_iterations = decode_exact_i32(v, "EngineConfig.maxIterations", non_negative=true)
      "maxFacts" =>
        max_facts = decode_exact_i32(v, "EngineConfig.maxFacts", non_negative=true)
      "maxArenaCells" =>
        max_arena_cells = decode_exact_i32(v, "EngineConfig.maxArenaCells", non_negative=true)
      "maxIndexEntries" =>
        max_index_entries = decode_exact_i32(v, "EngineConfig.maxIndexEntries", non_negative=true)
      "maxStringBytes" =>
        max_string_bytes = decode_exact_i32(v, "EngineConfig.maxStringBytes", non_negative=true)
      "maxProofNodes" =>
        max_proof_nodes = decode_exact_i32(v, "EngineConfig.maxProofNodes", non_negative=true)
      "widenDelay" =>
        widen_delay = decode_exact_i32(v, "EngineConfig.widenDelay", non_negative=true)
      "narrowIterations" =>
        narrow_iterations = decode_exact_i32(v, "EngineConfig.narrowIterations", non_negative=true)
      "enableProvenance" =>
        match v {
          True => enable_provenance = true
          False => enable_provenance = false
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "EngineConfig.enableProvenance must be a boolean",
            )
        }
      "widenThresholds" =>
        match v {
          Array(xs) =>
            for x in xs {
              thresholds.push(decode_exact_i64(x, "EngineConfig.widenThresholds"))
            }
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "EngineConfig.widenThresholds must be an array of integers or integer strings",
            )
        }
      _ =>
        raise @latticelog.DatalogError::make(
          DecodeError,
          "unknown EngineConfig option `\{k}`",
        )
    }
  }

  @latticelog.EngineConfig::new(
    max_iterations~,
    max_facts~,
    max_arena_cells~,
    max_index_entries~,
    max_string_bytes~,
    max_proof_nodes~,
    widen_delay~,
    enable_provenance~,
    narrow_iterations~,
    widen_thresholds=thresholds,
  )
}

///|
fn decode_int_encoding_str(
  s : String,
  context : String,
) -> @latticelog.JsonIntEncoding raise @latticelog.DatalogError {
  match s {
    "string" => AsString
    "number" => AsNumber
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "invalid intEncoding `\{s}` in \{context} (expected \"string\" or \"number\")",
      )
  }
}

///|
fn decode_query_opts(
  opts_json : String,
) -> (@latticelog.JsonIntEncoding, Map[String, @latticelog.JsonIntEncoding]?) raise @latticelog.DatalogError {
  if is_blank(opts_json) {
    return (AsString, None)
  }
  let parsed = parse_json_preserve(opts_json, "QueryOptions")
  let m = match parsed {
    Null => return (AsString, None)
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "QueryOptions must be a JSON object or null",
      )
  }
  let mut int_enc : @latticelog.JsonIntEncoding = AsString
  let mut col_encs : Map[String, @latticelog.JsonIntEncoding]? = None
  for entry in m {
    let (k, v) = entry
    match k {
      "intEncoding" =>
        match v {
          String(s) =>
            int_enc = decode_int_encoding_str(s, "QueryOptions.intEncoding")
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "QueryOptions.intEncoding must be \"string\" or \"number\"",
            )
        }
      "colEncodings" =>
        match v {
          Null => col_encs = None
          Object(cm) => {
            let map : Map[String, @latticelog.JsonIntEncoding] = Map([])
            for ce in cm {
              let (col_name, enc_v) = ce
              match enc_v {
                String(s) =>
                  map[col_name] = decode_int_encoding_str(
                    s,
                    "QueryOptions.colEncodings.\{col_name}",
                  )
                _ =>
                  raise @latticelog.DatalogError::make(
                    InvalidJson,
                    "QueryOptions.colEncodings.\{col_name} must be \"string\" or \"number\"",
                  )
              }
            }
            col_encs = Some(map)
          }
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "QueryOptions.colEncodings must be an object map",
            )
        }
      _ =>
        raise @latticelog.DatalogError::make(
          DecodeError,
          "unknown QueryOptions field `\{k}`",
        )
    }
  }
  (int_enc, col_encs)
}

///|
/// Returns the underlying `wehhew/latticelog` core version string.
#export_name("abi_version")
pub fn abi_version() -> String {
  @latticelog.version()
}

///|
/// Validates a Datalog program statically (including E006 loop-safety) and
/// returns `{ ok: true, plan }` or `{ ok: false, error }`.
#export_name("abi_validate_program")
pub fn abi_validate_program(dsl : String) -> String {
  let plan = @latticelog.validate_program(dsl) catch {
    e => return err_envelope(e)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["plan"] = plan_summary_to_json(plan)
  Json::object(out).stringify()
}

///|
/// Returns the current number of live engine handles held in the FFI handle table.
#export_name("abi_active_handles")
pub fn abi_active_handles() -> Int32 {
  engine_handles.length()
}

///|
/// Allocates a new `Engine` configured from `config_json` and returns
/// `{ ok: true, handle }` or `{ ok: false, error }`.
#export_name("abi_engine_new")
pub fn abi_engine_new(config_json : String) -> String {
  let cfg = decode_engine_config(config_json) catch {
    e => return err_envelope(e)
  }
  let eng = @latticelog.Engine::new(config=cfg)
  match alloc_handle(eng) {
    Some(h) => {
      let out : Map[String, Json] = Map([])
      out["ok"] = Json::boolean(true)
      out["handle"] = Json::number(h.to_double())
      Json::object(out).stringify()
    }
    None =>
      err_envelope(
        @latticelog.DatalogError::resource_limit("handle_table", MAX_HANDLE_ID),
      )
  }
}

///|
/// Deep-clones an existing `Engine` handle for isolated What-If evaluation and
/// returns `{ ok: true, handle }` or `{ ok: false, error }`.
#export_name("abi_engine_fork")
pub fn abi_engine_fork(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let cloned = eng.fork() catch { e => return err_envelope(e) }
  match alloc_handle(cloned) {
    Some(h) => {
      let out : Map[String, Json] = Map([])
      out["ok"] = Json::boolean(true)
      out["handle"] = Json::number(h.to_double())
      Json::object(out).stringify()
    }
    None =>
      err_envelope(
        @latticelog.DatalogError::resource_limit("handle_table", MAX_HANDLE_ID),
      )
  }
}

///|
/// Releases an engine handle from the handle table (idempotent).
/// Returns `1` if the handle was active and removed, or `0` if already closed/invalid.
#export_name("abi_engine_close")
pub fn abi_engine_close(handle : Int32) -> Int32 {
  if handle <= 0 {
    return 0
  }
  match engine_handles.get(handle) {
    Some(_) => {
      engine_handles.remove(handle)
      1
    }
    None => 0
  }
}

///|
/// Clears derived tables and resets any aborted state while preserving EDB facts.
#export_name("abi_engine_clear_derived")
pub fn abi_engine_clear_derived(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  eng.clear_derived()
  "{\"ok\":true}"
}

///|
/// Fully resets an engine (clears EDB facts, derived facts, proofs, and aborted state)
/// while keeping the loaded program schema/rules and configuration.
#export_name("abi_engine_reset")
pub fn abi_engine_reset(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  eng.reset()
  "{\"ok\":true}"
}

///|
/// Returns `{ ok: true, aborted: bool }` indicating whether the engine is locked
/// after a runtime error.
#export_name("abi_engine_is_aborted")
pub fn abi_engine_is_aborted(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["aborted"] = Json::boolean(eng.is_aborted())
  Json::object(out).stringify()
}

///|
/// Returns `{ ok: true, stats }` with the latest execution telemetry snapshot.
#export_name("abi_engine_stats")
pub fn abi_engine_stats(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["stats"] = stats_to_json(eng.stats())
  Json::object(out).stringify()
}

///|
/// Returns `{ ok: true, plan }` describing compiled relations, strata, and indexes.
#export_name("abi_engine_explain_plan")
pub fn abi_engine_explain_plan(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["plan"] = plan_summary_to_json(eng.explain_plan())
  Json::object(out).stringify()
}

///|
/// Parses, checks, compiles, and loads a Datalog program into the engine handle.
#export_name("abi_engine_load_program")
pub fn abi_engine_load_program(handle : Int32, dsl : String) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  eng.load_program(dsl) catch {
    e => return err_envelope(e)
  }
  "{\"ok\":true}"
}

///|
/// Ingests structured JSON rows (`[{...}]` or `[[...]]`) into relation `rel`.
/// `strict_keys` is `1` for strict key validation and `0` to ignore extra object keys.
#export_name("abi_engine_load_json_rows")
pub fn abi_engine_load_json_rows(
  handle : Int32,
  rel : String,
  rows_json : String,
  strict_keys : Int32,
) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let n = eng.load_json_str_rows(rel, rows_json, strict_keys=strict_keys != 0) catch {
    e => return err_envelope(e)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["inserted"] = Json::number(n.to_double())
  Json::object(out).stringify()
}

///|
/// Selectively shreds an arbitrary nested JSON document into Datalog tables using `spec_json`.
#export_name("abi_engine_load_json_shred")
pub fn abi_engine_load_json_shred(
  handle : Int32,
  data_json : String,
  spec_json : String,
) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let spec = decode_shred_spec_json(spec_json) catch {
    e => return err_envelope(e)
  }
  let n = eng.load_json_str_shred(data_json, spec) catch {
    e => return err_envelope(e)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["inserted"] = Json::number(n.to_double())
  Json::object(out).stringify()
}

///|
/// Loads a lossless 4-table JSON document graph (`<prefix>JNode`, `JField`, `JElem`, `JPrim`)
/// and returns `{ ok: true, rootId: "<Int64 string>" }`.
#export_name("abi_engine_load_json_doc")
pub fn abi_engine_load_json_doc(
  handle : Int32,
  doc_json : String,
  prefix : String,
  max_depth : Int32,
) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let root_id = eng.load_json_str_doc(doc_json, prefix~, max_depth~) catch {
    e => return err_envelope(e)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["rootId"] = Json::string(root_id.to_string())
  Json::object(out).stringify()
}

///|
/// Retracts an EDB fact by primary key JSON (`[...]` or `{...}`) from relation `rel`.
/// `strict_keys` is `1` for strict key validation and `0` to ignore extra object keys.
#export_name("abi_engine_retract_key_json")
pub fn abi_engine_retract_key_json(
  handle : Int32,
  rel : String,
  key_json : String,
  strict_keys : Int32,
) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let retracted = eng.retract_key_json_str(
    rel,
    key_json,
    strict_keys=strict_keys != 0,
  ) catch {
    e => return err_envelope(e)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["retracted"] = Json::boolean(retracted)
  Json::object(out).stringify()
}

///|
/// Evaluates the loaded Datalog program to its least fixed point and returns
/// `{ ok: true, stats }` or `{ ok: false, error }`.
#export_name("abi_engine_run")
pub fn abi_engine_run(handle : Int32) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let st = eng.run() catch { e => return err_envelope(e) }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["stats"] = stats_to_json(st)
  Json::object(out).stringify()
}

///|
/// Hot-path query returning a raw JSON array `[...]` on success, or
/// `{ ok: false, error }` on failure. Supports `intEncoding` and `colEncodings`.
#export_name("abi_engine_query_json")
pub fn abi_engine_query_json(
  handle : Int32,
  rel : String,
  opts_json : String,
) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let (int_encoding, col_encodings) = decode_query_opts(opts_json) catch {
    e => return err_envelope(e)
  }
  let rows = eng.query_json(rel, int_encoding~, col_encodings?) catch {
    e => return err_envelope(e)
  }
  rows.stringify()
}

///|
/// Exports a flat deduplicated JSON Why-Provenance DAG for a primary key.
/// Returns `"null"` when the tuple is absent, raw Proof DAG JSON when found,
/// or `{ ok: false, error }` on error (e.g. `E019` when provenance is disabled).
#export_name("abi_engine_explain_json")
pub fn abi_engine_explain_json(
  handle : Int32,
  rel : String,
  key_json : String,
  strict_keys : Int32,
) -> String {
  let eng = match engine_handles.get(handle) {
    Some(e) => e
    None => return closed_handle_envelope(handle)
  }
  let dag_opt = eng.explain_json_str(
    rel,
    key_json,
    strict_keys=strict_keys != 0,
  ) catch {
    e => return err_envelope(e)
  }
  match dag_opt {
    Some(dag) => dag.stringify()
    None => "null"
  }
}
