///|
fn is_valid_ident_prefix(prefix : String) -> Bool {
  if prefix.length() == 0 {
    return true
  }
  let c0 = prefix.unsafe_get(0)
  let ok0 = (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_'
  if !ok0 {
    return false
  }
  for i = 1; i < prefix.length(); i = i + 1 {
    let c = prefix.unsafe_get(i)
    let ok = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '_'
    if !ok {
      return false
    }
  }
  true
}

///|
fn verify_doc_rel_schema(
  sch : RelSchema,
  expected_cols : Array[ColType],
) -> Unit raise DatalogError {
  if sch.lattice is Some(_) || sch.key_cols.length() != expected_cols.length() {
    raise DatalogError::type_mismatch(
      "existing relation `\{sch.name}` does not match load_json_doc schema",
    )
  }
  for i = 0; i < expected_cols.length(); i = i + 1 {
    if sch.key_cols[i].1 != expected_cols[i] {
      raise DatalogError::type_mismatch(
        "existing relation `\{sch.name}` column \{i} type mismatch for load_json_doc",
      )
    }
  }
}

///|
/// Loads structured JSON rows (`Json::Array` of `Json::Object`) atomically into `rel`.
///
/// Returns the number of newly added EDB rows; on any error rolls back `ValTable` cleanly
/// without mutating tables or setting `aborted`.
pub fn Engine::load_json_rows(
  self : Engine,
  rel : String,
  rows : Json,
  strict_keys~ : Bool = false,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  guard rows is Array(arr) else {
    raise DatalogError::make(
      InvalidJson,
      "load_json_rows expects top-level JSON array",
    )
  }
  if arr.length() == 0 {
    return 0
  }
  let sch = self.schemas[rid]
  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)
  let stager = new_fact_batch_stager(self.tables.length())
  for item in arr {
    stager.stage_row(
      self,
      rid,
      decode_json_row_for_schema(sch, item, self.vt, strict_keys),
      false,
    )
  }
  stager.commit(self)
}

///|
/// Parses a JSON array string with `preserve_number_repr=true` and atomically loads rows into `rel`.
///
/// Preserves exact `Int64` keys beyond `2^53` via RFC 8259 decimal decoding.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program("rel Event(trace_id: Int, svc: Str).")
///   let n = eng.load_json_str_rows(
///     "Event", "[{\"trace_id\":9007199254740993,\"svc\":\"auth\"}]",
///   )
///   assert_eq(n, 1)
///   assert_eq(eng.query("Event"), [[Int(9007199254740993L), Str("auth")]])
/// }
/// ```
pub fn Engine::load_json_str_rows(
  self : Engine,
  rel : String,
  json_str : StringView,
  strict_keys~ : Bool = false,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let parsed = parse_json_strict(json_str)
  self.load_json_rows(rel, parsed, strict_keys~)
}

///|
fn Engine::resolve_col_encodings(
  self : Engine,
  rid : Int32,
  int_encoding : JsonIntEncoding,
  col_encodings : Map[String, JsonIntEncoding]?,
) -> (Array[String], FixedArray[JsonIntEncoding]) raise DatalogError {
  let names = self.col_names_for(rid)
  let encs = FixedArray::make(names.length(), int_encoding)
  if col_encodings is Some(cmap) {
    let name_to_idx : Map[String, Int32] = Map([])
    for i = 0; i < names.length(); i = i + 1 {
      name_to_idx[names[i]] = i
    }
    let mut min_bad : String? = None
    cmap.each((k, enc) => {
      match name_to_idx.get(k) {
        Some(ci) => encs.unsafe_set(ci, enc)
        None =>
          match min_bad {
            None => min_bad = Some(k)
            Some(cur) => if k.lexical_compare(cur) < 0 { min_bad = Some(k) }
          }
      }
    })
    if min_bad is Some(bk) {
      let hint = match suggest_closest(bk, names) {
        Some(sug) => Some("did you mean `\{sug}`?")
        None => None
      }
      raise DatalogError::make(
        DecodeError,
        "unknown column `\{bk}` in `col_encodings` for relation `\{self.schemas[rid].name}`",
        hint?,
      )
    }
  }
  (names, encs)
}

