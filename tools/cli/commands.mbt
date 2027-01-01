///|
/// Pure CLI argument parser, fact ingestion helpers, and declarative golden test
/// runner for `wehhew/latticelog_cli`.

///|
priv struct CheckArgs {
  file : String
  format : String
}

///|
priv struct EvalArgs {
  file : String
  facts_file : String?
  shred_file : String?
  queries : Array[String]
  format : String
  provenance : Bool
}

///|
priv struct TestArgs {
  target : String
  format : String
}

///|
priv struct ExplainArgs {
  file : String
  facts_file : String?
  shred_file : String?
  rel : String
  key_json : String
  format : String
}

///|
priv struct GenArgs {
  file : String
  lang : String
  out_file : String?
  check : Bool
}

///|
priv enum CliCommand {
  ShowVersion
  ShowHelp
  CmdCheck(CheckArgs)
  CmdEval(EvalArgs)
  CmdTest(TestArgs)
  CmdExplain(ExplainArgs)
  CmdGen(GenArgs)
  CmdServeJsonl
  CmdError(String)
}

///|
fn cli_usage_text() -> String {
  (
    #|Usage: latticelog <command> [options]
    #|
    #|Commands:
    #|  check <file.dl> [--format text|json]
    #|      Validate syntax, types, stratification (E003), and monotonicity (E006).
    #|
    #|  eval <file.dl> [--facts <json|jsonl>] [--shred <spec.json>]
    #|       [--query <Rel>]... [--provenance] [--format json|table|sarif]
    #|      Evaluate a Datalog program and print derived relations or SARIF 2.1.0.
    #|
    #|  test <spec.json|dir> [--format text|json]
    #|      Run declarative golden test suites (rows, absence, explain, errors).
    #|
    #|  explain <file.dl> --rel <Rel> --key <json> [--facts <json|jsonl>]
    #|          [--shred <spec.json>] [--format json|mermaid|tree]
    #|      Inspect the Why-Provenance Proof DAG for a primary key.
    #|
    #|  gen <file.dl> --lang moonbit|ts [--out <path>] [--check]
    #|      Generate typed MoonBit or TypeScript bindings (use --check in CI).
    #|
    #|  serve-jsonl
    #|      Run persistent line-delimited JSON-RPC daemon over stdin/stdout.
    #|
    #|Global options:
    #|  -h, --help       Show this help text
    #|  -V, --version    Show version
    #|
  )
}

///|
fn parse_cli_args(raw_args : Array[String]) -> CliCommand {
  // Drop argv[0] (executable path)
  let args : Array[String] = []
  for i = 1; i < raw_args.length(); i = i + 1 {
    args.push(raw_args[i])
  }
  if args.is_empty() {
    return ShowHelp
  }
  let cmd = args[0]
  if cmd == "-h" || cmd == "--help" || cmd == "help" {
    return ShowHelp
  }
  if cmd == "-V" || cmd == "--version" || cmd == "version" {
    return ShowVersion
  }
  match cmd {
    "check" => parse_check_args(args)
    "eval" => parse_eval_args(args)
    "test" => parse_test_args(args)
    "explain" => parse_explain_args(args)
    "gen" => parse_gen_args(args)
    "serve-jsonl" =>
      if args.length() == 1 {
        CmdServeJsonl
      } else if args.length() == 2 && (args[1] == "-h" || args[1] == "--help") {
        ShowHelp
      } else {
        CmdError("serve-jsonl accepts no extra arguments")
      }
    _ => CmdError("unknown command `\{cmd}` (run `latticelog --help`)")
  }
}

///|
fn take_opt_val(args : Array[String], idx : Int, flag : String) -> Result[String, String] {
  if idx + 1 >= args.length() {
    Err("option `\{flag}` requires a value")
  } else {
    Ok(args[idx + 1])
  }
}

