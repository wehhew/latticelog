///|
/// Structured JSON, table, Mermaid, tree, and OASIS SARIF 2.1.0 formatters for `wehhew/latticelog_cli`.

///|
fn j_obj(pairs : Array[(String, Json)]) -> Json {
  let m : Map[String, Json] = Map([], capacity=pairs.length())
  for pair in pairs {
    m[pair.0] = pair.1
  }
  Json::object(m)
}

///|
fn j_str(s : String) -> Json {
  safe_json_string(s)
}

///|
fn j_int(n : Int32) -> Json {
  Json::number(n.to_double(), repr=n.to_string())
}

///|
fn j_bool(b : Bool) -> Json {
  Json::boolean(b)
}

///|
fn error_kind_str(kind : @latticelog.ErrorKind) -> String {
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
    @latticelog.ErrorKind::.. => "UnknownError"
  }
}

///|
fn error_to_json(err : @latticelog.DatalogError) -> Json {
  let pairs : Array[(String, Json)] = [
    ("code", j_str(err.code())),
    ("kind", j_str(error_kind_str(err.kind()))),
    ("message", j_str(err.message())),
    ("diagnostic", j_str(err.format_diagnostic())),
  ]
  match err.span() {
    Some(sp) =>
      pairs.push(
        (
          "span",
          j_obj([
            ("offset", j_int(sp.offset)),
            ("length", j_int(sp.length)),
            ("line", j_int(sp.line)),
            ("column", j_int(sp.column)),
          ]),
        ),
      )
    None => ()
  }
  match err.hint() {
    Some(h) => pairs.push(("hint", j_str(h)))
    None => ()
  }
  j_obj(pairs)
}

///|
fn rel_decl_span_to_json(ds : @latticelog.RelDeclSpan) -> Json {
  j_obj([
    ("name", j_str(ds.name)),
    ("is_lattice", j_bool(ds.is_lattice)),
    (
      "span",
      j_obj([
        ("offset", j_int(ds.span.offset)),
        ("length", j_int(ds.span.length)),
        ("line", j_int(ds.span.line)),
        ("column", j_int(ds.span.column)),
      ]),
    ),
    (
      "name_span",
      j_obj([
        ("offset", j_int(ds.name_span.offset)),
        ("length", j_int(ds.name_span.length)),
        ("line", j_int(ds.name_span.line)),
        ("column", j_int(ds.name_span.column)),
      ]),
    ),
  ])
}

///|
fn diagnostic_report_to_json(
  file : String,
  rep : @latticelog.DiagnosticReport,
) -> Json {
  let diags : Array[Json] = []
  for d in rep.diagnostics {
    diags.push(error_to_json(d))
  }
  let spans : Array[Json] = []
  for ds in rep.decl_spans {
    spans.push(rel_decl_span_to_json(ds))
  }
  let pairs : Array[(String, Json)] = [
    ("ok", j_bool(rep.diagnostics.is_empty())),
    ("file", j_str(file)),
    ("diagnostics", Json::array(diags)),
    ("decl_spans", Json::array(spans)),
  ]
  match rep.plan {
    Some(p) => pairs.push(("plan", @json.ToJson::to_json(p)))
    None => pairs.push(("plan", Json::null()))
  }
  j_obj(pairs)
}

///|
fn stats_to_json(st : @latticelog.RunStats) -> Json {
  j_obj([
    ("iterations", j_int(st.iterations())),
    ("strata_evaluated", j_int(st.strata_evaluated())),
    ("total_facts", j_int(st.total_facts())),
    ("arena_cells", j_int(st.arena_cells())),
    ("index_entries", j_int(st.index_entries())),
    ("string_bytes", j_int(st.string_bytes())),
    ("proof_nodes", j_int(st.proof_nodes())),
    ("widening_applied", j_int(st.widening_applied())),
    ("narrowing_applied", j_int(st.narrowing_applied())),
    ("join_steps", j_str(st.join_steps().to_string())),
  ])
}

///|
fn json_cell_display(j : Json) -> String {
  match j {
    String(s) => s
    Number(d, repr=Some(r)) => {
      ignore(d)
      r
    }
    Number(d, repr=None) => d.to_string()
    True => "true"
    False => "false"
    Null => "null"
    _ => j.stringify()
  }
}

///|
fn write_spaces(sb : StringBuilder, count : Int) -> Unit {
  for _i = 0; _i < count; _i = _i + 1 {
    sb.write_char(' ')
  }
}

