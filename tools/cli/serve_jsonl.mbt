///|
/// Persistent line-delimited JSON-RPC (`serve-jsonl`) engine pool for `wehhew/latticelog_cli`.

///|
const MAX_CLI_HANDLES : Int32 = 4096

///|
const MAX_CLI_HANDLE_ID : Int32 = 2_147_483_647

///|
priv struct CliEngineSlot {
  eng : @latticelog.Engine
  max_arena_cells : Int32
}

///|
priv struct CliHandlePool {
  mut next_id : Int32
  slots : Map[Int32, CliEngineSlot]
}

///|
fn CliHandlePool::new() -> CliHandlePool {
  { next_id: 1, slots: Map([]) }
}

///|
fn rpc_ok(id : Json, result : Json) -> Json {
  j_obj([("id", id), ("ok", j_bool(true)), ("result", result)])
}

///|
fn rpc_err_datalog(id : Json, err : @latticelog.DatalogError) -> Json {
  j_obj([("id", id), ("ok", j_bool(false)), ("error", error_to_json(err))])
}

///|
fn rpc_err_msg(id : Json, code : String, kind : String, msg : String) -> Json {
  j_obj([
    ("id", id),
    ("ok", j_bool(false)),
    (
      "error",
      j_obj([
        ("code", j_str(code)),
        ("kind", j_str(kind)),
        ("message", j_str(msg)),
        ("diagnostic", j_str("error[\{code}]: \{msg}")),
      ]),
    ),
  ])
}

///|
fn find_rel_schema(
  eng : @latticelog.Engine,
  rel : String,
) -> @latticelog.RelSchema raise @latticelog.DatalogError {
  let summary = eng.explain_plan()
  for sch in summary.relations {
    if sch.name == rel {
      return sch
    }
  }
  raise @latticelog.DatalogError::make(
    UnknownRelation,
    "unknown relation `\{rel}`",
  )
}

///|
fn get_opt_field(
  obj : Map[String, Json],
  snake : String,
  camel : String,
) -> Json? {
  match obj.get(snake) {
    Some(v) => Some(v)
    None => obj.get(camel)
  }
}

///|
fn get_opt_bool_param(
  params : Map[String, Json],
  snake : String,
  camel : String,
  default_val : Bool,
) -> Bool raise @latticelog.DatalogError {
  match get_opt_field(params, snake, camel) {
    None | Some(Null) => default_val
    Some(True) => true
    Some(False) => false
    Some(_) =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "`\{snake}` must be a boolean",
      )
  }
}

///|
fn get_opt_str_param(
  params : Map[String, Json],
  snake : String,
  camel : String,
  default_val : String,
) -> String raise @latticelog.DatalogError {
  match get_opt_field(params, snake, camel) {
    None | Some(Null) => default_val
    Some(String(s)) => s
    Some(_) =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "`\{snake}` must be a string",
      )
  }
}

///|
fn ensure_not_aborted(
  eng : @latticelog.Engine,
) -> Unit raise @latticelog.DatalogError {
  if eng.is_aborted() {
    raise @latticelog.DatalogError::make(
      EngineAborted,
      "engine is in aborted state; call reset() before further operations",
    )
  }
}

