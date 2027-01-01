///|
/// Async native/wasm CLI entrypoint for `wehhew/latticelog_cli`.

///|
const MaxLineBytes : Int32 = 16 * 1024 * 1024

///|
priv enum LineRead {
  Eof
  TooLong
  InvalidUtf8
  Line(String)
}

///|
priv struct BoundedLineReader {
  buf : Array[Byte]
  mut pos : Int32
  mut eof : Bool
}

///|
fn BoundedLineReader::new() -> BoundedLineReader {
  { buf: [], pos: 0, eof: false }
}

///|
async fn BoundedLineReader::next_line(self : BoundedLineReader) -> LineRead {
  let out : Array[Byte] = []
  let mut overflowing = false
  while true {
    if self.pos >= self.buf.length() {
      if self.eof {
        if overflowing {
          return TooLong
        }
        if out.is_empty() {
          return Eof
        }
        let s = @utf8.decode(Bytes::from_array(out)) catch {
          _ => return InvalidUtf8
        }
        return Line(s)
      }
      self.buf.clear()
      self.pos = 0
      let chunk_opt = @stdio.stdin.read() catch { _ => None }
      match chunk_opt {
        None => self.eof = true
        Some(chunk) =>
          if chunk.is_empty() {
            self.eof = true
          } else {
            for i = 0; i < chunk.length(); i = i + 1 {
              self.buf.push(chunk[i])
            }
          }
      }
      continue
    }
    let b = self.buf[self.pos]
    self.pos += 1
    if b == b'\n' {
      if overflowing {
        return TooLong
      }
      if !out.is_empty() && out[out.length() - 1] == b'\r' {
        let _ = out.pop()
      }
      let s = @utf8.decode(Bytes::from_array(out)) catch {
        _ => return InvalidUtf8
      }
      return Line(s)
    }
    if !overflowing {
      if out.length() >= MaxLineBytes {
        overflowing = true
        out.clear()
      } else {
        out.push(b)
      }
    }
  }
  Eof
}

///|
async fn write_stdout(s : String) -> Unit {
  @stdio.stdout.text.write(s) catch {
    _ => ()
  }
}

///|
async fn write_stderr(s : String) -> Unit {
  @stdio.stderr.text.write(s) catch {
    _ => ()
  }
}

///|
async fn read_file_or_err(path : String) -> Result[String, String] {
  let txt = @fs.read_text(path) catch {
    err => return Err("failed to read `\{path}`: \{err}")
  }
  Ok(txt)
}

///|
async fn run_check_cmd(args : CheckArgs) -> Int32 {
  let src = match read_file_or_err(args.file) {
    Ok(s) => s
    Err(m) => {
      write_stderr("latticelog check: \{m}\n")
      return 1
    }
  }
  let rep = @latticelog.validate_program_diagnostics(src)
  let ok = rep.diagnostics.is_empty()
  if args.format == "json" {
    write_stdout(diagnostic_report_to_json(args.file, rep).stringify() + "\n")
  } else if ok {
    match rep.plan {
      Some(p) =>
        write_stdout(
          "OK: \{args.file} (\{p.relations.length()} relation(s), \{p.rule_count} rule(s), \{p.strata.length()} stratum/strata)\n",
        )
      None => write_stdout("OK: \{args.file}\n")
    }
  } else {
    for d in rep.diagnostics {
      write_stderr(d.format_diagnostic() + "\n")
    }
  }
  if ok { 0 } else { 1 }
}