///|
/// Queries all live rows in `rel` as a canonically sorted `Json::Array` of `Json::Object`s.
pub fn Engine::query_json(
  self : Engine,
  rel : String,
  int_encoding~ : JsonIntEncoding = AsString,
  col_encodings? : Map[String, JsonIntEncoding],
) -> Json raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let (names, encs) = self.resolve_col_encodings(
    rid, int_encoding, col_encodings,
  )
  let tbl = self.tables[rid]
  let tids = self.sorted_tids(tbl)
  let out : Array[Json] = Array(capacity=tids.length())
  let memo = SetSortMemo::new()
  let mat_limit = self.vt.materialize_node_limit()
  let mat_budget = new_node_budget(mat_limit)
  let json_budget = new_node_budget(mat_limit)
  for tid in tids {
    let obj : Map[String, Json] = Map([])
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      let v = self.vt.materialize_bounded_opt(
        tbl.cols.unsafe_get(c).get(tid),
        memo,
        mat_budget,
      )
      obj[names[c]] = encode_value_json_bounded(
        v,
        encs.unsafe_get(c),
        json_budget,
      )
    }
    out.push(Json::object(obj))
  }
  Json::array(out)
}

///|
/// Queries all live rows in `rel` directly into typed MoonBit structs via `@json.FromJson`.
///
/// Encodes one row object at a time to halve peak Wasm32 memory. Use `col_encodings` for
/// structs mixing `Int32` (`AsNumber`) and `Int64` (`AsString`), or prefer `query_typed_rows`.
pub fn[T : @json.FromJson] Engine::query_typed(
  self : Engine,
  rel : String,
  int_encoding~ : JsonIntEncoding = AsString,
  col_encodings? : Map[String, JsonIntEncoding],
) -> Array[T] raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let (names, encs) = self.resolve_col_encodings(
    rid, int_encoding, col_encodings,
  )
  let tbl = self.tables[rid]
  let tids = self.sorted_tids(tbl)
  let out : Array[T] = Array(capacity=tids.length())
  let memo = SetSortMemo::new()
  let mat_limit = self.vt.materialize_node_limit()
  let mat_budget = new_node_budget(mat_limit)
  let json_budget = new_node_budget(mat_limit)
  for row_idx = 0; row_idx < tids.length(); row_idx = row_idx + 1 {
    let tid = tids[row_idx]
    let obj : Map[String, Json] = Map([])
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      let v = self.vt.materialize_bounded_opt(
        tbl.cols.unsafe_get(c).get(tid),
        memo,
        mat_budget,
      )
      obj[names[c]] = encode_value_json_bounded(
        v,
        encs.unsafe_get(c),
        json_budget,
      )
    }
    let row_json = Json::object(obj)
    let decoded : T = @json.from_json(row_json) catch {
      JsonDecodeError((ctx, msg)) => {
        let hint = if msg.contains("Int::from_json") ||
          msg.contains("Int64::from_json") {
          Some(
            "Pass `col_encodings` (`AsNumber` for Int32, `AsString` for Int64), or use `query_typed_rows[T : FromRow]`.",
          )
        } else {
          None
        }
        raise DatalogError::make(
          DecodeError,
          "row \{row_idx} of `\{rel}` at `\{ctx.to_string()}`: \{msg}",
          hint?,
        )
      }
    }
    out.push(decoded)
  }
  out
}

///|
fn push_doc_row(
  tags : Array[Int32],
  rows : Array[Array[ValId]],
  tag : Int32,
  a : ValId,
  b : ValId,
  c : ValId,
) -> Unit {
  tags.push(tag)
  rows.push([a, b, c])
}