///|
fn parse_cli_engine_config(
  cfg_opt : Json?,
) -> (@latticelog.EngineConfig, Int32) raise @latticelog.DatalogError {
  let def = @latticelog.EngineConfig::default()
  let obj = match cfg_opt {
    None | Some(Null) => return (def, def.max_arena_cells())
    Some(Object(m)) => m
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "`config` must be a JSON object",
      )
  }
  check_strict_keys_map(
    obj,
    [
      "max_iterations", "maxIterations", "max_facts", "maxFacts", "max_arena_cells",
      "maxArenaCells", "max_index_entries", "maxIndexEntries", "max_string_bytes",
      "maxStringBytes", "max_proof_nodes", "maxProofNodes", "widen_delay", "widenDelay",
      "narrow_iterations", "narrowIterations", "enable_provenance", "enableProvenance",
      "max_join_steps", "maxJoinSteps",
    ],
    "EngineConfig",
  )
  let max_iterations = match
    get_opt_field(obj, "max_iterations", "maxIterations") {
    None => def.max_iterations()
    Some(v) => parse_nonneg_int32_json(v, "max_iterations")
  }
  let max_facts = match get_opt_field(obj, "max_facts", "maxFacts") {
    None => def.max_facts()
    Some(v) => parse_nonneg_int32_json(v, "max_facts")
  }
  let max_arena_cells = match
    get_opt_field(obj, "max_arena_cells", "maxArenaCells") {
    None => def.max_arena_cells()
    Some(v) => parse_nonneg_int32_json(v, "max_arena_cells")
  }
  let max_index_entries = match
    get_opt_field(obj, "max_index_entries", "maxIndexEntries") {
    None => def.max_index_entries()
    Some(v) => parse_nonneg_int32_json(v, "max_index_entries")
  }
  let max_string_bytes = match
    get_opt_field(obj, "max_string_bytes", "maxStringBytes") {
    None => def.max_string_bytes()
    Some(v) => parse_nonneg_int32_json(v, "max_string_bytes")
  }
  let max_proof_nodes = match
    get_opt_field(obj, "max_proof_nodes", "maxProofNodes") {
    None => def.max_proof_nodes()
    Some(v) => parse_nonneg_int32_json(v, "max_proof_nodes")
  }
  let widen_delay = match get_opt_field(obj, "widen_delay", "widenDelay") {
    None => def.widen_delay()
    Some(v) => parse_nonneg_int32_json(v, "widen_delay")
  }
  let narrow_iterations = match
    get_opt_field(obj, "narrow_iterations", "narrowIterations") {
    None => def.narrow_iterations()
    Some(v) => parse_nonneg_int32_json(v, "narrow_iterations")
  }
  let enable_provenance = match
    get_opt_field(obj, "enable_provenance", "enableProvenance") {
    None => def.enable_provenance()
    Some(True) => true
    Some(False) => false
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "`enable_provenance` must be a boolean",
      )
  }
  let mut cfg = @latticelog.EngineConfig::new(
    max_iterations~,
    max_facts~,
    max_arena_cells~,
    max_index_entries~,
    max_string_bytes~,
    max_proof_nodes~,
    widen_delay~,
    enable_provenance~,
    narrow_iterations~,
  )
  match get_opt_field(obj, "max_join_steps", "maxJoinSteps") {
    None => ()
    Some(v) => {
      let steps = decode_strict_int(v, true)
      if steps < 0L {
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "`max_join_steps` must be non-negative",
        )
      }
      cfg = cfg.with_max_join_steps(steps)
    }
  }
  (cfg, max_arena_cells)
}

///|
fn query_rel_to_json(
  eng : @latticelog.Engine,
  rel : String,
  int_enc_str : String,
  max_arena_cells : Int32,
) -> Json raise @latticelog.DatalogError {
  ensure_not_aborted(eng)
  if int_enc_str == "tagged" {
    let sch = find_rel_schema(eng, rel)
    let col_names = schema_all_col_names(sch)
    let budget = new_node_budget(max_arena_cells)
    let rows_out : Array[Json] = []
    let any_tag_flags : FixedArray[Bool] = FixedArray::makei(
      col_names.length(),
      c => col_needs_any_float_tag(sch, c),
    )
    eng.query_rows(rel, rv => {
      let obj : Map[String, Json] = Map([], capacity=col_names.length())
      for c = 0; c < col_names.length(); c = c + 1 {
        let v = rv.get_value(c)
        obj[col_names[c]] = encode_value_for_col(
          v,
          EncTagged,
          any_tag_flags[c],
          budget,
        )
      }
      rows_out.push(Json::object(obj))
    })
    return Json::array(rows_out)
  }
  let enc : @latticelog.JsonIntEncoding = match int_enc_str {
    "number" => AsNumber
    "string" | "" => AsString
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "unknown int_encoding `\{int_enc_str}` (expected \"string\", \"number\", or \"tagged\")",
      )
  }
  eng.query_json(rel, int_encoding=enc)
}

///|
fn parse_cli_col_encoding(s : String) -> ColEncoding raise @latticelog.DatalogError {
  match s {
    "number" => EncNumber
    "string" | "" => EncString
    "tagged" => EncTagged
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "unknown int_encoding `\{s}` (expected \"string\", \"number\", or \"tagged\")",
      )
  }
}

///|
fn get_handle_param(
  params : Map[String, Json],
) -> Int32 raise @latticelog.DatalogError {
  match params.get("handle") {
    Some(v) => parse_nonneg_int32_json(v, "handle")
    None =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "missing required integer field `handle`",
      )
  }
}

///|
fn get_str_param(
  params : Map[String, Json],
  key : String,
) -> String raise @latticelog.DatalogError {
  match j_get_str(params, key) {
    Some(s) => s
    None =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "missing required string field `\{key}`",
      )
  }
}

