///|
/// Isolated JSON evaluation bridge for 64-bit Souffle cross-engine differential testing.
///
/// Consumes a JSON request `{ "program": String, "outputs": Array[String], "enable_provenance"?: Bool }`,
/// evaluates the Datalog program in a fresh `@latticelog.Engine`, and returns positional row arrays
/// with lossless decimal-string encoding for 64-bit `Int` values (`> 2^53` safe across JS JSON).

///|
fn make_parse_err_json(msg : String) -> String {
  let err : Map[String, Json] = Map([])
  err["code"] = Json::string("REQUEST_ERROR")
  err["message"] = Json::string(msg)
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(false)
  out["error"] = Json::object(err)
  Json::object(out).stringify()
}

///|
fn make_datalog_err_json(e : @latticelog.DatalogError) -> String {
  let err : Map[String, Json] = Map([])
  err["code"] = Json::string(e.code())
  err["message"] = Json::string(e.message())
  err["diagnostic"] = Json::string(e.format_diagnostic())
  if e.hint() is Some(h) {
    err["hint"] = Json::string(h)
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(false)
  out["error"] = Json::object(err)
  Json::object(out).stringify()
}

///|
fn encode_cell_lossless(v : @latticelog.Value) -> Json {
  match v {
    Int(i) => Json::string(i.to_string())
    Float(d) => Json::number(d)
    Bool(b) => Json::boolean(b)
    Str(s) => Json::string(s)
    Set(xs) => {
      let arr : Array[Json] = Array(capacity=xs.length())
      for x in xs {
        arr.push(encode_cell_lossless(x))
      }
      Json::array(arr)
    }
    IntervalEmpty => Json::string("IntervalEmpty")
    Interval(lo~, hi~) => {
      let lo_s = match lo {
        Some(a) => a.to_string()
        None => "-inf"
      }
      let hi_s = match hi {
        Some(b) => b.to_string()
        None => "+inf"
      }
      Json::string("[\{lo_s}, \{hi_s}]")
    }
    Top => Json::string("Top")
    Custom(tag~, payload~) => Json::string("Custom(\{tag}, len=\{payload.length()})")
  }
}

///|
fn stats_to_json(stats : @latticelog.RunStats) -> Json {
  let obj : Map[String, Json] = Map([])
  obj["iterations"] = Json::number(stats.iterations().to_double())
  obj["total_facts"] = Json::number(stats.total_facts().to_double())
  obj["strata_evaluated"] = Json::number(stats.strata_evaluated().to_double())
  obj["proof_nodes"] = Json::number(stats.proof_nodes().to_double())
  Json::object(obj)
}

///|
/// Evaluates a single `latticelog` program from a JSON request string and returns
/// positional rows per requested output relation (with `Int64` encoded losslessly as strings).
#export_name("eval_program")
pub fn eval_program(req_json_str : String) -> String {
  let root = try {
    @json.parse(req_json_str, preserve_number_repr=true)
  } catch {
    e => return make_parse_err_json("failed to parse request JSON: \{e}")
  }
  let req = match root {
    Object(m) => m
    _ => return make_parse_err_json("request root must be a JSON object")
  }
  let program = match req.get("program") {
    Some(String(s)) => s
    _ => return make_parse_err_json("missing string field `program`")
  }
  let outputs : Array[String] = []
  match req.get("outputs") {
    Some(Array(arr)) =>
      for item in arr {
        match item {
          String(name) => outputs.push(name)
          _ => return make_parse_err_json("`outputs` elements must be strings")
        }
      }
    _ => return make_parse_err_json("missing array field `outputs`")
  }
  let enable_provenance = match req.get("enable_provenance") {
    Some(True) => true
    Some(False) | None => false
    _ => return make_parse_err_json("`enable_provenance` must be a boolean")
  }

  try {
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(enable_provenance~),
    )
    eng.load_program(program)
    let stats = eng.run()

    let tables : Map[String, Json] = Map([])
    for rel in outputs {
      let rows_json : Array[Json] = []
      eng.query_rows(rel, (row) => {
        let n = row.len()
        let cells : Array[Json] = Array(capacity=n)
        for i = 0; i < n; i = i + 1 {
          cells.push(encode_cell_lossless(row.get_value(i)))
        }
        rows_json.push(Json::array(cells))
      })
      tables[rel] = Json::array(rows_json)
    }

    let out : Map[String, Json] = Map([])
    out["ok"] = Json::boolean(true)
    out["engine_version"] = Json::string(@latticelog.version())
    out["stats"] = stats_to_json(stats)
    out["tables"] = Json::object(tables)
    Json::object(out).stringify()
  } catch {
    e => make_datalog_err_json(e)
  }
}