///|
fn push_doc_leaf(
  tags : Array[Int32],
  rows : Array[Array[ValId]],
  nid_vid : ValId,
  kind_vid : ValId,
  val_vid : ValId,
) -> Unit {
  push_doc_row(tags, rows, 0, nid_vid, kind_vid, pack_inline_int(0L))
  tags.push(1)
  rows.push([nid_vid, val_vid])
}

///|
/// Loads an arbitrary `Json` document into a lossless 4-relation graph:
/// - `<prefix>j_node(id: Int, kind: Str, len: Int)`
/// - `<prefix>j_val(id: Int, val: Any)`
/// - `<prefix>j_prop(obj_id: Int, key: Str, val_id: Int)`
/// - `<prefix>j_elem(arr_id: Int, idx: Int, val_id: Int)`
///
/// Auto-declares missing relations atomically ONLY after traversal and budget checks succeed.
/// Returns the monotonically allocated root node ID (`Int64`).
pub fn Engine::load_json_doc(
  self : Engine,
  doc : Json,
  prefix~ : String = "",
  max_depth~ : Int32 = 256,
) -> Int64 raise DatalogError {
  self.ensure_not_aborted()
  if max_depth <= 0 {
    raise DatalogError::make(
      DecodeError,
      "load_json_doc `max_depth` must be positive (got \{max_depth})",
    )
  }
  if !is_valid_ident_prefix(prefix) {
    raise DatalogError::make(
      DecodeError,
      "invalid load_json_doc prefix `\{prefix}` (must be empty or a valid identifier prefix)",
    )
  }
  let r_node = prefix + "j_node"
  let r_val = prefix + "j_val"
  let r_prop = prefix + "j_prop"
  let r_elem = prefix + "j_elem"
  let names = [r_node, r_val, r_prop, r_elem]
  let expected_schemas : Array[Array[ColType]] = [
    [Int, Str, Int],
    [Int, Any],
    [Int, Str, Int],
    [Int, Int, Int],
  ]
  let decl_snippets = [
    "rel \{r_node}(id: Int, kind: Str, len: Int).\n",
    "rel \{r_val}(id: Int, val: Any).\n",
    "rel \{r_prop}(obj_id: Int, key: Str, val_id: Int).\n",
    "rel \{r_elem}(arr_id: Int, idx: Int, val_id: Int).\n",
  ]
  let missing_buf = StringBuilder()
  let mut missing_count = 0
  for i = 0; i < 4; i = i + 1 {
    let rn = names[i]
    if lookup_builtin_arity(rn) is Some(_) || self.custom_fns.contains(rn) {
      raise DatalogError::make(
        DuplicateDeclaration,
        "load_json_doc relation `\{rn}` conflicts with a registered function",
      )
    }
    match self.name_to_id.get(rn) {
      Some(rid) => verify_doc_rel_schema(self.schemas[rid], expected_schemas[i])
      None => {
        missing_buf.write_string(decl_snippets[i])
        missing_count += 1
      }
    }
  }

  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)

  let root_id = self.next_json_node_id
  let mut next_id = root_id
  let tagged_tags : Array[Int32] = []
  let tagged_rows : Array[Array[ValId]] = []

  // Pre-intern kind strings once
  let k_null = self.vt.intern_str("null")
  let k_bool = self.vt.intern_str("bool")
  let k_int = self.vt.intern_str("int")
  let k_float = self.vt.intern_str("float")
  let k_str = self.vt.intern_str("str")
  let k_arr = self.vt.intern_str("array")
  let k_obj = self.vt.intern_str("object")

  // Explicit iterative DFS stack (deterministic pre-order IDs, zero recursion)
  let work_ids : Array[Int64] = [next_id]
  let work_docs : Array[Json] = [doc]
  let work_depths : Array[Int32] = [0]
  next_id += 1L
  while work_ids.length() > 0 {
    let nid = work_ids.pop().unwrap()
    let cur = work_docs.pop().unwrap()
    let depth = work_depths.pop().unwrap()
    if depth > max_depth {
      raise DatalogError::make(
        InvalidJson,
        "load_json_doc nesting depth exceeded max_depth=\{max_depth}",
      )
    }
    let nid_vid = self.vt.intern_int(nid)
    match cur {
      Null =>
        push_doc_row(
          tagged_tags,
          tagged_rows,
          0,
          nid_vid,
          k_null,
          pack_inline_int(0L),
        )
      True => push_doc_leaf(tagged_tags, tagged_rows, nid_vid, k_bool, val_true)
      False =>
        push_doc_leaf(tagged_tags, tagged_rows, nid_vid, k_bool, val_false)
      String(s) =>
        push_doc_leaf(
          tagged_tags,
          tagged_rows,
          nid_vid,
          k_str,
          self.vt.intern_str(s),
        )
      Number(d, repr=Some(raw)) =>
        if raw_has_frac_or_exp(raw) {
          push_doc_leaf(
            tagged_tags,
            tagged_rows,
            nid_vid,
            k_float,
            self.vt.intern_float(canon_float(d)),
          )
        } else {
          push_doc_leaf(
            tagged_tags,
            tagged_rows,
            nid_vid,
            k_int,
            self.vt.intern_int(parse_rfc8259_exact_i64(raw)),
          )
        }
      Number(d, repr=None) => {
        let cf = canon_float(d)
        if cf == cf.trunc() {
          if cf < MIN_SAFE_JSON_F64 || cf > MAX_SAFE_JSON_F64 {
            raise DatalogError::make(
              JsonPrecisionError,
              "pre-parsed JSON number \{cf} outside safe integer range ±(2^53 - 1)",
              hint="Use `load_json_str_doc` / `@json.parse(..., preserve_number_repr=true)`, or pass `Json::number(d, repr=...)` with explicit decimal/exponent syntax for floats.",
            )
          }
          push_doc_leaf(
            tagged_tags,
            tagged_rows,
            nid_vid,
            k_int,
            self.vt.intern_int(cf.to_int64()),
          )
        } else {
          push_doc_leaf(
            tagged_tags,
            tagged_rows,
            nid_vid,
            k_float,
            self.vt.intern_float(cf),
          )
        }
      }
      Array(arr) => {
        let len_vid = self.vt.intern_int(arr.length().to_int64())
        push_doc_row(tagged_tags, tagged_rows, 0, nid_vid, k_arr, len_vid)
        let child_ids : Array[Int64] = Array(capacity=arr.length())
        for idx = 0; idx < arr.length(); idx = idx + 1 {
          let cid = next_id
          next_id += 1L
          child_ids.push(cid)
          let idx_vid = self.vt.intern_int(idx.to_int64())
          let cid_vid = self.vt.intern_int(cid)
          push_doc_row(tagged_tags, tagged_rows, 3, nid_vid, idx_vid, cid_vid)
        }
        for idx = arr.length() - 1; idx >= 0; idx = idx - 1 {
          work_ids.push(child_ids[idx])
          work_docs.push(arr[idx])
          work_depths.push(depth + 1)
        }
      }
      Object(m) => {
        let len_vid = self.vt.intern_int(m.length().to_int64())
        push_doc_row(tagged_tags, tagged_rows, 0, nid_vid, k_obj, len_vid)
        // Sort keys canonically so pre-order IDs are 100% deterministic across all 4 targets
        let raw_keys : Array[String] = Array(capacity=m.length())
        m.each((k, _) => raw_keys.push(k))
        let keys = sort_strings_lex(raw_keys)
        let child_ids : Array[Int64] = Array(capacity=keys.length())
        for k in keys {
          let cid = next_id
          next_id += 1L
          child_ids.push(cid)
          let kv = self.vt.intern_str(k)
          let cid_vid = self.vt.intern_int(cid)
          push_doc_row(tagged_tags, tagged_rows, 2, nid_vid, kv, cid_vid)
        }
        for ki = keys.length() - 1; ki >= 0; ki = ki - 1 {
          work_ids.push(child_ids[ki])
          work_docs.push(m[keys[ki]])
          work_depths.push(depth + 1)
        }
      }
    }
    if tagged_tags.length() > self.config.max_facts {
      raise DatalogError::resource_limit("max_facts", self.config.max_facts)
    }
  }

  // Pre-flight budgets BEFORE auto-declaring any missing relations (zero schema leak on failure!)
  let per_tag_counts = Array::make(4, 0)
  for tag in tagged_tags {
    per_tag_counts[tag] += 1
  }
  let mut pre_ext = 0
  let mut pre_idx = 0
  let mut pre_proofs = 0
  let mut pre_facts = 0
  let proof_col = if self.config.enable_provenance { 1 } else { 0 }
  for tag = 0; tag < 4; tag = tag + 1 {
    let add_n = per_tag_counts[tag]
    if add_n == 0 {
      continue
    }
    let klen = expected_schemas[tag].length()
    match self.name_to_id.get(names[tag]) {
      Some(rid) => {
        let tbl = self.tables[rid]
        let s = self.compiled.unwrap().checked.rel_stratum[rid]
        let will_live = tbl.edb is None ||
          (!self.strata[s].needs_recompute && !self.stratum_has_widen[s])
        if tbl.edb is Some(edb) {
          edb.check_can_insert(add_n, self.vt)
          pre_ext += add_n * edb.entry_cells()
        }
        if will_live {
          pre_facts += add_n
          if self.config.enable_provenance {
            pre_proofs += add_n
          }
          let target_len = tbl.len + add_n
          let target_cap = compute_paged_cap_for(target_len)
          if target_cap > tbl.row_cap {
            pre_ext += (target_cap - tbl.row_cap) * tbl.col_count_for_arena()
          }
          let target_pk = needed_pow2_cap(target_len, self.idx_budget)
          if target_pk > tbl.pk_slots.length() {
            pre_idx += target_pk - tbl.pk_slots.length()
          }
        }
      }
      None => {
        pre_facts += add_n
        if self.config.enable_provenance {
          pre_proofs += add_n
        }
        let target_cap = compute_paged_cap_for(add_n)
        pre_ext += target_cap * (klen + 1 + proof_col)
        pre_idx += needed_pow2_cap(add_n, self.idx_budget)
      }
    }
  }
  if self.total_facts + pre_facts > self.config.max_facts {
    raise DatalogError::resource_limit("max_facts", self.config.max_facts)
  }
  if pre_ext > 0 {
    self.vt.check_ext_budget(pre_ext)
  }
  if pre_idx > 0 {
    self.idx_budget.check_delta(pre_idx)
  }
  if pre_proofs > 0 {
    self.ensure_proof_capacity(pre_proofs, None)
  }
  if tagged_tags.length() > 0 {
    self.ensure_epoch_headroom(1)
  }

  // Infallible commit: auto-declare missing tables, map tags -> rel_ids, commit batch
  if missing_count > 0 {
    self.load_program(missing_buf.to_string())
  }
  let tag_to_rid = FixedArray::makei(4, i => self.name_to_id[names[i]])
  if tagged_tags.length() > 0 {
    let stager = new_fact_batch_stager(self.tables.length())
    for i = 0; i < tagged_tags.length(); i = i + 1 {
      stager.stage_row(
        self,
        tag_to_rid.unsafe_get(tagged_tags[i]),
        tagged_rows[i],
        false,
      )
    }
    ignore(stager.commit(self))
  }
  self.next_json_node_id = next_id
  root_id
}

