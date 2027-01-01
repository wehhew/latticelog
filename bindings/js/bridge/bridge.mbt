///|
/// Monotonic Int32 handle-table foreign_library bridge (`wehhew/latticelog_js_bridge`)
/// exposing all 23 `#export_name("ll_...")` primitives for JS ESM and Wasm-GC.

///|
priv struct EngineSlot {
  eng : @latticelog.Engine
  enable_provenance : Bool
  max_arena_cells : Int32
  mut schemas : Map[String, @latticelog.RelSchema]
}

///|
let handles : Map[Int32, EngineSlot] = Map([])

///|
/// Starts strictly at 1 (never 0) so Wasm-GC `ToInt32(undefined) == 0` can never hit a live handle.
let next_handle : Ref[Int32] = Ref(1)

///|
const MAX_HANDLE_ID : Int32 = 2_147_483_647

///|
fn ok_json(fields : Array[(String, Json)]) -> String {
  let m : Map[String, Json] = Map([])
  m["ok"] = Json::boolean(true)
  for kv in fields {
    m[kv.0] = kv.1
  }
  Json::object(m).stringify()
}

///|
/// Manually encodes `DatalogError` (`pub suberror`) without calling `ToJson::to_json(err)`,
/// sanitizing all string fields against lone UTF-16 surrogates.
fn make_err_json(e : @latticelog.DatalogError) -> String {
  let m : Map[String, Json] = Map([])
  m["ok"] = Json::boolean(false)
  m["code"] = Json::string(e.code())
  m["kind"] = ToJson::to_json(e.kind())
  m["message"] = safe_json_string(e.message())
  m["diagnostic"] = safe_json_string(e.format_diagnostic())
  if e.span() is Some(sp) {
    m["span"] = ToJson::to_json(sp)
  }
  if e.source() is Some(src) {
    m["source"] = safe_json_string(src)
  }
  if e.hint() is Some(h) {
    m["hint"] = safe_json_string(h)
  }
  Json::object(m).stringify()
}

///|
fn make_disposed_json() -> String {
  let m : Map[String, Json] = Map([])
  m["ok"] = Json::boolean(false)
  m["code"] = Json::string("E_DISPOSED")
  m["kind"] = Json::string("EngineDisposed")
  m["message"] = Json::string("engine handle is invalid or already disposed")
  m["diagnostic"] = Json::string(
    "error[E_DISPOSED]: engine handle is invalid or already disposed",
  )
  Json::object(m).stringify()
}

///|
fn run_stats_to_json(st : @latticelog.RunStats) -> Json {
  let m : Map[String, Json] = Map([])
  m["iterations"] = Json::number(st.iterations().to_double())
  m["strata_evaluated"] = Json::number(st.strata_evaluated().to_double())
  m["total_facts"] = Json::number(st.total_facts().to_double())
  m["arena_cells"] = Json::number(st.arena_cells().to_double())
  m["index_entries"] = Json::number(st.index_entries().to_double())
  m["string_bytes"] = Json::number(st.string_bytes().to_double())
  m["proof_nodes"] = Json::number(st.proof_nodes().to_double())
  m["widening_applied"] = Json::number(st.widening_applied().to_double())
  m["narrowing_applied"] = Json::number(st.narrowing_applied().to_double())
  Json::object(m)
}

///|
fn alloc_handle_slot(slot : EngineSlot) -> Int32 raise @latticelog.DatalogError {
  if next_handle.val >= MAX_HANDLE_ID {
    raise @latticelog.DatalogError::resource_limit(
      "engine handle space exhausted",
      MAX_HANDLE_ID,
    )
  }
  let h = next_handle.val
  next_handle.val = h + 1
  handles[h] = slot
  h
}

///|
fn refresh_slot_schemas(slot : EngineSlot) -> Unit {
  let plan = slot.eng.explain_plan()
  let m : Map[String, @latticelog.RelSchema] = Map(
    [],
    capacity=plan.relations.length(),
  )
  for sch in plan.relations {
    m[sch.name] = sch
  }
  slot.schemas = m
}