///|
fn parse_check_args(args : Array[String]) -> CliCommand {
  let mut file : String? = None
  let mut format = "text"
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      return ShowHelp
    } else if a == "--format" || a == "-f" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          format = v
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a.has_prefix("-") {
      return CmdError("unknown option `\{a}` for `check`")
    } else if file is None {
      file = Some(a)
      i = i + 1
    } else {
      return CmdError("unexpected positional argument `\{a}` for `check`")
    }
  }
  if format != "text" && format != "json" {
    return CmdError("invalid --format `\{format}` for `check` (expected text|json)")
  }
  match file {
    Some(f) => CmdCheck({ file: f, format })
    None => CmdError("`check` requires <file.dl>")
  }
}

///|
fn parse_eval_args(args : Array[String]) -> CliCommand {
  let mut file : String? = None
  let mut facts_file : String? = None
  let mut shred_file : String? = None
  let queries : Array[String] = []
  let mut format = "json"
  let mut provenance = false
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      return ShowHelp
    } else if a == "--facts" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          facts_file = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--shred" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          shred_file = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--query" || a == "-q" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          queries.push(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--format" || a == "-f" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          format = v
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--provenance" {
      provenance = true
      i = i + 1
    } else if a.has_prefix("-") {
      return CmdError("unknown option `\{a}` for `eval`")
    } else if file is None {
      file = Some(a)
      i = i + 1
    } else {
      return CmdError("unexpected positional argument `\{a}` for `eval`")
    }
  }
  if format != "json" && format != "table" && format != "sarif" {
    return CmdError(
      "invalid --format `\{format}` for `eval` (expected json|table|sarif)",
    )
  }
  if shred_file is Some(_) && facts_file is None {
    return CmdError("`--shred` requires `--facts <json-doc>`")
  }
  match file {
    Some(f) =>
      CmdEval({ file: f, facts_file, shred_file, queries, format, provenance })
    None => CmdError("`eval` requires <file.dl>")
  }
}

///|
fn parse_test_args(args : Array[String]) -> CliCommand {
  let mut target : String? = None
  let mut format = "text"
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      return ShowHelp
    } else if a == "--format" || a == "-f" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          format = v
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a.has_prefix("-") {
      return CmdError("unknown option `\{a}` for `test`")
    } else if target is None {
      target = Some(a)
      i = i + 1
    } else {
      return CmdError("unexpected positional argument `\{a}` for `test`")
    }
  }
  if format != "text" && format != "json" {
    return CmdError("invalid --format `\{format}` for `test` (expected text|json)")
  }
  match target {
    Some(t) => CmdTest({ target: t, format })
    None => CmdError("`test` requires <spec.json|dir>")
  }
}

///|
fn parse_explain_args(args : Array[String]) -> CliCommand {
  let mut file : String? = None
  let mut facts_file : String? = None
  let mut shred_file : String? = None
  let mut rel : String? = None
  let mut key_json : String? = None
  let mut format = "tree"
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      return ShowHelp
    } else if a == "--facts" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          facts_file = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--shred" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          shred_file = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--rel" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          rel = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--key" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          key_json = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--format" || a == "-f" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          format = v
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a.has_prefix("-") {
      return CmdError("unknown option `\{a}` for `explain`")
    } else if file is None {
      file = Some(a)
      i = i + 1
    } else {
      return CmdError("unexpected positional argument `\{a}` for `explain`")
    }
  }
  if format != "json" && format != "mermaid" && format != "tree" {
    return CmdError(
      "invalid --format `\{format}` for `explain` (expected json|mermaid|tree)",
    )
  }
  if shred_file is Some(_) && facts_file is None {
    return CmdError("`--shred` requires `--facts <json-doc>`")
  }
  match (file, rel, key_json) {
    (Some(f), Some(r), Some(k)) =>
      CmdExplain({ file: f, facts_file, shred_file, rel: r, key_json: k, format })
    (None, _, _) => CmdError("`explain` requires <file.dl>")
    (_, None, _) => CmdError("`explain` requires --rel <Rel>")
    (_, _, None) => CmdError("`explain` requires --key <json>")
  }
}