///|
/// Parses a JSON string with `preserve_number_repr=true` and loads it via `load_json_doc`.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   let root_id = eng.load_json_str_doc("{\"items\":[],\"empty\":null}")
///   assert_eq(root_id, 0L)
///   assert_eq(eng.query("j_node").length(), 3)
/// }
/// ```
pub fn Engine::load_json_str_doc(
  self : Engine,
  json_str : StringView,
  prefix~ : String = "",
  max_depth~ : Int32 = 256,
) -> Int64 raise DatalogError {
  self.ensure_not_aborted()
  let parsed = parse_json_strict(json_str)
  self.load_json_doc(parsed, prefix~, max_depth~)
}

///|
/// Exports a flat deduplicated JSON Why-Provenance DAG for a primary key encoded
/// as a positional JSON array (`[...]`) or named JSON object (`{"col": ...}`).
///
/// Strictly read-only: performs zero `ValTable` allocation or budget charges.
/// When `strict_keys` is `false` (default), full row objects from `query_json`
/// (including lattice value columns) may be passed directly.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new(
///     config=@latticelog.EngineConfig::new(enable_provenance=true),
///   )
///   eng.load_program(
///     (
///       #|rel Edge(u: Str, v: Str).
///       #|lat Dist(u: Str, v: Str; cost: Min<Int>).
///       #|Edge("a", "b").
///       #|Dist(u, v; 1) :- Edge(u, v).
///     ),
///   )
///   ignore(eng.run())
///   let dag = eng.explain_json_str(
///     "Dist", "{\"u\":\"a\",\"v\":\"b\",\"cost\":\"1\"}",
///   )
///   assert_true(dag is Some(_))
/// }
/// ```
pub fn Engine::explain_json(
  self : Engine,
  rel : String,
  key : Json,
  strict_keys~ : Bool = false,
) -> Json? raise DatalogError {
  self.ensure_not_aborted()
  self.ensure_provenance_enabled()
  let rid = self.resolve_rel_id(rel)
  let key_vals = decode_json_key_to_values(self.schemas[rid], key, strict_keys)
  self.explain(rel, key_vals)
}