///|
fn clone_schemas(
  src : Map[String, @latticelog.RelSchema],
) -> Map[String, @latticelog.RelSchema] {
  let dst : Map[String, @latticelog.RelSchema] = Map(
    [],
    capacity=src.length(),
  )
  src.each((k, v) => dst[k] = v)
  dst
}

///|
fn parse_engine_config(
  config_json : String,
) -> (@latticelog.EngineConfig, Bool, Int32) raise @latticelog.DatalogError {
  let def = @latticelog.EngineConfig::default()
  if config_json.trim().length() == 0 {
    return (def, def.enable_provenance(), def.max_arena_cells())
  }
  let parsed = parse_json_strict(config_json)
  guard parsed is Object(obj) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "EngineConfig must be a JSON object",
    )
  }
  check_strict_keys_map(
    obj,
    [
      "maxIterations", "maxFacts", "maxArenaCells", "maxIndexEntries", "maxStringBytes",
      "maxProofNodes", "widenDelay", "narrowIterations", "enableProvenance", "widenThresholds",
    ],
    "EngineConfig",
  )
  let max_iterations = match obj.get("maxIterations") {
    None => def.max_iterations()
    Some(v) => parse_nonneg_int32_json(v, "maxIterations")
  }
  let max_facts = match obj.get("maxFacts") {
    None => def.max_facts()
    Some(v) => parse_nonneg_int32_json(v, "maxFacts")
  }
  let max_arena_cells = match obj.get("maxArenaCells") {
    None => def.max_arena_cells()
    Some(v) => parse_nonneg_int32_json(v, "maxArenaCells")
  }
  let max_index_entries = match obj.get("maxIndexEntries") {
    None => def.max_index_entries()
    Some(v) => parse_nonneg_int32_json(v, "maxIndexEntries")
  }
  let max_string_bytes = match obj.get("maxStringBytes") {
    None => def.max_string_bytes()
    Some(v) => parse_nonneg_int32_json(v, "maxStringBytes")
  }
  let max_proof_nodes = match obj.get("maxProofNodes") {
    None => def.max_proof_nodes()
    Some(v) => parse_nonneg_int32_json(v, "maxProofNodes")
  }
  let widen_delay = match obj.get("widenDelay") {
    None => def.widen_delay()
    Some(v) => parse_nonneg_int32_json(v, "widenDelay")
  }
  let narrow_iterations = match obj.get("narrowIterations") {
    None => def.narrow_iterations()
    Some(v) => parse_nonneg_int32_json(v, "narrowIterations")
  }
  let enable_provenance = match obj.get("enableProvenance") {
    None => def.enable_provenance()
    Some(True) => true
    Some(False) => false
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "config field `enableProvenance` must be a boolean",
      )
  }
  let widen_thresholds : Array[Int64] = []
  match obj.get("widenThresholds") {
    None => ()
    Some(Array(arr)) =>
      for item in arr {
        match item {
          Number(d, repr=Some(raw)) => {
            if raw_has_frac_or_exp(raw) {
              raise @latticelog.DatalogError::make(
                JsonPrecisionError,
                "widenThresholds entry `\{truncate_msg(raw, 64)}` must be an exact Int64",
              )
            }
            ignore(canon_float(d))
            widen_thresholds.push(parse_rfc8259_exact_i64(raw))
          }
          Number(d, repr=None) => {
            let cf = canon_float(d)
            if cf != cf.trunc() ||
              cf < MIN_SAFE_JSON_F64 ||
              cf > MAX_SAFE_JSON_F64 {
              raise @latticelog.DatalogError::make(
                JsonPrecisionError,
                "widenThresholds entry \{d} must be an exact Int64",
              )
            }
            widen_thresholds.push(cf.to_int64())
          }
          String(s) => widen_thresholds.push(parse_strict_decimal_i64_str(s))
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "widenThresholds entries must be exact integers or decimal strings",
            )
        }
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "config field `widenThresholds` must be an array",
      )
  }
  let cfg = @latticelog.EngineConfig::new(
    max_iterations~,
    max_facts~,
    max_arena_cells~,
    max_index_entries~,
    max_string_bytes~,
    max_proof_nodes~,
    widen_delay~,
    enable_provenance~,
    narrow_iterations~,
    widen_thresholds~,
  )
  (cfg, enable_provenance, max_arena_cells)
}