///|
fn parse_gen_args(args : Array[String]) -> CliCommand {
  let mut file : String? = None
  let mut lang : String? = None
  let mut out_file : String? = None
  let mut check = false
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      return ShowHelp
    } else if a == "--lang" || a == "-l" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          lang = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--out" || a == "-o" {
      match take_opt_val(args, i, a) {
        Ok(v) => {
          out_file = Some(v)
          i = i + 2
        }
        Err(m) => return CmdError(m)
      }
    } else if a == "--check" {
      check = true
      i = i + 1
    } else if a.has_prefix("-") {
      return CmdError("unknown option `\{a}` for `gen`")
    } else if file is None {
      file = Some(a)
      i = i + 1
    } else {
      return CmdError("unexpected positional argument `\{a}` for `gen`")
    }
  }
  let resolved_lang = match lang {
    Some("moonbit") | Some("mbt") => "moonbit"
    Some("ts") | Some("typescript") => "ts"
    Some(other) =>
      return CmdError("invalid --lang `\{other}` (expected moonbit|ts)")
    None => return CmdError("`gen` requires --lang moonbit|ts")
  }
  if check && out_file is None {
    return CmdError("`gen --check` requires `--out <path>`")
  }
  match file {
    Some(f) => CmdGen({ file: f, lang: resolved_lang, out_file, check })
    None => CmdError("`gen` requires <file.dl>")
  }
}

///|
fn normalize_lf(s : String) -> String {
  let sb = StringBuilder(capacity=s.length())
  let n = s.length()
  let mut i = 0
  while i < n {
    let cu = s.unsafe_get(i)
    if cu == '\r' {
      if i + 1 < n && s.unsafe_get(i + 1) == '\n' {
        i = i + 2
      } else {
        i = i + 1
      }
      sb.write_char('\n')
    } else {
      sb.write_char(cu.to_int().unsafe_to_char())
      i = i + 1
    }
  }
  sb.to_string()
}

///|
fn path_dirname(p : String) -> String {
  let mut last_sep = -1
  for i = 0; i < p.length(); i = i + 1 {
    let cu = p.unsafe_get(i)
    if cu == '/' || cu == '\\' {
      last_sep = i
    }
  }
  if last_sep < 0 {
    "."
  } else if last_sep == 0 {
    "/"
  } else {
    p[:last_sep].to_owned()
  }
}