///|
async fn run_eval_cmd(args : EvalArgs) -> Int32 {
  let src = match read_file_or_err(args.file) {
    Ok(s) => s
    Err(m) => {
      write_stderr("latticelog eval: \{m}\n")
      return 1
    }
  }
  let facts_opt : String? = match args.facts_file {
    Some(fp) =>
      match read_file_or_err(fp) {
        Ok(s) => Some(s)
        Err(m) => {
          write_stderr("latticelog eval: \{m}\n")
          return 1
        }
      }
    None => None
  }
  let shred_opt : String? = match args.shred_file {
    Some(sp) =>
      match read_file_or_err(sp) {
        Ok(s) => Some(s)
        Err(m) => {
          write_stderr("latticelog eval: \{m}\n")
          return 1
        }
      }
    None => None
  }

  let need_prov = args.provenance
  let def = @latticelog.EngineConfig::default()
  let cfg = @latticelog.EngineConfig::new(enable_provenance=need_prov)
  let eng = @latticelog.Engine::new(config=cfg)

  let output_res : Result[String, @latticelog.DatalogError] = try {
    eng.load_program(src)
    match facts_opt {
      Some(ftxt) =>
        ignore(
          ingest_facts_into_engine(eng, ftxt, shred_opt, def.max_arena_cells()),
        )
      None => ()
    }
    let stats = eng.run()
    let summary = eng.explain_plan()
    let target_rels : Array[String] = if args.queries.is_empty() {
      let all : Array[String] = []
      for sch in summary.relations {
        all.push(sch.name)
      }
      all
    } else {
      let dedup : Array[String] = []
      let seen : Map[String, Bool] = Map([])
      for q in args.queries {
        if !seen.contains(q) {
          seen[q] = true
          dedup.push(q)
        }
      }
      dedup
    }

    let results_by_rel : Array[(String, Array[Json])] = []
    let results_obj_pairs : Array[(String, Json)] = []
    for rel in target_rels {
      let rows_j = eng.query_json(rel, int_encoding=AsString)
      let rows_arr = match rows_j {
        Array(a) => a
        _ => []
      }
      results_by_rel.push((rel, rows_arr))
      results_obj_pairs.push((rel, rows_j))
    }

    match args.format {
      "json" => {
        let out = j_obj([
          ("ok", j_bool(true)),
          ("stats", stats_to_json(stats)),
          ("results", j_obj(results_obj_pairs)),
        ])
        Ok(out.stringify() + "\n")
      }
      "sarif" => {
        let sarif = format_sarif_210(args.file, results_by_rel)
        Ok(sarif.stringify() + "\n")
      }
      _ => {
        let sb = StringBuilder()
        for entry in results_by_rel {
          let (rel, rows_arr) = entry
          let sch = find_rel_schema(eng, rel)
          let cols = schema_all_col_names(sch)
          sb.write_string(format_relation_table(rel, cols, rows_arr))
        }
        Ok(sb.to_string())
      }
    }
  } catch {
    e => Err(e)
  }

  match output_res {
    Ok(text) => {
      write_stdout(text)
      0
    }
    Err(e) => {
      if args.format == "json" {
        write_stdout(
          j_obj([("ok", j_bool(false)), ("error", error_to_json(e))]).stringify() +
          "\n",
        )
      } else {
        write_stderr(e.format_diagnostic() + "\n")
      }
      1
    }
  }
}