///|
fn parse_col_encoding_str(s : String) -> ColEncoding raise @latticelog.DatalogError {
  match s {
    "number" => EncNumber
    "string" => EncString
    "tagged" => EncTagged
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "invalid intEncoding `\{s}` (expected `number`, `string`, or `tagged`)",
      )
  }
}

///|
/// Returns the underlying `wehhew/latticelog` core engine version string.
#export_name("ll_version")
pub fn ll_version() -> String {
  @latticelog.version()
}

///|
fn parse_validate_options(
  options_json : String,
) -> (Array[String], Array[(String, Int32, Bool)]) raise @latticelog.DatalogError {
  let custom_lattices : Array[String] = []
  let custom_fns : Array[(String, Int32, Bool)] = []
  if options_json.trim().length() == 0 {
    return (custom_lattices, custom_fns)
  }
  let parsed = parse_json_strict(options_json)
  guard parsed is Object(obj) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "ValidateProgramOptions must be a JSON object",
    )
  }
  check_strict_keys_map(
    obj,
    ["customLattices", "customFns"],
    "ValidateProgramOptions",
  )
  match obj.get("customLattices") {
    None => ()
    Some(Array(arr)) =>
      for item in arr {
        guard item is String(name) else {
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "customLattices entries must be strings",
          )
        }
        custom_lattices.push(name)
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ValidateProgramOptions field `customLattices` must be an array of strings",
      )
  }
  match obj.get("customFns") {
    None => ()
    Some(Array(arr)) =>
      for item in arr {
        guard item is Object(fn_obj) else {
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "customFns entries must be JSON objects",
          )
        }
        check_strict_keys_map(
          fn_obj,
          ["name", "arity", "isMonotone"],
          "CustomFnSpec",
        )
        let name = match fn_obj.get("name") {
          Some(String(s)) => s
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "CustomFnSpec field `name` must be a string",
            )
        }
        let arity = match fn_obj.get("arity") {
          Some(v) =>
            parse_nonneg_int32_json(v, "arity") catch {
              e =>
                raise @latticelog.DatalogError::make(
                  e.kind(),
                  "CustomFnSpec field `arity` must be a non-negative Int32",
                )
            }
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "CustomFnSpec missing required field `arity`",
            )
        }
        let is_monotone = match fn_obj.get("isMonotone") {
          Some(True) => true
          Some(False) => false
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "CustomFnSpec field `isMonotone` must be a boolean",
            )
        }
        custom_fns.push((name, arity, is_monotone))
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ValidateProgramOptions field `customFns` must be an array",
      )
  }
  (custom_lattices, custom_fns)
}