///|
fn is_abs_path(p : String) -> Bool {
  if p.is_empty() {
    return false
  }
  let c0 = p.unsafe_get(0)
  if c0 == '/' || c0 == '\\' {
    return true
  }
  // Treat Windows drive-prefixed paths (`C:\...`, `C:/...`, and drive-relative `C:foo`)
  // as non-joinable roots so `join_rel_path("dir", "C:foo")` never emits `"dir/C:foo"`.
  p.length() >= 2 &&
  ((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')) &&
  p.unsafe_get(1) == ':'
}

///|
fn join_rel_path(base_dir : String, rel : String) -> String {
  if is_abs_path(rel) || base_dir == "." || base_dir.is_empty() {
    rel
  } else if base_dir.has_suffix("/") || base_dir.has_suffix("\\") {
    base_dir + rel
  } else {
    "\{base_dir}/\{rel}"
  }
}

///|
/// Loads facts from a JSON object `{ "Rel": [row, ...] }`, a JSONL stream of
/// `{"rel": "Rel", "row": ...}` lines, or (when `shred_spec_text` is `Some`)
/// a raw JSON document shredded through canonical `ShredSpec` v1.
fn ingest_facts_into_engine(
  eng : @latticelog.Engine,
  facts_text : String,
  shred_spec_text : String?,
  max_arena_cells : Int32,
) -> Int32 raise @latticelog.DatalogError {
  match shred_spec_text {
    Some(spec_txt) => {
      let data_j = parse_json_strict(facts_text)
      let spec_j = parse_json_strict(spec_txt)
      let budget = new_node_budget(max_arena_cells)
      let spec = decode_shred_spec_json(spec_j, budget)
      return eng.load_json_shred(data_j, spec)
    }
    None => ()
  }
  let trimmed = facts_text.trim().to_owned()
  if trimmed.is_empty() {
    return 0
  }
  // Try parsing as a single JSON object `{ "Rel": [row, ...] }` first.
  let single_opt : Json? = Some(parse_json_strict(trimmed)) catch { _ => None }
  match single_opt {
    Some(Object(map)) => {
      // Distinguish single-line JSONL `{"rel": "...", "row": ...}` vs `{ "Rel": [...] }`
      if map.contains("rel") && map.contains("row") && map.length() == 2 {
        match (j_get_str(map, "rel"), map.get("row")) {
          (Some(rel), Some(row_j)) => {
            let sch = find_rel_schema(eng, rel)
            let budget = new_node_budget(max_arena_cells)
            let vals = decode_full_tuple_values(sch, row_j, budget)
            return if eng.add_fact(rel, vals) { 1 } else { 0 }
          }
          _ => ()
        }
      }
      return ingest_facts_map(eng, map, max_arena_cells)
    }
    Some(_) =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "facts JSON must be an object mapping relation names to row arrays, or JSONL lines of {\"rel\", \"row\"}",
      )
    None => ()
  }
  // Otherwise parse as JSONL (one JSON object `{"rel": "...", "row": [...] | {...}}` per non-empty line)
  let mut total : Int32 = 0
  let budget = new_node_budget(max_arena_cells)
  let norm = normalize_lf(facts_text)
  let lines = norm.split("\n")
  let mut line_no = 0
  for raw_sv in lines {
    line_no = line_no + 1
    let line = raw_sv.trim().to_owned()
    if line.is_empty() {
      continue
    }
    let j = parse_json_strict(line)
    guard j is Object(obj) else {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "facts JSONL line \{line_no} must be a JSON object {\"rel\", \"row\"}",
      )
    }
    check_strict_keys_map(
      obj,
      ["rel", "row"],
      "facts JSONL line \{line_no}",
    )
    let rel = match j_get_str(obj, "rel") {
      Some(r) => r
      None =>
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "facts JSONL line \{line_no} missing string field `rel`",
        )
    }
    let row_j = match obj.get("row") {
      Some(v) => v
      None =>
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "facts JSONL line \{line_no} missing field `row`",
        )
    }
    let sch = find_rel_schema(eng, rel)
    let vals = decode_full_tuple_values(sch, row_j, budget)
    if eng.add_fact(rel, vals) {
      total = total + 1
    }
  }
  total
}

///|
fn ingest_facts_map(
  eng : @latticelog.Engine,
  map : Map[String, Json],
  max_arena_cells : Int32,
) -> Int32 raise @latticelog.DatalogError {
  let keys : Array[String] = []
  map.each((k, _v) => keys.push(k))
  keys.sort_by((a, b) => a.lexical_compare(b))
  let mut total : Int32 = 0
  let budget = new_node_budget(max_arena_cells)
  for rel in keys {
    let rows_j = map.get(rel).unwrap()
    guard rows_j is Array(rows_arr) else {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "facts entry for relation `\{rel}` must be a JSON array of rows",
      )
    }
    let sch = find_rel_schema(eng, rel)
    let decoded : Array[Array[@latticelog.Value]] = Array(
      capacity=rows_arr.length(),
    )
    for row_j in rows_arr {
      decoded.push(decode_full_tuple_values(sch, row_j, budget))
    }
    total = total + eng.add_facts(rel, decoded)
  }
  total
}

///|
fn generate_bindings_for_lang(
  dsl : String,
  lang : String,
) -> String raise @latticelog.DatalogError {
  match lang {
    "moonbit" => @latticelog_codegen.generate_moonbit_bindings(dsl)
    "ts" => @latticelog_codegen.generate_typescript_bindings(dsl)
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "unsupported codegen language `\{lang}`",
      )
  }
}