///|
fn CliHandlePool::get_slot(
  self : CliHandlePool,
  handle : Int32,
) -> CliEngineSlot? {
  self.slots.get(handle)
}

///|
fn CliHandlePool::alloc_handle(
  self : CliHandlePool,
  slot : CliEngineSlot,
) -> Int32 raise @latticelog.DatalogError {
  if self.slots.length() >= MAX_CLI_HANDLES {
    raise @latticelog.DatalogError::resource_limit(
      "serve-jsonl active engine handles",
      MAX_CLI_HANDLES,
    )
  }
  if self.next_id >= MAX_CLI_HANDLE_ID {
    raise @latticelog.DatalogError::resource_limit(
      "serve-jsonl cumulative engine handle IDs",
      MAX_CLI_HANDLE_ID,
    )
  }
  let id = self.next_id
  self.next_id = self.next_id + 1
  self.slots[id] = slot
  id
}

///|
/// Dispatches one parsed JSON-RPC object line and returns `(response_json, should_shutdown)`.
fn CliHandlePool::handle_rpc(
  self : CliHandlePool,
  req : Json,
) -> (Json, Bool) {
  guard req is Object(msg) else {
    return (
      rpc_err_msg(
        Json::null(),
        "E013",
        "InvalidJson",
        "JSON-RPC request must be a JSON object",
      ),
      false,
    )
  }
  let id = msg.get("id").unwrap_or(Json::null())
  let rpc_method = match j_get_str(msg, "method") {
    Some(m) => m
    None =>
      return (
        rpc_err_msg(
          id,
          "E015",
          "DecodeError",
          "JSON-RPC request missing string field `method`",
        ),
        false,
      )
  }
  let params : Map[String, Json] = match msg.get("params") {
    None | Some(Null) => Map([])
    Some(Object(m)) => m
    _ =>
      return (
        rpc_err_msg(
          id,
          "E015",
          "DecodeError",
          "JSON-RPC field `params` must be an object",
        ),
        false,
      )
  }

  try {
    match rpc_method {
      "shutdown" => return (rpc_ok(id, j_obj([("shutdown", j_bool(true))])), true)
      "version" =>
        return (rpc_ok(id, j_obj([("version", j_str(@latticelog.version()))])), false)
      "validate_program" => {
        let prog = get_str_param(params, "program")
        let summary = @latticelog.validate_program(prog)
        return (
          rpc_ok(id, j_obj([("plan", @json.ToJson::to_json(summary))])),
          false,
        )
      }
      "validate_program_diagnostics" => {
        let prog = get_str_param(params, "program")
        let rep = @latticelog.validate_program_diagnostics(prog)
        return (rpc_ok(id, diagnostic_report_to_json("<inline>", rep)), false)
      }
      "create" => {
        let (cfg, max_arena) = parse_cli_engine_config(params.get("config"))
        let eng = @latticelog.Engine::new(config=cfg)
        let h = self.alloc_handle({ eng, max_arena_cells: max_arena })
        return (rpc_ok(id, j_obj([("handle", j_int(h))])), false)
      }
      "dispose" => {
        let h = get_handle_param(params)
        let existed = self.slots.contains(h)
        if existed {
          self.slots.remove(h)
        }
        return (rpc_ok(id, j_obj([("disposed", j_bool(existed))])), false)
      }
      _ => ()
    }

    let is_handle_method = match rpc_method {
      "load_program"
      | "add_fact"
      | "add_facts"
      | "load_json_rows"
      | "load_json_shred"
      | "load_json_doc"
      | "retract"
      | "retract_key"
      | "run"
      | "query"
      | "query_key"
      | "contains_key"
      | "count_rows"
      | "explain"
      | "fork"
      | "clear_derived"
      | "reset"
      | "compact_values"
      | "stats"
      | "explain_plan"
      | "is_aborted"
      | "needs_run" => true
      _ => false
    }
    if !is_handle_method {
      return (
        rpc_err_msg(
          id,
          "E_METHOD_NOT_FOUND",
          "MethodNotFound",
          "unknown serve-jsonl method `\{rpc_method}`",
        ),
        false,
      )
    }

    let h = get_handle_param(params)
    let slot = match self.get_slot(h) {
      Some(s) => s
      None =>
        return (
          rpc_err_msg(
            id,
            "E_DISPOSED",
            "EngineDisposed",
            "engine handle \{h} is invalid or already disposed",
          ),
          false,
        )
    }

    match rpc_method {
      "load_program" => {
        let prog = get_str_param(params, "program")
        slot.eng.load_program(prog)
        let summary = slot.eng.explain_plan()
        (rpc_ok(id, j_obj([("plan", @json.ToJson::to_json(summary))])), false)
      }
      "add_fact" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let row_j = match params.get("row") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "add_fact requires `row` (array or object)",
            )
        }
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let vals = decode_full_tuple_values(sch, row_j, budget)
        let added = slot.eng.add_fact(rel, vals)
        (rpc_ok(id, j_obj([("added", j_bool(added))])), false)
      }
      "add_facts" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let rows_arr = match j_get_arr(params, "rows") {
          Some(a) => a
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "add_facts requires array field `rows`",
            )
        }
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let decoded : Array[Array[@latticelog.Value]] = Array(
          capacity=rows_arr.length(),
        )
        for item in rows_arr {
          decoded.push(decode_full_tuple_values(sch, item, budget))
        }
        let added = slot.eng.add_facts(rel, decoded)
        (rpc_ok(id, j_obj([("added", j_int(added))])), false)
      }
      "load_json_rows" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let rows_j = match params.get("rows") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "load_json_rows requires `rows`",
            )
        }
        let strict_keys = get_opt_bool_param(
          params,
          "strict_keys",
          "strictKeys",
          false,
        )
        let sch = find_rel_schema(slot.eng, rel)
        guard rows_j is Array(rows_arr) else {
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "load_json_rows requires `rows` to be a JSON array",
          )
        }
        let budget = new_node_budget(slot.max_arena_cells)
        let norm_rows : Array[Json] = Array(capacity=rows_arr.length())
        for item in rows_arr {
          guard item is Object(_) else {
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "load_json_rows requires every row element to be a JSON object",
            )
          }
          norm_rows.push(
            normalize_row_for_schema(sch, item, true, strict_keys, budget),
          )
        }
        let added = slot.eng.load_json_rows(
          rel,
          Json::array(norm_rows),
          strict_keys~,
        )
        (rpc_ok(id, j_obj([("added", j_int(added))])), false)
      }
      "load_json_shred" => {
        ensure_not_aborted(slot.eng)
        let data_j = match params.get("data") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "load_json_shred requires `data`",
            )
        }
        let spec_j = match params.get("spec") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "load_json_shred requires `spec`",
            )
        }
        let budget = new_node_budget(slot.max_arena_cells)
        let spec = decode_shred_spec_json(spec_j, budget)
        let added = slot.eng.load_json_shred(data_j, spec)
        (rpc_ok(id, j_obj([("added", j_int(added))])), false)
      }
      "load_json_doc" => {
        ensure_not_aborted(slot.eng)
        let data_j = match params.get("data") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "load_json_doc requires `data`",
            )
        }
        let prefix = get_opt_str_param(params, "prefix", "prefix", "Doc")
        let max_depth = match get_opt_field(params, "max_depth", "maxDepth") {
          Some(v) => parse_nonneg_int32_json(v, "max_depth")
          None => 64
        }
        let root_id = slot.eng.load_json_doc(data_j, prefix~, max_depth~)
        (rpc_ok(id, j_obj([("root_id", j_str(root_id.to_string()))])), false)
      }
      "retract" => {
        let rel = get_str_param(params, "rel")
        let row_j = match params.get("row") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "retract requires `row`",
            )
        }
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let vals = decode_full_tuple_values(sch, row_j, budget)
        let retracted = slot.eng.retract(rel, vals)
        (rpc_ok(id, j_obj([("retracted", j_bool(retracted))])), false)
      }
      "retract_key" => {
        let rel = get_str_param(params, "rel")
        let key_j = match params.get("key") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "retract_key requires `key`",
            )
        }
        let strict_keys = get_opt_bool_param(
          params,
          "strict_keys",
          "strictKeys",
          false,
        )
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let vals = decode_key_tuple_values(sch, key_j, strict_keys, budget)
        let retracted = slot.eng.retract_key(rel, vals)
        (rpc_ok(id, j_obj([("retracted", j_bool(retracted))])), false)
      }
      "run" => {
        ensure_not_aborted(slot.eng)
        let st = slot.eng.run()
        (rpc_ok(id, j_obj([("stats", stats_to_json(st))])), false)
      }
      "query" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let enc_str = get_opt_str_param(
          params,
          "int_encoding",
          "intEncoding",
          "string",
        )
        let rows_j = query_rel_to_json(
          slot.eng,
          rel,
          enc_str,
          slot.max_arena_cells,
        )
        (rpc_ok(id, j_obj([("rows", rows_j)])), false)
      }
      "query_key" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let key_j = match params.get("key") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "query_key requires `key`",
            )
        }
        let strict_keys = get_opt_bool_param(
          params,
          "strict_keys",
          "strictKeys",
          false,
        )
        let enc_str = get_opt_str_param(
          params,
          "int_encoding",
          "intEncoding",
          "string",
        )
        let col_enc = parse_cli_col_encoding(enc_str)
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let kvals = decode_key_tuple_values(sch, key_j, strict_keys, budget)
        let row_opt = slot.eng.query_key(rel, kvals)
        match row_opt {
          None => (rpc_ok(id, j_obj([("row", Json::null())])), false)
          Some(vals) => {
            let col_names = schema_all_col_names(sch)
            let obj : Map[String, Json] = Map([], capacity=col_names.length())
            for c = 0; c < col_names.length(); c = c + 1 {
              let any_f = col_needs_any_float_tag(sch, c)
              obj[col_names[c]] = encode_value_for_col(
                vals[c],
                col_enc,
                any_f,
                budget,
              )
            }
            (rpc_ok(id, j_obj([("row", Json::object(obj))])), false)
          }
        }
      }
      "contains_key" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let key_j = match params.get("key") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "contains_key requires `key`",
            )
        }
        let strict_keys = get_opt_bool_param(
          params,
          "strict_keys",
          "strictKeys",
          false,
        )
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let kvals = decode_key_tuple_values(sch, key_j, strict_keys, budget)
        let present = slot.eng.contains_key(rel, kvals)
        (rpc_ok(id, j_obj([("present", j_bool(present))])), false)
      }
      "count_rows" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let cnt = slot.eng.count_rows(rel)
        (rpc_ok(id, j_obj([("count", j_int(cnt))])), false)
      }
      "explain" => {
        ensure_not_aborted(slot.eng)
        let rel = get_str_param(params, "rel")
        let key_j = match params.get("key") {
          Some(v) => v
          None =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "explain requires `key`",
            )
        }
        let strict_keys = get_opt_bool_param(
          params,
          "strict_keys",
          "strictKeys",
          false,
        )
        let sch = find_rel_schema(slot.eng, rel)
        let budget = new_node_budget(slot.max_arena_cells)
        let kvals = decode_key_tuple_values(sch, key_j, strict_keys, budget)
        let proof_opt = slot.eng.explain(rel, kvals)
        let proof_j = match proof_opt {
          Some(p) => p
          None => Json::null()
        }
        (rpc_ok(id, j_obj([("proof", proof_j)])), false)
      }
      "fork" => {
        let child = slot.eng.fork()
        let child_h = self.alloc_handle({
          eng: child,
          max_arena_cells: slot.max_arena_cells,
        })
        (rpc_ok(id, j_obj([("handle", j_int(child_h))])), false)
      }
      "clear_derived" => {
        slot.eng.clear_derived()
        (rpc_ok(id, j_obj([("cleared", j_bool(true))])), false)
      }
      "reset" => {
        slot.eng.reset()
        (rpc_ok(id, j_obj([("reset", j_bool(true))])), false)
      }
      "compact_values" => {
        ensure_not_aborted(slot.eng)
        slot.eng.compact_values()
        (rpc_ok(id, j_obj([("compacted", j_bool(true))])), false)
      }
      "stats" =>
        (rpc_ok(id, j_obj([("stats", stats_to_json(slot.eng.stats()))])), false)
      "explain_plan" =>
        (
          rpc_ok(
            id,
            j_obj([("plan", @json.ToJson::to_json(slot.eng.explain_plan()))]),
          ),
          false,
        )
      "is_aborted" =>
        (rpc_ok(id, j_obj([("aborted", j_bool(slot.eng.is_aborted()))])), false)
      "needs_run" =>
        (rpc_ok(id, j_obj([("needs_run", j_bool(slot.eng.needs_run()))])), false)
      _ =>
        (
          rpc_err_msg(
            id,
            "E_METHOD_NOT_FOUND",
            "MethodNotFound",
            "unknown serve-jsonl method `\{rpc_method}`",
          ),
          false,
        )
    }
  } catch {
    e => (rpc_err_datalog(id, e), false)
  }
}