///|
/// Statically lexes, parses, typechecks, and E006-validates a Lattice Datalog program.
#export_name("ll_validate_program")
pub fn ll_validate_program(src : String) -> String {
  try {
    let plan = @latticelog.validate_program(src)
    ok_json([("plan", ToJson::to_json(plan))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Statically validates a Lattice Datalog program with declared custom lattices and custom functions.
#export_name("ll_validate_program_with")
pub fn ll_validate_program_with(src : String, options_json : String) -> String {
  try {
    let (custom_lattices, custom_fns) = parse_validate_options(options_json)
    let plan = @latticelog.validate_program_with(
      src,
      custom_lattices~,
      custom_fns~,
    )
    ok_json([("plan", ToJson::to_json(plan))])
  } catch {
    e => make_err_json(e)
  }
}

///|
fn encode_diagnostic_item(e : @latticelog.DatalogError) -> Json {
  let m : Map[String, Json] = Map([])
  m["code"] = Json::string(e.code())
  m["kind"] = ToJson::to_json(e.kind())
  m["message"] = safe_json_string(e.message())
  m["diagnostic"] = safe_json_string(e.format_diagnostic())
  if e.span() is Some(sp) {
    m["span"] = ToJson::to_json(sp)
  }
  if e.source() is Some(src) {
    m["source"] = safe_json_string(src)
  }
  if e.hint() is Some(h) {
    m["hint"] = safe_json_string(h)
  }
  Json::object(m)
}

///|
fn encode_rel_decl_span(ds : @latticelog.RelDeclSpan) -> Json {
  let m : Map[String, Json] = Map([])
  m["name"] = safe_json_string(ds.name)
  m["is_lattice"] = Json::boolean(ds.is_lattice)
  m["span"] = ToJson::to_json(ds.span)
  m["name_span"] = ToJson::to_json(ds.name_span)
  Json::object(m)
}

///|
/// Statically validates a Lattice Datalog program and returns all diagnostics,
/// optional `plan`, and relation declaration spans (`decl_spans`) without
/// throwing on program errors.
#export_name("ll_validate_program_diagnostics")
pub fn ll_validate_program_diagnostics(
  src : String,
  options_json : String,
) -> String {
  try {
    let (custom_lattices, custom_fns) = parse_validate_options(options_json)
    let report = @latticelog.validate_program_diagnostics(
      src,
      custom_lattices~,
      custom_fns~,
    )
    let diags : Array[Json] = Array(capacity=report.diagnostics.length())
    for d in report.diagnostics {
      diags.push(encode_diagnostic_item(d))
    }
    let decl_spans : Array[Json] = Array(capacity=report.decl_spans.length())
    for ds in report.decl_spans {
      decl_spans.push(encode_rel_decl_span(ds))
    }
    let fields : Array[(String, Json)] = [
      ("diagnostics", Json::array(diags)),
      ("decl_spans", Json::array(decl_spans)),
    ]
    match report.plan {
      Some(p) => fields.push(("plan", ToJson::to_json(p)))
      None => ()
    }
    ok_json(fields)
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Allocates a new `Engine` with strictly validated `EngineConfig` JSON and returns its handle.
#export_name("ll_engine_new")
pub fn ll_engine_new(config_json : String) -> String {
  try {
    let (cfg, enable_provenance, max_arena_cells) = parse_engine_config(
      config_json,
    )
    let eng = @latticelog.Engine::new(config=cfg)
    let h = alloc_handle_slot({
      eng,
      enable_provenance,
      max_arena_cells,
      schemas: Map([]),
    })
    ok_json([("handle", Json::number(h.to_double()))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Idempotently releases an engine handle from the bridge handle table.
#export_name("ll_engine_dispose")
pub fn ll_engine_dispose(handle : Int32) -> Unit {
  handles.remove(handle)
}

///|
/// Loads a Lattice Datalog program into the engine identified by `handle`.
#export_name("ll_engine_load_program")
pub fn ll_engine_load_program(handle : Int32, src : String) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    slot.eng.load_program(src)
    refresh_slot_schemas(slot)
    ok_json([])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Atomically inserts a single positional-array or named-object tuple into `rel`.
#export_name("ll_engine_add_fact")
pub fn ll_engine_add_fact(
  handle : Int32,
  rel : String,
  tuple_json : String,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.load_json_rows(rel, Json::array([])))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let parsed = parse_json_strict(tuple_json)
    let budget = new_node_budget(slot.max_arena_cells)
    let norm = normalize_row_for_schema(sch, parsed, false, true, budget)
    let n = slot.eng.load_json_rows(rel, Json::array([norm]), strict_keys=true)
    ok_json([("added", Json::boolean(n > 0))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Atomically inserts a batch of positional-array or named-object tuples into `rel`.
#export_name("ll_engine_add_facts")
pub fn ll_engine_add_facts(
  handle : Int32,
  rel : String,
  tuples_json : String,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.load_json_rows(rel, Json::array([])))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let parsed = parse_json_strict(tuples_json)
    guard parsed is Array(items) else {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "addFacts expects top-level JSON array",
      )
    }
    let budget = new_node_budget(slot.max_arena_cells)
    let norm_rows : Array[Json] = Array(capacity=items.length())
    for item in items {
      norm_rows.push(normalize_row_for_schema(sch, item, false, true, budget))
    }
    let n = slot.eng.load_json_rows(
      rel,
      Json::array(norm_rows),
      strict_keys=true,
    )
    ok_json([("added", Json::number(n.to_double()))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Atomically loads structured JSON object rows into `rel` with strict numeric validation.
#export_name("ll_engine_load_json_rows")
pub fn ll_engine_load_json_rows(
  handle : Int32,
  rel : String,
  rows_json : String,
  strict_keys : Bool,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.load_json_rows(rel, Json::array([])))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let parsed = parse_json_strict(rows_json)
    guard parsed is Array(items) else {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "loadJsonRows expects top-level JSON array",
      )
    }
    let budget = new_node_budget(slot.max_arena_cells)
    let norm_rows : Array[Json] = Array(capacity=items.length())
    for item in items {
      guard item is Object(_) else {
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "each row for `\{sch.name}` must be a JSON object",
        )
      }
      norm_rows.push(
        normalize_row_for_schema(sch, item, true, strict_keys, budget),
      )
    }
    let n = slot.eng.load_json_rows(
      rel,
      Json::array(norm_rows),
      strict_keys=true,
    )
    ok_json([("added", Json::number(n.to_double()))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Selectively shreds a nested JSON document into Datalog relations using `spec_json`.
#export_name("ll_engine_load_json_shred")
pub fn ll_engine_load_json_shred(
  handle : Int32,
  data_json : String,
  spec_json : String,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    let val_budget = new_node_budget(slot.max_arena_cells)
    let spec_j = parse_json_strict(spec_json)
    let spec = decode_shred_spec_json(spec_j, val_budget)
    let data = parse_json_strict(data_json)
    let n = slot.eng.load_json_shred(data, spec)
    ok_json([("added", Json::number(n.to_double()))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Losslessly ingests an arbitrary JSON document into the 4-table document graph.
#export_name("ll_engine_load_json_doc")
pub fn ll_engine_load_json_doc(
  handle : Int32,
  data_json : String,
  prefix : String,
  max_depth : Int32,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    if max_depth <= 0 {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "loadJsonDoc `maxDepth` must be >= 1",
      )
    }
    let root_id = slot.eng.load_json_str_doc(data_json, prefix~, max_depth~)
    refresh_slot_schemas(slot)
    ok_json([("root_id", Json::string(root_id.to_string()))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Retracts an exact EDB tuple from `rel`. Allowed even when the engine is aborted.
#export_name("ll_engine_retract")
pub fn ll_engine_retract(
  handle : Int32,
  rel : String,
  tuple_json : String,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.retract(rel, []))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let parsed = parse_json_strict(tuple_json)
    let budget = new_node_budget(slot.max_arena_cells)
    let vals = decode_full_tuple_values(sch, parsed, budget)
    let removed = slot.eng.retract(rel, vals)
    ok_json([("retracted", Json::boolean(removed))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Retracts EDB facts matching a primary key from `rel`. Allowed even when the engine is aborted.
#export_name("ll_engine_retract_key")
pub fn ll_engine_retract_key(
  handle : Int32,
  rel : String,
  key_json : String,
  strict_keys : Bool,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.retract_key(rel, []))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let parsed = parse_json_strict(key_json)
    let budget = new_node_budget(slot.max_arena_cells)
    let key_vals = decode_key_tuple_values(sch, parsed, strict_keys, budget)
    let removed = slot.eng.retract_key(rel, key_vals)
    ok_json([("retracted", Json::boolean(removed))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Runs semi-naive monotone fixed-point evaluation to convergence and returns `RunStats`.
#export_name("ll_engine_run")
pub fn ll_engine_run(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    let st = slot.eng.run()
    ok_json([("stats", run_stats_to_json(st))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Queries all live rows of `rel` with per-column `number`, `string`, or `tagged` integer/float encoding.
#export_name("ll_engine_query")
pub fn ll_engine_query(
  handle : Int32,
  rel : String,
  int_encoding : String,
  col_encodings_json : String,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    let default_enc = parse_col_encoding_str(int_encoding)
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.query_json(rel))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let col_names = schema_all_col_names(sch)
    let name_to_idx : Map[String, Int32] = Map([])
    for i = 0; i < col_names.length(); i = i + 1 {
      name_to_idx[col_names[i]] = i
    }
    let col_encs : FixedArray[ColEncoding] = FixedArray::make(
      col_names.length(),
      default_enc,
    )
    if col_encodings_json.trim().length() > 0 {
      let ce_parsed = parse_json_strict(col_encodings_json)
      guard ce_parsed is Object(ce_obj) else {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "colEncodings must be a JSON object",
        )
      }
      let mut min_bad : String? = None
      let valid_pairs : Array[(Int32, ColEncoding)] = []
      let mut bad_enc_err : @latticelog.DatalogError? = None
      ce_obj.each((k, v) => {
        match name_to_idx.get(k) {
          Some(ci) =>
            match v {
              String(es) =>
                try {
                  valid_pairs.push((ci, parse_col_encoding_str(es)))
                } catch {
                  err =>
                    if bad_enc_err is None {
                      bad_enc_err = Some(err)
                    }
                }
              _ =>
                if bad_enc_err is None {
                  bad_enc_err = Some(
                    @latticelog.DatalogError::make(
                      DecodeError,
                      "colEncodings entry for `\{k}` must be a string",
                    ),
                  )
                }
            }
          None =>
            match min_bad {
              None => min_bad = Some(k)
              Some(cur) =>
                if k.lexical_compare(cur) < 0 {
                  min_bad = Some(k)
                }
            }
        }
      })
      if min_bad is Some(bk) {
        let hint = match suggest_closest(bk, col_names) {
          Some(sug) => Some("did you mean `\{sug}`?")
          None => None
        }
        raise @latticelog.DatalogError::make(
          DecodeError,
          "unknown column `\{bk}` in `colEncodings` for relation `\{sch.name}`",
          hint?,
        )
      }
      if bad_enc_err is Some(err) {
        raise err
      }
      for pair in valid_pairs {
        col_encs[pair.0] = pair.1
      }
    }
    let mut uses_tagged = false
    for i = 0; i < col_encs.length(); i = i + 1 {
      if col_encs[i] is EncTagged {
        uses_tagged = true
        break
      }
    }
    if !uses_tagged {
      let base_enc : @latticelog.JsonIntEncoding = match default_enc {
        EncNumber => AsNumber
        _ => AsString
      }
      let cmap : Map[String, @latticelog.JsonIntEncoding] = Map([])
      for i = 0; i < col_names.length(); i = i + 1 {
        cmap[col_names[i]] = match col_encs[i] {
          EncNumber => AsNumber
          _ => AsString
        }
      }
      let rows_j = slot.eng.query_json(
        rel,
        int_encoding=base_enc,
        col_encodings=cmap,
      )
      return ok_json([("rows", rows_j)])
    }
    let budget = new_node_budget(slot.max_arena_cells)
    let rows_out : Array[Json] = []
    let any_tag_flags : FixedArray[Bool] = FixedArray::makei(
      col_names.length(),
      c => col_needs_any_float_tag(sch, c),
    )
    slot.eng.query_rows(rel, rv => {
      let obj : Map[String, Json] = Map([])
      for c = 0; c < col_names.length(); c = c + 1 {
        let v = rv.get_value(c)
        obj[col_names[c]] = encode_value_for_col(
          v,
          col_encs[c],
          any_tag_flags[c],
          budget,
        )
      }
      rows_out.push(Json::object(obj))
    })
    ok_json([("rows", Json::array(rows_out))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Exports the flat Why-Provenance Proof DAG JSON for a primary key in `rel` (or `null` if absent).
#export_name("ll_engine_explain")
pub fn ll_engine_explain(
  handle : Int32,
  rel : String,
  key_json : String,
  strict_keys : Bool,
) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    if !slot.enable_provenance {
      raise @latticelog.DatalogError::make(
        ProvenanceDisabled,
        "provenance tracking is disabled; construct Engine with `enableProvenance: true`",
      )
    }
    let sch = match slot.schemas.get(rel) {
      Some(s) => s
      None => {
        ignore(slot.eng.explain(rel, []))
        raise @latticelog.DatalogError::make(
          UnknownRelation,
          "unknown relation `\{rel}`",
        )
      }
    }
    let parsed = parse_json_strict(key_json)
    let budget = new_node_budget(slot.max_arena_cells)
    let key_vals = decode_key_tuple_values(sch, parsed, strict_keys, budget)
    let proof_j = match slot.eng.explain(rel, key_vals) {
      Some(p) => p
      None => Json::null()
    }
    ok_json([("proof", proof_j)])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Forks an isolated deep copy of the engine for What-If simulation and returns the new handle.
#export_name("ll_engine_fork")
pub fn ll_engine_fork(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  try {
    if slot.eng.is_aborted() {
      raise @latticelog.DatalogError::engine_aborted()
    }
    if next_handle.val >= MAX_HANDLE_ID {
      raise @latticelog.DatalogError::resource_limit(
        "engine handle space exhausted",
        MAX_HANDLE_ID,
      )
    }
    let child = slot.eng.fork()
    let new_h = alloc_handle_slot({
      eng: child,
      enable_provenance: slot.enable_provenance,
      max_arena_cells: slot.max_arena_cells,
      schemas: clone_schemas(slot.schemas),
    })
    ok_json([("handle", Json::number(new_h.to_double()))])
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Clears all derived IDB facts and clears any aborted state while preserving EDB facts and program.
#export_name("ll_engine_clear_derived")
pub fn ll_engine_clear_derived(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  slot.eng.clear_derived()
  ok_json([])
}

///|
/// Resets all loaded program schemas/rules, EDB/IDB facts, proof arena, and aborted state.
#export_name("ll_engine_reset")
pub fn ll_engine_reset(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  slot.eng.reset()
  slot.schemas = Map([])
  ok_json([])
}

///|
/// Returns the latest `RunStats` snapshot for the engine. Allowed even when aborted.
#export_name("ll_engine_stats")
pub fn ll_engine_stats(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  ok_json([("stats", run_stats_to_json(slot.eng.stats()))])
}

///|
/// Returns the compiled `PlanSummary` for the engine. Allowed even when aborted.
#export_name("ll_engine_explain_plan")
pub fn ll_engine_explain_plan(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  ok_json([("plan", ToJson::to_json(slot.eng.explain_plan()))])
}

///|
/// Reports whether the engine is currently in the aborted state.
#export_name("ll_engine_is_aborted")
pub fn ll_engine_is_aborted(handle : Int32) -> String {
  guard handles.get(handle) is Some(slot) else { return make_disposed_json() }
  ok_json([("aborted", Json::boolean(slot.eng.is_aborted()))])
}