///|
/// Canonical JSON equality helper normalizing object key order and numeric
/// representations (e.g., `1` vs `1.0`, `1.50` vs `1.5`, exact `Int64` > 2^53)
/// when comparing declarative golden test rows.
fn canonical_json_str(j : Json) -> String {
  match j {
    Object(m) => {
      let keys : Array[String] = []
      m.each((k, _v) => keys.push(k))
      keys.sort_by((a, b) => a.lexical_compare(b))
      let sb = StringBuilder()
      sb.write_char('{')
      for i = 0; i < keys.length(); i = i + 1 {
        if i > 0 {
          sb.write_char(',')
        }
        let k = keys[i]
        sb.write_string(j_str(k).stringify())
        sb.write_char(':')
        sb.write_string(canonical_json_str(m.get(k).unwrap()))
      }
      sb.write_char('}')
      sb.to_string()
    }
    Array(arr) => {
      let sb = StringBuilder()
      sb.write_char('[')
      for i = 0; i < arr.length(); i = i + 1 {
        if i > 0 {
          sb.write_char(',')
        }
        sb.write_string(canonical_json_str(arr[i]))
      }
      sb.write_char(']')
      sb.to_string()
    }
    Number(d, repr~) => {
      match repr {
        Some(raw) => {
          let exact_opt : Int64? = Some(parse_rfc8259_exact_i64(raw)) catch {
            _ => None
          }
          match exact_opt {
            Some(iv) => return iv.to_string()
            None => ()
          }
        }
        None => ()
      }
      if !d.is_nan() && !d.is_inf() {
        if d == d.trunc() && d >= MIN_SAFE_JSON_F64 && d <= MAX_SAFE_JSON_F64 {
          d.to_int64().to_string()
        } else {
          d.to_string()
        }
      } else {
        j.stringify()
      }
    }
    _ => j.stringify()
  }
}

///|
fn proof_contains_rule(proof : Json, rule_name : String) -> Bool {
  guard proof is Object(pm) else { return false }
  match j_get_obj(pm, "nodes") {
    Some(nodes_map) => {
      let mut found = false
      nodes_map.each((_k, n_j) => match n_j {
        Object(nm) =>
          if j_get_str(nm, "rule_name") == Some(rule_name) {
            found = true
          }
        _ => ()
      })
      found
    }
    None => false
  }
}

///|
fn proof_node_count(proof : Json) -> Int {
  guard proof is Object(pm) else { return 0 }
  match j_get_obj(pm, "nodes") {
    Some(nodes_map) => nodes_map.length()
    None => 0
  }
}

///|
priv struct TestCaseOutcome {
  name : String
  passed : Bool
  failure : String?
}

///|
fn fail_case(name : String, msg : String) -> TestCaseOutcome {
  { name, passed: false, failure: Some(msg) }
}