///|
async fn run_explain_cmd(args : ExplainArgs) -> Int32 {
  let src = match read_file_or_err(args.file) {
    Ok(s) => s
    Err(m) => {
      write_stderr("latticelog explain: \{m}\n")
      return 1
    }
  }
  let facts_opt : String? = match args.facts_file {
    Some(fp) =>
      match read_file_or_err(fp) {
        Ok(s) => Some(s)
        Err(m) => {
          write_stderr("latticelog explain: \{m}\n")
          return 1
        }
      }
    None => None
  }
  let shred_opt : String? = match args.shred_file {
    Some(sp) =>
      match read_file_or_err(sp) {
        Ok(s) => Some(s)
        Err(m) => {
          write_stderr("latticelog explain: \{m}\n")
          return 1
        }
      }
    None => None
  }

  let def = @latticelog.EngineConfig::default()
  let cfg = @latticelog.EngineConfig::new(enable_provenance=true)
  let eng = @latticelog.Engine::new(config=cfg)

  let res : Result[Json?, @latticelog.DatalogError] = try {
    eng.load_program(src)
    match facts_opt {
      Some(ftxt) =>
        ignore(
          ingest_facts_into_engine(eng, ftxt, shred_opt, def.max_arena_cells()),
        )
      None => ()
    }
    ignore(eng.run())
    let sch = find_rel_schema(eng, args.rel)
    let key_j = parse_json_strict(args.key_json)
    let budget = new_node_budget(def.max_arena_cells())
    let kvals = decode_key_tuple_values(sch, key_j, false, budget)
    Ok(eng.explain(args.rel, kvals))
  } catch {
    e => Err(e)
  }

  match res {
    Err(e) => {
      if args.format == "json" {
        write_stdout(
          j_obj([("ok", j_bool(false)), ("error", error_to_json(e))]).stringify() +
          "\n",
        )
      } else {
        write_stderr(e.format_diagnostic() + "\n")
      }
      1
    }
    Ok(None) => {
      if args.format == "json" {
        write_stdout(
          j_obj([("ok", j_bool(true)), ("found", j_bool(false)), ("proof", Json::null())]).stringify() +
          "\n",
        )
      } else if args.format == "mermaid" {
        write_stdout(
          "flowchart TD\n  %% No derivation found for \{escape_mermaid_label(args.rel)}(\{escape_mermaid_label(args.key_json)})\n",
        )
      } else {
        write_stdout("No derivation found for \{args.rel}(\{args.key_json})\n")
      }
      0
    }
    Ok(Some(proof)) => {
      match args.format {
        "json" =>
          write_stdout(
            j_obj([("ok", j_bool(true)), ("found", j_bool(true)), ("proof", proof)]).stringify() +
            "\n",
          )
        "mermaid" => write_stdout(format_proof_mermaid(args.rel, proof))
        _ => write_stdout(format_proof_tree(args.rel, proof))
      }
      0
    }
  }
}

///|
async fn discover_test_files(target : String) -> Result[Array[String], String] {
  let k = @fs.kind(target) catch {
    err => return Err("cannot stat `\{target}`: \{err}")
  }
  match k {
    Regular => Ok([target])
    Directory => {
      let entries = @fs.readdir(target, sort=true) catch {
        err => return Err("cannot list directory `\{target}`: \{err}")
      }
      let found : Array[String] = []
      for name in entries {
        if name.has_suffix(".test.json") ||
          (name.has_prefix("test_") && name.has_suffix(".json")) {
          found.push(join_rel_path(target, name))
        }
      }
      if found.is_empty() {
        Err("no `*.test.json` or `test_*.json` test specs found in `\{target}`")
      } else {
        Ok(found)
      }
    }
    _ => Err("test target `\{target}` must be a regular file or directory")
  }
}