///|
fn write_dashes(sb : StringBuilder, count : Int) -> Unit {
  for _i = 0; _i < count; _i = _i + 1 {
    sb.write_char('-')
  }
}

///|
fn format_relation_table(
  rel : String,
  cols : Array[String],
  rows : Array[Json],
) -> String {
  let sb = StringBuilder()
  sb.write_string("== \{rel} (\{rows.length()} row(s)) ==\n")
  if cols.is_empty() {
    if rows.is_empty() {
      sb.write_string("(empty)\n")
    } else {
      sb.write_string("() x \{rows.length()}\n")
    }
    return sb.to_string()
  }
  let widths : Array[Int] = Array(capacity=cols.length())
  for c in cols {
    widths.push(c.length())
  }
  let cells : Array[Array[String]] = Array(capacity=rows.length())
  for row_j in rows {
    let row_cells : Array[String] = Array(capacity=cols.length())
    match row_j {
      Object(m) =>
        for i = 0; i < cols.length(); i = i + 1 {
          let txt = match m.get(cols[i]) {
            Some(v) => json_cell_display(v)
            None => ""
          }
          if txt.length() > widths[i] {
            widths[i] = txt.length()
          }
          row_cells.push(txt)
        }
      _ =>
        for i = 0; i < cols.length(); i = i + 1 {
          row_cells.push("")
        }
    }
    cells.push(row_cells)
  }
  // Header
  for i = 0; i < cols.length(); i = i + 1 {
    if i > 0 {
      sb.write_string(" | ")
    }
    sb.write_string(cols[i])
    write_spaces(sb, widths[i] - cols[i].length())
  }
  sb.write_char('\n')
  // Separator
  for i = 0; i < cols.length(); i = i + 1 {
    if i > 0 {
      sb.write_string("-+-")
    }
    write_dashes(sb, widths[i])
  }
  sb.write_char('\n')
  // Rows
  for row in cells {
    for i = 0; i < cols.length(); i = i + 1 {
      if i > 0 {
        sb.write_string(" | ")
      }
      sb.write_string(row[i])
      write_spaces(sb, widths[i] - row[i].length())
    }
    sb.write_char('\n')
  }
  sb.to_string()
}