///|
/// Evaluates a single resolved declarative golden test case with strict schema
/// validation on all test fields so malformed assertions never silently pass.
fn evaluate_test_case(
  name : String,
  program : String,
  case_obj : Map[String, Json],
  facts_file_text : String?,
  shred_spec_text : String?,
) -> TestCaseOutcome {
  let expect_error : String? = match case_obj.get("expect_error") {
    None => None
    Some(String(s)) => Some(s)
    Some(_) => return fail_case(name, "`expect_error` must be a string")
  }
  let prov_opt : Bool? = match case_obj.get("provenance") {
    None => None
    Some(True) => Some(true)
    Some(False) => Some(false)
    Some(_) => return fail_case(name, "`provenance` must be a boolean")
  }
  let enc_mode : String = match case_obj.get("int_encoding") {
    None => "number"
    Some(String(s)) => s
    Some(_) => return fail_case(name, "`int_encoding` must be a string")
  }
  let facts_map_opt : Map[String, Json]? = match case_obj.get("facts") {
    None => None
    Some(Object(m)) => Some(m)
    Some(_) => return fail_case(name, "`facts` must be a JSON object")
  }
  let shred_pair_opt : (Json, Json)? = match
    (case_obj.get("shred_data"), case_obj.get("shred_spec")) {
    (None, None) => None
    (Some(sdata), Some(sspec)) => Some((sdata, sspec))
    _ =>
      return fail_case(
        name,
        "`shred_data` and `shred_spec` must be provided together",
      )
  }
  if shred_spec_text is Some(_) && facts_file_text is None {
    return fail_case(name, "`shred_file` requires `facts_file`")
  }
  let exp_rows_map_opt : Map[String, Json]? = match
    case_obj.get("expect_rows") {
    None => None
    Some(Object(m)) => Some(m)
    Some(_) => return fail_case(name, "`expect_rows` must be a JSON object")
  }
  let exp_absent_arr_opt : Array[Json]? = match case_obj.get("expect_absent") {
    None => None
    Some(Array(a)) => Some(a)
    Some(_) => return fail_case(name, "`expect_absent` must be a JSON array")
  }
  let exp_explain_arr_opt : Array[Json]? = match
    case_obj.get("expect_explain") {
    None => None
    Some(Array(a)) => Some(a)
    Some(_) => return fail_case(name, "`expect_explain` must be a JSON array")
  }

  let need_prov = match prov_opt {
    Some(b) => b
    None => exp_explain_arr_opt is Some(_)
  }
  let def = @latticelog.EngineConfig::default()
  let cfg = @latticelog.EngineConfig::new(enable_provenance=need_prov)
  let eng = @latticelog.Engine::new(config=cfg)

  let run_err : @latticelog.DatalogError? = try {
    eng.load_program(program)
    match facts_map_opt {
      Some(fmap) => ignore(ingest_facts_map(eng, fmap, def.max_arena_cells()))
      None => ()
    }
    match facts_file_text {
      Some(ftxt) =>
        ignore(
          ingest_facts_into_engine(
            eng,
            ftxt,
            shred_spec_text,
            def.max_arena_cells(),
          ),
        )
      None => ()
    }
    match shred_pair_opt {
      Some((sdata, sspec)) => {
        let budget = new_node_budget(def.max_arena_cells())
        let spec = decode_shred_spec_json(sspec, budget)
        ignore(eng.load_json_shred(sdata, spec))
      }
      None => ()
    }
    ignore(eng.run())
    None
  } catch {
    e => Some(e)
  }

  match expect_error {
    Some(exp_code) =>
      match run_err {
        None =>
          return fail_case(
            name,
            "expected error `\{exp_code}`, but evaluation succeeded",
          )
        Some(e) =>
          if e.code() == exp_code {
            return { name, passed: true, failure: None }
          } else {
            return fail_case(
              name,
              "expected error `\{exp_code}`, got `\{e.code()}`: \{e.message()}",
            )
          }
      }
    None =>
      match run_err {
        Some(e) =>
          return fail_case(
            name,
            "unexpected error `\{e.code()}`: \{e.message()}",
          )
        None => ()
      }
  }

  // Verify expect_rows
  match exp_rows_map_opt {
    Some(exp_map) => {
      let rels : Array[String] = []
      exp_map.each((k, _v) => rels.push(k))
      rels.sort_by((a, b) => a.lexical_compare(b))
      for rel in rels {
        let exp_rows = match exp_map.get(rel) {
          Some(Array(a)) => a
          _ => return fail_case(name, "expect_rows.`\{rel}` must be a JSON array")
        }
        let got_j = query_rel_to_json(
          eng,
          rel,
          enc_mode,
          def.max_arena_cells(),
        ) catch {
          e =>
            return fail_case(
              name,
              "querying `\{rel}` failed with `\{e.code()}`: \{e.message()}",
            )
        }
        let got_rows = match got_j {
          Array(a) => a
          _ => []
        }
        let exp_strs : Array[String] = []
        for r in exp_rows {
          exp_strs.push(canonical_json_str(r))
        }
        exp_strs.sort_by((a, b) => a.lexical_compare(b))
        let got_strs : Array[String] = []
        for r in got_rows {
          got_strs.push(canonical_json_str(r))
        }
        got_strs.sort_by((a, b) => a.lexical_compare(b))
        if exp_strs != got_strs {
          let exp_disp = "[" + exp_strs.join(", ") + "]"
          let got_disp = "[" + got_strs.join(", ") + "]"
          return fail_case(
            name,
            "relation `\{rel}` mismatch:\n  expected: \{exp_disp}\n  actual:   \{got_disp}",
          )
        }
      }
    }
    None => ()
  }

  // Verify expect_absent
  match exp_absent_arr_opt {
    Some(abs_arr) =>
      for item in abs_arr {
        guard item is Object(am) else {
          return fail_case(
            name,
            "expect_absent entries must be objects {\"rel\", \"key\"}",
          )
        }
        let rel = match am.get("rel") {
          Some(String(r)) => r
          _ => return fail_case(name, "expect_absent entry missing string `rel`")
        }
        let key_j = match am.get("key") {
          Some(k) => k
          None => return fail_case(name, "expect_absent entry missing `key`")
        }
        let present = try {
          let sch = find_rel_schema(eng, rel)
          let budget = new_node_budget(def.max_arena_cells())
          let kvals = decode_key_tuple_values(sch, key_j, false, budget)
          eng.contains_key(rel, kvals)
        } catch {
          e =>
            return fail_case(
              name,
              "expect_absent check on `\{rel}` failed with `\{e.code()}`: \{e.message()}",
            )
        }
        if present {
          return fail_case(
            name,
            "expected key \{key_j.stringify()} to be absent from `\{rel}`, but it was present",
          )
        }
      }
    None => ()
  }

  // Verify expect_explain
  match exp_explain_arr_opt {
    Some(exp_arr) =>
      for item in exp_arr {
        guard item is Object(em) else {
          return fail_case(name, "expect_explain entries must be objects")
        }
        let rel = match em.get("rel") {
          Some(String(r)) => r
          _ => return fail_case(name, "expect_explain entry missing string `rel`")
        }
        let key_j = match em.get("key") {
          Some(k) => k
          None => return fail_case(name, "expect_explain entry missing `key`")
        }
        let min_nodes_opt : Int32? = match em.get("min_nodes") {
          None => None
          Some(v) => {
            let parsed = parse_nonneg_int32_json(v, "min_nodes") catch {
              e =>
                return fail_case(
                  name,
                  "expect_explain.`min_nodes` invalid: \{e.message()}",
                )
            }
            Some(parsed)
          }
        }
        let contains_rule_opt : String? = match em.get("contains_rule") {
          None => None
          Some(String(rname)) => Some(rname)
          Some(_) =>
            return fail_case(
              name,
              "expect_explain.`contains_rule` must be a string",
            )
        }
        let proof_opt = try {
          let sch = find_rel_schema(eng, rel)
          let budget = new_node_budget(def.max_arena_cells())
          let kvals = decode_key_tuple_values(sch, key_j, false, budget)
          eng.explain(rel, kvals)
        } catch {
          e =>
            return fail_case(
              name,
              "expect_explain on `\{rel}` failed with `\{e.code()}`: \{e.message()}",
            )
        }
        let proof = match proof_opt {
          Some(p) => p
          None =>
            return fail_case(
              name,
              "expected provenance witness for `\{rel}` key \{key_j.stringify()}, got null",
            )
        }
        match min_nodes_opt {
          Some(min_n) => {
            let actual_n = proof_node_count(proof)
            if actual_n < min_n {
              return fail_case(
                name,
                "proof for `\{rel}` had \{actual_n} nodes (< min_nodes \{min_n})",
              )
            }
          }
          None => ()
        }
        match contains_rule_opt {
          Some(rname) =>
            if !proof_contains_rule(proof, rname) {
              return fail_case(
                name,
                "proof for `\{rel}` did not contain rule `\{rname}`",
              )
            }
          None => ()
        }
      }
    None => ()
  }

  { name, passed: true, failure: None }
}