///|
async fn run_test_cmd(args : TestArgs) -> Int32 {
  let files = match discover_test_files(args.target) {
    Ok(fs) => fs
    Err(m) => {
      write_stderr("latticelog test: \{m}\n")
      return 1
    }
  }
  let outcomes : Array[TestCaseOutcome] = []
  let mut passed : Int32 = 0
  let mut failed : Int32 = 0

  for spec_path in files {
    let base_dir = path_dirname(spec_path)
    let raw = match read_file_or_err(spec_path) {
      Ok(s) => s
      Err(m) => {
        outcomes.push({ name: spec_path, passed: false, failure: Some(m) })
        failed = failed + 1
        continue
      }
    }
    let parsed_opt : Result[Json, @latticelog.DatalogError] = try {
      Ok(parse_json_strict(raw))
    } catch {
      e => Err(e)
    }
    let spec_obj = match parsed_opt {
      Ok(Object(m)) => m
      Ok(_) => {
        outcomes.push({
          name: spec_path,
          passed: false,
          failure: Some("test spec root must be a JSON object"),
        })
        failed = failed + 1
        continue
      }
      Err(e) => {
        outcomes.push({
          name: spec_path,
          passed: false,
          failure: Some("invalid JSON in `\{spec_path}`: \{e.message()}"),
        })
        failed = failed + 1
        continue
      }
    }
    let suite_name = j_get_str(spec_obj, "name").unwrap_or(spec_path)
    let cases = match j_get_arr(spec_obj, "cases") {
      Some(arr) if !arr.is_empty() => arr
      _ => {
        outcomes.push({
          name: suite_name,
          passed: false,
          failure: Some("test spec `\{spec_path}` must have a non-empty `cases` array"),
        })
        failed = failed + 1
        continue
      }
    }
    for idx = 0; idx < cases.length(); idx = idx + 1 {
      let c_j = cases[idx]
      guard c_j is Object(cm) else {
        outcomes.push({
          name: "\{suite_name}#\{idx}",
          passed: false,
          failure: Some("test case #\{idx} must be a JSON object"),
        })
        failed = failed + 1
        continue
      }
      let cname = "\{suite_name}::" + j_get_str(cm, "name").unwrap_or("case_\{idx}")
      let prog_res : Result[String, String] = match cm.get("program") {
        Some(String(p)) => Ok(p)
        Some(_) => Err("`program` must be a string")
        None =>
          match cm.get("program_file") {
            Some(String(pf)) => read_file_or_err(join_rel_path(base_dir, pf))
            Some(_) => Err("`program_file` must be a string")
            None => Err("test case missing `program` or `program_file`")
          }
      }
      let program = match prog_res {
        Ok(p) => p
        Err(m) => {
          outcomes.push({ name: cname, passed: false, failure: Some(m) })
          failed = failed + 1
          continue
        }
      }
      let facts_file_text : String? = match cm.get("facts_file") {
        Some(String(ff)) =>
          match read_file_or_err(join_rel_path(base_dir, ff)) {
            Ok(s) => Some(s)
            Err(m) => {
              outcomes.push({ name: cname, passed: false, failure: Some(m) })
              failed = failed + 1
              continue
            }
          }
        Some(_) => {
          outcomes.push({
            name: cname,
            passed: false,
            failure: Some("`facts_file` must be a string"),
          })
          failed = failed + 1
          continue
        }
        None => None
      }
      let shred_spec_text : String? = match cm.get("shred_file") {
        Some(String(sf)) =>
          if facts_file_text is None {
            outcomes.push({
              name: cname,
              passed: false,
              failure: Some("`shred_file` requires `facts_file`"),
            })
            failed = failed + 1
            continue
          } else {
            match read_file_or_err(join_rel_path(base_dir, sf)) {
              Ok(s) => Some(s)
              Err(m) => {
                outcomes.push({ name: cname, passed: false, failure: Some(m) })
                failed = failed + 1
                continue
              }
            }
          }
        Some(_) => {
          outcomes.push({
            name: cname,
            passed: false,
            failure: Some("`shred_file` must be a string"),
          })
          failed = failed + 1
          continue
        }
        None => None
      }
      let outcome = evaluate_test_case(
        cname,
        program,
        cm,
        facts_file_text,
        shred_spec_text,
      )
      if outcome.passed {
        passed = passed + 1
      } else {
        failed = failed + 1
      }
      outcomes.push(outcome)
    }
  }

  let all_ok = failed == 0 && passed > 0
  if args.format == "json" {
    let cases_j : Array[Json] = []
    for o in outcomes {
      let ps : Array[(String, Json)] = [
        ("name", j_str(o.name)),
        ("passed", j_bool(o.passed)),
      ]
      match o.failure {
        Some(f) => ps.push(("failure", j_str(f)))
        None => ()
      }
      cases_j.push(j_obj(ps))
    }
    let summary = j_obj([
      ("ok", j_bool(all_ok)),
      ("passed", j_int(passed)),
      ("failed", j_int(failed)),
      ("cases", Json::array(cases_j)),
    ])
    write_stdout(summary.stringify() + "\n")
  } else {
    for o in outcomes {
      if o.passed {
        write_stdout("[PASS] \{o.name}\n")
      } else {
        let msg = o.failure.unwrap_or("failed")
        write_stdout("[FAIL] \{o.name}: \{msg}\n")
      }
    }
    write_stdout("Summary: \{passed} passed, \{failed} failed\n")
  }
  if all_ok { 0 } else { 1 }
}