///|
fn j_get_str(m : Map[String, Json], key : String) -> String? {
  match m.get(key) {
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
fn j_get_int(m : Map[String, Json], key : String) -> Int? {
  match m.get(key) {
    Some(Number(d, ..)) => Some(d.to_int())
    _ => None
  }
}

///|
fn j_get_arr(m : Map[String, Json], key : String) -> Array[Json]? {
  match m.get(key) {
    Some(Array(a)) => Some(a)
    _ => None
  }
}

///|
fn j_get_obj(m : Map[String, Json], key : String) -> Map[String, Json]? {
  match m.get(key) {
    Some(Object(o)) => Some(o)
    _ => None
  }
}

///|
fn escape_mermaid_label(s : String) -> String {
  let sb = StringBuilder(capacity=s.length() + 16)
  let n = s.length()
  for i = 0; i < n; i = i + 1 {
    let cu = s.unsafe_get(i)
    if cu == '&' {
      sb.write_string("&amp;")
    } else if cu == '#' {
      sb.write_string("&#35;")
    } else if cu == '"' {
      sb.write_string("&quot;")
    } else if cu == '<' {
      sb.write_string("&lt;")
    } else if cu == '>' {
      sb.write_string("&gt;")
    } else if cu == '[' {
      sb.write_string("&#91;")
    } else if cu == ']' {
      sb.write_string("&#93;")
    } else if cu == '`' {
      sb.write_string("&#96;")
    } else if cu == '\n' || cu == '\r' {
      sb.write_char(' ')
    } else {
      sb.write_char(cu.to_int().unsafe_to_char())
    }
  }
  sb.to_string()
}

///|
fn describe_proof_node(node : Map[String, Json]) -> String {
  let node_type = j_get_str(node, "type").unwrap_or("Unknown")
  match node_type {
    "EdbFact" => {
      let rel = j_get_str(node, "rel").unwrap_or("?")
      let key = match j_get_arr(node, "key") {
        Some(a) => Json::array(a).stringify()
        None => "[]"
      }
      match node.get("value") {
        Some(v) if !(v is Null) => "EDB \{rel}\{key} = \{v.stringify()}"
        _ => "EDB \{rel}\{key}"
      }
    }
    "RuleDerivation" => {
      let rule = match j_get_str(node, "rule_name") {
        Some(r) if !r.is_empty() => r
        _ => {
          let rid = j_get_int(node, "rule_id").unwrap_or(0)
          "rule#\{rid}"
        }
      }
      let head_desc = match j_get_obj(node, "head") {
        Some(h) => {
          let rel = j_get_str(h, "rel").unwrap_or("?")
          let key = match j_get_arr(h, "key") {
            Some(a) => Json::array(a).stringify()
            None => "[]"
          }
          match h.get("value") {
            Some(v) if !(v is Null) => "\{rel}\{key} = \{v.stringify()}"
            _ => "\{rel}\{key}"
          }
        }
        None => ""
      }
      "Rule \{rule}: \{head_desc}"
    }
    "LatticeJoin" => {
      let rel = j_get_str(node, "rel").unwrap_or("?")
      let val = match node.get("value") {
        Some(v) => v.stringify()
        None => "?"
      }
      "Join \{rel} -> \{val}"
    }
    "Widened" => {
      let rel = j_get_str(node, "rel").unwrap_or("?")
      let after = match node.get("widened_value") {
        Some(v) => v.stringify()
        None => "?"
      }
      "Widened \{rel} -> \{after}"
    }
    "Narrowed" => {
      let rel = j_get_str(node, "rel").unwrap_or("?")
      let after = match node.get("narrowed_value") {
        Some(v) => v.stringify()
        None => "?"
      }
      "Narrowed \{rel} -> \{after}"
    }
    "NegatedAbsence" => {
      let rel = j_get_str(node, "rel").unwrap_or("?")
      let key_pat = match j_get_arr(node, "key_pattern") {
        Some(a) => Json::array(a).stringify()
        None => "[]"
      }
      "Not \{rel}\{key_pat}"
    }
    _ => node_type
  }
}

///|
fn proof_node_children(node : Map[String, Json]) -> Array[Int] {
  let out : Array[Int] = []
  let push_id = fn(opt : Json?) {
    match opt {
      Some(Number(d, ..)) => out.push(d.to_int())
      _ => ()
    }
  }
  for arr_key in ["premises", "negations", "inputs"] {
    match j_get_arr(node, arr_key) {
      Some(arr) =>
        for item in arr {
          push_id(Some(item))
        }
      None => ()
    }
  }
  for single_key in ["prev_node", "trigger_node", "prior_node", "rhs_node"] {
    push_id(node.get(single_key))
  }
  out
}

///|
fn parse_proof_nodes_map(
  pm : Map[String, Json],
) -> (Array[Int], Map[Int, Map[String, Json]]) {
  let ids : Array[Int] = []
  let by_id : Map[Int, Map[String, Json]] = Map([])
  match j_get_obj(pm, "nodes") {
    Some(nodes_obj) =>
      nodes_obj.each((k, n_j) => match n_j {
        Object(nm) => {
          let id_opt : Int64? = Some(parse_strict_decimal_i64_str(k)) catch {
            _ => None
          }
          match id_opt {
            Some(v) if v >= 0L && v <= 2_147_483_647L => {
              let id = v.to_int()
              ids.push(id)
              by_id[id] = nm
            }
            _ => ()
          }
        }
        _ => ()
      })
    None => ()
  }
  ids.sort()
  (ids, by_id)
}

///|
fn format_proof_mermaid(rel : String, proof : Json) -> String {
  let sb = StringBuilder()
  sb.write_string("flowchart TD\n")
  sb.write_string("  %% Proof DAG for \{escape_mermaid_label(rel)}\n")
  guard proof is Object(pm) else { return sb.to_string() }
  let (ids, by_id) = parse_proof_nodes_map(pm)
  for id in ids {
    let nm = by_id.get(id).unwrap()
    let label = escape_mermaid_label(describe_proof_node(nm))
    sb.write_string("  n\{id}[\"\{label}\"]\n")
  }
  for id in ids {
    let nm = by_id.get(id).unwrap()
    for child in proof_node_children(nm) {
      if by_id.contains(child) {
        sb.write_string("  n\{id} --> n\{child}\n")
      }
    }
  }
  sb.to_string()
}

///|
fn format_proof_tree(rel : String, proof : Json) -> String {
  let sb = StringBuilder()
  guard proof is Object(pm) else {
    sb.write_string("(no proof for \{rel})\n")
    return sb.to_string()
  }
  let root_id = j_get_int(pm, "root").unwrap_or(-1)
  let (ids, by_id) = parse_proof_nodes_map(pm)
  if !by_id.contains(root_id) {
    sb.write_string("(empty proof for \{rel})\n")
    return sb.to_string()
  }
  // Explicit stack for iterative DAG-safe tree rendering (prevents exponential blowup / stack overflow)
  let visited : Map[Int, Bool] = Map([], capacity=ids.length())
  let stack : Array[(Int, String, Bool, Bool)] = [(root_id, "", true, true)]
  while !stack.is_empty() {
    let (nid, prefix, is_last, is_root) = stack.unsafe_pop()
    let branch = if is_root {
      ""
    } else if is_last {
      "`-- "
    } else {
      "|-- "
    }
    match by_id.get(nid) {
      None => sb.write_string("\{prefix}\{branch}#\{nid} <missing>\n")
      Some(nm) => {
        let desc = describe_proof_node(nm)
        if visited.contains(nid) {
          sb.write_string("\{prefix}\{branch}#\{nid} [ref] \{desc}\n")
        } else {
          visited[nid] = true
          sb.write_string("\{prefix}\{branch}#\{nid} \{desc}\n")
          let children = proof_node_children(nm)
          let child_prefix = if is_root {
            ""
          } else if is_last {
            prefix + "    "
          } else {
            prefix + "|   "
          }
          // Push children in reverse so index 0 pops first
          let mut i = children.length() - 1
          while i >= 0 {
            stack.push(
              (children[i], child_prefix, i == children.length() - 1, false),
            )
            i = i - 1
          }
        }
      }
    }
  }
  sb.to_string()
}

///|
fn is_unreserved_uri_byte(b : Int) -> Bool {
  (b >= 0x41 && b <= 0x5A) ||
  (b >= 0x61 && b <= 0x7A) ||
  (b >= 0x30 && b <= 0x39) ||
  b == 0x2D ||
  b == 0x2E ||
  b == 0x5F ||
  b == 0x7E
}

///|
fn upper_hex_nibble(n : Int) -> Char {
  if n < 10 {
    (0x30 + n).unsafe_to_char()
  } else {
    (0x41 + (n - 10)).unsafe_to_char()
  }
}

///|
/// Normalizes a filesystem path into a canonical RFC 3986 / SARIF 2.1.0 §3.4.3
/// relative URI: trims whitespace, normalizes `\` -> `/`, strips leading Windows
/// drive letters (`C:`), collapses `.` and `..` segments with a stack, and
/// percent-encodes non-unreserved UTF-8 bytes using uppercase hex (`%20`, `%3A`).
/// Returns `None` when the normalized path has no segments.
fn encode_sarif_uri_opt(raw : String) -> String? {
  let trimmed = raw.trim().to_owned()
  if trimmed.is_empty() {
    return None
  }
  // Normalize backslashes to forward slashes
  let norm = StringBuilder(capacity=trimmed.length())
  for i = 0; i < trimmed.length(); i = i + 1 {
    let cu = trimmed.unsafe_get(i)
    if cu == '\\' {
      norm.write_char('/')
    } else {
      norm.write_char(cu.to_int().unsafe_to_char())
    }
  }
  let s = norm.to_string()
  // Strip leading Windows drive prefix (e.g. "C:" or "C:/")
  let start = if s.length() >= 2 &&
    ((s.unsafe_get(0) >= 'A' && s.unsafe_get(0) <= 'Z') ||
    (s.unsafe_get(0) >= 'a' && s.unsafe_get(0) <= 'z')) &&
    s.unsafe_get(1) == ':' {
    2
  } else {
    0
  }
  let path_part = s[start:].to_owned()
  // Stack-based dot-segment collapse (never emits leading/dangling `..` or `.`)
  let segs : Array[String] = []
  for seg_sv in path_part.split("/") {
    let seg = seg_sv.to_owned()
    if seg.is_empty() || seg == "." {
      continue
    }
    if seg == ".." {
      if !segs.is_empty() {
        let _ = segs.pop()
      }
      continue
    }
    segs.push(seg)
  }
  if segs.is_empty() {
    return None
  }
  let sb = StringBuilder(capacity=path_part.length() + 16)
  for idx = 0; idx < segs.length(); idx = idx + 1 {
    if idx > 0 {
      sb.write_char('/')
    }
    let bytes = @utf8.encode(segs[idx])
    for i = 0; i < bytes.length(); i = i + 1 {
      let b = bytes[i].to_int()
      if is_unreserved_uri_byte(b) {
        sb.write_char(b.unsafe_to_char())
      } else {
        sb.write_char('%')
        sb.write_char(upper_hex_nibble((b >> 4) & 0x0F))
        sb.write_char(upper_hex_nibble(b & 0x0F))
      }
    }
  }
  Some(sb.to_string())
}

///|
fn row_extract_uri(row : Map[String, Json], fallback_uri : String) -> String {
  for k in ["file", "path", "uri", "source_file", "location"] {
    match j_get_str(row, k) {
      Some(s) =>
        match encode_sarif_uri_opt(s) {
          Some(u) => return u
          None => ()
        }
      _ => ()
    }
  }
  fallback_uri
}

///|
fn row_extract_line(row : Map[String, Json]) -> Int? {
  for k in ["line", "start_line", "startLine"] {
    match row.get(k) {
      Some(Number(d, ..)) =>
        if !d.is_nan() &&
          !d.is_inf() &&
          d == d.trunc() &&
          d >= 1.0 &&
          d <= 2147483647.0 {
          return Some(d.to_int())
        }
      Some(String(s)) => {
        let n_opt : Int64? = Some(parse_strict_decimal_i64_str(s)) catch {
          _ => None
        }
        match n_opt {
          Some(v) if v >= 1L && v <= 2_147_483_647L => return Some(v.to_int())
          _ => ()
        }
      }
      _ => ()
    }
  }
  None
}

///|
fn format_sarif_210(
  program_file : String,
  results_by_rel : Array[(String, Array[Json])],
) -> Json {
  let fallback_uri = encode_sarif_uri_opt(program_file).unwrap_or("program.dl")
  let rules : Array[Json] = []
  let results : Array[Json] = []
  let seen_rules : Map[String, Int] = Map([])
  for entry in results_by_rel {
    let (rel_name, rows) = entry
    let rule_idx = match seen_rules.get(rel_name) {
      Some(i) => i
      None => {
        let idx = rules.length()
        seen_rules[rel_name] = idx
        rules.push(
          j_obj([
            ("id", j_str(rel_name)),
            ("name", j_str(rel_name)),
            (
              "shortDescription",
              j_obj([("text", j_str("Derived LatticeLog relation \{rel_name}"))]),
            ),
            ("defaultConfiguration", j_obj([("level", j_str("warning"))])),
          ]),
        )
        idx
      }
    }
    for row_j in rows {
      let (uri, line_opt, msg_text) = match row_j {
        Object(m) =>
          (
            row_extract_uri(m, fallback_uri),
            row_extract_line(m),
            "\{rel_name}: \{row_j.stringify()}",
          )
        _ => (fallback_uri, None, "\{rel_name}: \{row_j.stringify()}")
      }
      let phys_pairs : Array[(String, Json)] = [
        ("artifactLocation", j_obj([("uri", j_str(uri))])),
      ]
      match line_opt {
        Some(ln) => phys_pairs.push(("region", j_obj([("startLine", j_int(ln))])))
        None => ()
      }
      results.push(
        j_obj([
          ("ruleId", j_str(rel_name)),
          ("ruleIndex", j_int(rule_idx)),
          ("level", j_str("warning")),
          ("message", j_obj([("text", j_str(msg_text))])),
          (
            "locations",
            Json::array([j_obj([("physicalLocation", j_obj(phys_pairs))])]),
          ),
        ]),
      )
    }
  }
  j_obj([
    (
      "$schema",
      j_str(
        "https://json.schemastore.org/sarif-2.1.0.json",
      ),
    ),
    ("version", j_str("2.1.0")),
    (
      "runs",
      Json::array([
        j_obj([
          (
            "tool",
            j_obj([
              (
                "driver",
                j_obj([
                  ("name", j_str("latticelog")),
                  ("version", j_str(@latticelog.version())),
                  (
                    "informationUri",
                    j_str("https://github.com/wehhew/latticelog"),
                  ),
                  ("rules", Json::array(rules)),
                ]),
              ),
            ]),
          ),
          ("results", Json::array(results)),
        ]),
      ]),
    ),
  ])
}