///|
/// Parses `key_json` with `preserve_number_repr=true` and delegates to `Engine::explain_json`.
///
/// Preserves exact `Int64` primary keys beyond `2^53` with zero `ValTable` mutation.
pub fn Engine::explain_json_str(
  self : Engine,
  rel : String,
  key_json : StringView,
  strict_keys~ : Bool = false,
) -> Json? raise DatalogError {
  self.ensure_not_aborted()
  self.ensure_provenance_enabled()
  let parsed = parse_json_strict(key_json)
  self.explain_json(rel, parsed, strict_keys~)
}

///|
/// Retracts all EDB facts in `rel` matching a JSON-encoded primary key (positional
/// JSON array `[...]` or named JSON object `{"col": ...}`).
///
/// Allowed even when `engine.is_aborted()` is `true`; strictly read-only on `ValTable`
/// (never interns new values). When `strict_keys` is `false` (default), extra fields
/// in named objects (such as lattice value columns) are ignored.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program(
///     (
///       #|rel Edge(u: Str, v: Str).
///       #|Edge("a", "b"). Edge("b", "c").
///     ),
///   )
///   let removed = eng.retract_key_json_str("Edge", "[\"a\", \"b\"]")
///   assert_true(removed)
///   assert_eq(eng.query("Edge"), [[Str("b"), Str("c")]])
/// }
/// ```
pub fn Engine::retract_key_json(
  self : Engine,
  rel : String,
  key : Json,
  strict_keys~ : Bool = false,
) -> Bool raise DatalogError {
  let rid = self.resolve_rel_id(rel)
  let key_vals = decode_json_key_to_values(self.schemas[rid], key, strict_keys)
  self.retract_key(rel, key_vals)
}

///|
/// Parses `key_json` with `preserve_number_repr=true` and delegates to `Engine::retract_key_json`.
///
/// Allowed even when `engine.is_aborted()` is `true`; never interns new values into `ValTable`.
pub fn Engine::retract_key_json_str(
  self : Engine,
  rel : String,
  key_json : StringView,
  strict_keys~ : Bool = false,
) -> Bool raise DatalogError {
  let parsed = parse_json_strict(key_json)
  self.retract_key_json(rel, parsed, strict_keys~)
}