///|
async fn run_gen_cmd(args : GenArgs) -> Int32 {
  let src = match read_file_or_err(args.file) {
    Ok(s) => s
    Err(m) => {
      write_stderr("latticelog gen: \{m}\n")
      return 1
    }
  }
  let generated = try {
    normalize_lf(generate_bindings_for_lang(src, args.lang))
  } catch {
    e => {
      write_stderr(e.format_diagnostic() + "\n")
      return 1
    }
  }
  if args.check {
    let out_path = args.out_file.unwrap()
    let existing = match read_file_or_err(out_path) {
      Ok(s) => normalize_lf(s)
      Err(m) => {
        write_stderr("latticelog gen --check: \{m}\n")
        return 1
      }
    }
    if existing == generated {
      write_stdout("Up to date: \{out_path}\n")
      return 0
    } else {
      write_stderr(
        "latticelog gen --check: drift detected in `\{out_path}` (re-run `latticelog gen \{args.file} --lang \{args.lang} --out \{out_path}`)\n",
      )
      return 1
    }
  }
  match args.out_file {
    Some(out_path) => {
      @fs.write_text(out_path, generated, create_mode=CreateOrTruncate) catch {
        err => {
          write_stderr("latticelog gen: failed to write `\{out_path}`: \{err}\n")
          return 1
        }
      }
      write_stdout("Generated \{args.lang} bindings -> \{out_path}\n")
      0
    }
    None => {
      write_stdout(generated)
      0
    }
  }
}

///|
async fn run_serve_jsonl_cmd() -> Unit {
  let pool = CliHandlePool::new()
  let reader = BoundedLineReader::new()
  while true {
    let raw_line = match reader.next_line() {
      Eof => break
      TooLong => {
        let resp = rpc_err_msg(
          Json::null(),
          "E017",
          "ResourceLimitExceeded",
          "serve-jsonl request line exceeds 16 MiB limit",
        )
        @stdio.stdout.text.write(resp.stringify() + "\n") catch {
          _ => break
        }
        continue
      }
      InvalidUtf8 => {
        let resp = rpc_err_msg(
          Json::null(),
          "E013",
          "InvalidJson",
          "serve-jsonl request line contains invalid UTF-8",
        )
        @stdio.stdout.text.write(resp.stringify() + "\n") catch {
          _ => break
        }
        continue
      }
      Line(s) => s
    }
    let line = raw_line.trim().to_owned()
    if line.is_empty() {
      continue
    }
    let parsed = @json.parse(line, preserve_number_repr=true) catch {
      err => {
        let resp = rpc_err_msg(
          Json::null(),
          "E013",
          "InvalidJson",
          "JSON parse error: \{err}",
        )
        @stdio.stdout.text.write(resp.stringify() + "\n") catch {
          _ => break
        }
        continue
      }
    }
    let (resp, should_exit) = pool.handle_rpc(parsed)
    @stdio.stdout.text.write(resp.stringify() + "\n") catch {
      _ => break
    }
    if should_exit {
      break
    }
  }
}

///|
async fn main {
  let args = @env.args()
  match parse_cli_args(args) {
    ShowVersion => write_stdout("latticelog \{@latticelog.version()}\n")
    ShowHelp => write_stdout(cli_usage_text())
    CmdCheck(cfg) => {
      let code = run_check_cmd(cfg)
      if code != 0 {
        @env.exit(code)
      }
    }
    CmdEval(cfg) => {
      let code = run_eval_cmd(cfg)
      if code != 0 {
        @env.exit(code)
      }
    }
    CmdTest(cfg) => {
      let code = run_test_cmd(cfg)
      if code != 0 {
        @env.exit(code)
      }
    }
    CmdExplain(cfg) => {
      let code = run_explain_cmd(cfg)
      if code != 0 {
        @env.exit(code)
      }
    }
    CmdGen(cfg) => {
      let code = run_gen_cmd(cfg)
      if code != 0 {
        @env.exit(code)
      }
    }
    CmdServeJsonl => run_serve_jsonl_cmd()
    CmdError(msg) => {
      write_stderr("latticelog error: \{msg}\n")
      @env.exit(2)
    }
  }
}
