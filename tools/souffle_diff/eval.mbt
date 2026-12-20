///|
/// Isolated JSON evaluation bridge for cross-engine differential testing
/// (64-bit Souffle & pure-Python arbitrary-precision Lattice Oracle).
///
/// Consumes a JSON request:
/// `{ "program": String, "outputs": Array[String], "enable_provenance"?: Bool,
///    "widen_delay"?: Int, "widen_thresholds"?: Array[Int|String],
///    "narrow_iterations"?: Int, "explain_queries"?: Array[{"rel": String, "key": Json}] }`,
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
    Custom(tag~, payload~) =>
      Json::string("Custom(\{tag}, len=\{payload.length()})")
  }
}

///|
fn parse_i64_decimal(s : String) -> Int64? {
  let n = s.length()
  if n == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  let c0 = s.unsafe_get(0)
  if c0 == '-' {
    neg = true
    i = 1
  } else if c0 == '+' {
    i = 1
  }
  if i >= n {
    return None
  }
  let limit : UInt64 = if neg {
    0x8000_0000_0000_0000UL
  } else {
    0x7FFF_FFFF_FFFF_FFFFUL
  }
  let cutoff_div : UInt64 = limit / 10UL
  let cutoff_rem : UInt64 = limit % 10UL
  let mut acc : UInt64 = 0UL
  while i < n {
    let u = s.unsafe_get(i)
    if u < '0' || u > '9' {
      return None
    }
    let d = (u.to_int() - 48).to_uint64()
    if acc > cutoff_div || (acc == cutoff_div && d > cutoff_rem) {
      return None
    }
    acc = acc * 10UL + d
    i += 1
  }
  if neg {
    if acc == 0x8000_0000_0000_0000UL {
      Some(-9223372036854775808L)
    } else {
      Some(-acc.reinterpret_as_int64())
    }
  } else {
    Some(acc.reinterpret_as_int64())
  }
}

///|
fn parse_opt_nonneg_int32(
  req : Map[String, Json],
  field : String,
  default_val : Int32,
) -> Result[Int32, String] {
  match req.get(field) {
    None => Ok(default_val)
    Some(Number(d, ..)) =>
      if !d.is_finite() || d != d.trunc() || d < 0.0 || d > 2147483647.0 {
        Err("`\{field}` must be a non-negative 32-bit integer")
      } else {
        Ok(d.to_int())
      }
    _ => Err("`\{field}` must be an integer")
  }
}

///|
fn parse_opt_widen_thresholds(
  req : Map[String, Json],
) -> Result[Array[Int64], String] {
  let out : Array[Int64] = []
  match req.get("widen_thresholds") {
    None => Ok(out)
    Some(Array(arr)) => {
      for item in arr {
        match item {
          String(s) =>
            match parse_i64_decimal(s) {
              Some(v) => out.push(v)
              None =>
                return Err(
                  "`widen_thresholds` contains invalid Int64 string `\{s}`",
                )
            }
          Number(d, repr=Some(raw)) =>
            match parse_i64_decimal(raw) {
              Some(v) => out.push(v)
              None =>
                if d.is_finite() &&
                  d == d.trunc() &&
                  d >= -9007199254740991.0 &&
                  d <= 9007199254740991.0 {
                  out.push(d.to_int64())
                } else {
                  return Err(
                    "`widen_thresholds` contains non-integral number `\{raw}`",
                  )
                }
            }
          Number(d, repr=None) =>
            if d.is_finite() &&
              d == d.trunc() &&
              d >= -9007199254740991.0 &&
              d <= 9007199254740991.0 {
              out.push(d.to_int64())
            } else {
              return Err(
                "`widen_thresholds` number outside safe integer range; pass as decimal string",
              )
            }
          _ =>
            return Err(
              "`widen_thresholds` elements must be integers or decimal strings",
            )
        }
      }
      Ok(out)
    }
    _ => Err("`widen_thresholds` must be an array")
  }
}

///|
fn parse_opt_explain_queries(
  req : Map[String, Json],
) -> Result[Array[(String, Json)]?, String] {
  match req.get("explain_queries") {
    None => Ok(None)
    Some(Array(arr)) => {
      let out : Array[(String, Json)] = Array(capacity=arr.length())
      for item in arr {
        match item {
          Object(m) =>
            match (m.get("rel"), m.get("key")) {
              (Some(String(rel)), Some(key)) => out.push((rel, key))
              _ =>
                return Err(
                  "`explain_queries` items must be objects with string `rel` and JSON `key`",
                )
            }
          _ => return Err("`explain_queries` elements must be JSON objects")
        }
      }
      Ok(Some(out))
    }
    _ => Err("`explain_queries` must be an array")
  }
}

///|
fn stats_to_json(stats : @latticelog.RunStats) -> Json {
  let obj : Map[String, Json] = Map([])
  obj["iterations"] = Json::number(stats.iterations().to_double())
  obj["total_facts"] = Json::number(stats.total_facts().to_double())
  obj["strata_evaluated"] = Json::number(stats.strata_evaluated().to_double())
  obj["proof_nodes"] = Json::number(stats.proof_nodes().to_double())
  obj["widening_applied"] = Json::number(stats.widening_applied().to_double())
  obj["narrowing_applied"] = Json::number(stats.narrowing_applied().to_double())
  Json::object(obj)
}

///|
/// Evaluates a single `latticelog` program from a JSON request string and returns
/// positional rows per requested output relation (with `Int64` encoded losslessly as strings).
#export_name("eval_program")
pub fn eval_program(req_json_str : String) -> String {
  let root = @json.parse(req_json_str, preserve_number_repr=true) catch {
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
  let widen_delay = match parse_opt_nonneg_int32(req, "widen_delay", 3) {
    Ok(v) => v
    Err(msg) => return make_parse_err_json(msg)
  }
  let narrow_iterations = match
    parse_opt_nonneg_int32(req, "narrow_iterations", 0) {
    Ok(v) => v
    Err(msg) => return make_parse_err_json(msg)
  }
  let widen_thresholds = match parse_opt_widen_thresholds(req) {
    Ok(v) => v
    Err(msg) => return make_parse_err_json(msg)
  }
  let explain_queries = match parse_opt_explain_queries(req) {
    Ok(v) => v
    Err(msg) => return make_parse_err_json(msg)
  }

  try {
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(
        widen_delay~,
        widen_thresholds~,
        narrow_iterations~,
        enable_provenance~,
      ),
    )
    eng.load_program(program)
    let stats = eng.run()

    let tables : Map[String, Json] = Map([])
    for rel in outputs {
      let rows_json : Array[Json] = []
      eng.query_rows(rel, row => {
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
    if explain_queries is Some(eqs) {
      let exps : Array[Json] = Array(capacity=eqs.length())
      for q in eqs {
        match eng.explain_json(q.0, q.1) {
          Some(dag) => exps.push(dag)
          None => exps.push(Json::null())
        }
      }
      out["explanations"] = Json::array(exps)
    }
    Json::object(out).stringify()
  } catch {
    e => make_datalog_err_json(e)
  }
}
