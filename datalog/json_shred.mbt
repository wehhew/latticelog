///|
/// Lexical context binding value inside `ShredSpec` (preserves raw `Json` with `repr=Some`).
priv enum BoundVal {
  JsonNode(Json)
  ExactVal(Value)
}

///|
fn lookup_shred_ctx(
  stack : Array[(String, BoundVal)],
  name : String,
) -> BoundVal? {
  let mut i = stack.length() - 1
  while i >= 0 {
    if stack[i].0 == name {
      return Some(stack[i].1)
    }
    i -= 1
  }
  None
}

///|
const MAX_SHRED_EXPR_DEPTH : Int32 = 64

///|
const MAX_SHRED_EXPR_NODES : Int32 = 4096

///|
const MAX_SHRED_RULE_DEPTH : Int32 = 64

///|
const MAX_SHRED_RULE_NODES : Int32 = 4096

///|
/// Three-way evaluation outcome distinguishing a present non-null value,
/// a fallback-eligible missing/null branch (`BranchMiss`), and a structural
/// `cur == Null` mismatch under `Field`/`Path` (`SkipRule`, which aborts all
/// enclosing `Coalesce` fallbacks so defaults are never fabricated).
priv enum ShredEvalResult {
  Found(BoundVal)
  BranchMiss
  SkipRule
}

///|
fn eval_shred_leaf(
  expr : ShredExpr,
  cur : Json,
  ctx : Array[(String, BoundVal)],
  optional : Bool,
) -> ShredEvalResult raise DatalogError {
  match expr {
    SelfVal =>
      if cur is Null {
        BranchMiss
      } else {
        Found(JsonNode(cur))
      }
    Const(v) => Found(ExactVal(v))
    Ctx(name) =>
      match lookup_shred_ctx(ctx, name) {
        Some(b) => Found(b)
        None =>
          raise DatalogError::make(
            DecodeError,
            "unbound ShredSpec context variable `\{name}`",
          )
      }
    Field(k) =>
      match cur {
        Object(m) =>
          match m.get(k) {
            None | Some(Null) => BranchMiss
            Some(v) => Found(JsonNode(v))
          }
        Null =>
          if optional {
            SkipRule
          } else {
            raise DatalogError::make(
              InvalidJson,
              "expected JSON object to read field `\{k}` in ShredRule",
            )
          }
        _ =>
          raise DatalogError::make(
            InvalidJson,
            "expected JSON object to read field `\{k}` in ShredRule",
          )
      }
    Path(keys) => {
      if keys.length() == 0 {
        return if cur is Null { BranchMiss } else { Found(JsonNode(cur)) }
      }
      let mut node = cur
      for i = 0; i < keys.length(); i = i + 1 {
        let k = keys[i]
        match node {
          Object(m) =>
            match m.get(k) {
              None | Some(Null) => return BranchMiss
              Some(v) => node = v
            }
          Null if i == 0 =>
            if optional {
              return SkipRule
            } else {
              raise DatalogError::make(
                InvalidJson,
                "expected JSON object along ShredExpr::Path at `\{k}`",
              )
            }
          _ =>
            raise DatalogError::make(
              InvalidJson,
              "expected JSON object along ShredExpr::Path at `\{k}`",
            )
        }
      }
      Found(JsonNode(node))
    }
    Coalesce(_) => abort("unreachable: Coalesce handled iteratively")
  }
}

///|
fn shred_miss_error_msg(expr : ShredExpr) -> String {
  match expr {
    SelfVal => "unexpected `null` at SelfVal"
    Field(k) => "missing or null JSON field `\{k}` in ShredRule"
    Path(_) => "missing or null JSON field in ShredExpr::Path"
    Coalesce(_) => "all ShredExpr::Coalesce candidates were missing or null"
    _ => "missing or null JSON value in ShredRule"
  }
}

///|
/// Zero-recursion iterative evaluator for `ShredExpr` (including nested `Coalesce`).
fn eval_shred_expr_raw(
  expr : ShredExpr,
  cur : Json,
  ctx : Array[(String, BoundVal)],
  optional : Bool,
) -> BoundVal? raise DatalogError {
  let stack : Array[(Array[ShredExpr], Int32)] = []
  let mut cur_expr : ShredExpr? = Some(expr)
  while true {
    match cur_expr {
      Some(Coalesce(cands)) => {
        if cands.length() == 0 {
          raise DatalogError::make(
            DecodeError,
            "ShredExpr::Coalesce must contain at least one candidate expression",
          )
        }
        stack.push((cands, 1))
        cur_expr = Some(cands[0])
      }
      Some(leaf) =>
        match eval_shred_leaf(leaf, cur, ctx, optional) {
          Found(bv) => return Some(bv)
          SkipRule => return None
          BranchMiss => cur_expr = None
        }
      None => {
        let mut found_next = false
        while stack.length() > 0 {
          let top = stack.length() - 1
          let (cands, next_i) = stack[top]
          if next_i < cands.length() {
            stack[top] = (cands, next_i + 1)
            cur_expr = Some(cands[next_i])
            found_next = true
            break
          } else {
            ignore(stack.pop())
          }
        }
        if !found_next {
          if optional {
            return None
          } else {
            raise DatalogError::make(InvalidJson, shred_miss_error_msg(expr))
          }
        }
      }
    }
  }
  None
}

///|
fn intern_bound_for_col(
  bv : BoundVal,
  ty : ColType,
  rel : String,
  vt : ValTable,
) -> ValId raise DatalogError {
  match bv {
    JsonNode(j) => decode_json_col(ty, j, vt)
    ExactVal(v) => {
      let vid = vt.intern_value(v)
      check_valid_col_type(ty, vid, rel)
      vid
    }
  }
}

///|
fn intern_bound_for_lat(
  bv : BoundVal,
  lk : LatticeKind,
  rel : String,
  vt : ValTable,
) -> ValId raise DatalogError {
  match bv {
    JsonNode(j) => decode_json_lattice(lk, j, vt)
    ExactVal(v) => {
      let vid = vt.intern_value(v)
      check_valid_lattice_type(lk, vid, rel)
      vid
    }
  }
}

///|
/// Iterative validator for `ShredExpr::Const(v)` enforcing finite floats,
/// `MAX_SET_DEPTH`, and `MAX_SET_TREE_NODES`.
fn validate_shred_const_value(root : Value) -> Unit raise DatalogError {
  let stack : Array[(Array[Value], Int32)] = []
  let budget = new_node_budget(MAX_SET_TREE_NODES)
  match root {
    Float(d) => ignore(canon_float(d))
    Set(xs) => {
      if xs.length() > 0 {
        budget.charge(1, "ShredExpr::Const Set")
      }
      stack.push((xs, 0))
    }
    _ => return
  }
  while stack.length() > 0 {
    let top = stack.length() - 1
    let (elems, pos) = stack[top]
    if pos < elems.length() {
      let elem = elems[pos]
      stack[top] = (elems, pos + 1)
      budget.charge(1, "ShredExpr::Const Set")
      match elem {
        Float(d) => ignore(canon_float(d))
        Set(sub) => {
          if stack.length() >= MAX_SET_DEPTH {
            raise DatalogError::make(
              ResourceLimitExceeded,
              "nested Set depth exceeds limit \{MAX_SET_DEPTH}",
              hint="Flatten nested Set values to depth <= \{MAX_SET_DEPTH}.",
            )
          }
          stack.push((sub, 0))
        }
        _ => ()
      }
    } else {
      ignore(stack.pop())
    }
  }
}

///|
/// Iterative static validator for `ShredExpr` rejecting empty `Coalesce([])`,
/// nesting depth > `MAX_SHRED_EXPR_DEPTH`, expanded node count > `MAX_SHRED_EXPR_NODES`,
/// unbound nested `Ctx(name)`, and invalid nested `Const(v)`.
fn validate_shred_expr(
  root : ShredExpr,
  env : Map[String, Bool],
) -> Unit raise DatalogError {
  let stack : Array[(ShredExpr, Int32)] = [(root, 0)]
  let mut nodes = 0
  while stack.length() > 0 {
    let (e, depth) = stack.pop().unwrap()
    nodes += 1
    if nodes > MAX_SHRED_EXPR_NODES {
      raise DatalogError::make(
        DecodeError,
        "ShredExpr expanded node count exceeded limit (\{MAX_SHRED_EXPR_NODES})",
      )
    }
    if depth > MAX_SHRED_EXPR_DEPTH {
      raise DatalogError::make(
        DecodeError,
        "ShredExpr nesting depth exceeded limit (\{MAX_SHRED_EXPR_DEPTH})",
      )
    }
    match e {
      Ctx(name) =>
        if !env.contains(name) {
          raise DatalogError::make(
            DecodeError,
            "ShredExpr::Ctx(\"\{name}\") is not bound in enclosing ShredRule scope",
          )
        }
      Const(v) => validate_shred_const_value(v)
      Coalesce(cands) => {
        if cands.length() == 0 {
          raise DatalogError::make(
            DecodeError,
            "ShredExpr::Coalesce must contain at least one candidate expression",
          )
        }
        if depth >= MAX_SHRED_EXPR_DEPTH {
          raise DatalogError::make(
            DecodeError,
            "ShredExpr nesting depth exceeded limit (\{MAX_SHRED_EXPR_DEPTH})",
          )
        }
        if cands.length() > MAX_SHRED_EXPR_NODES - nodes - stack.length() {
          raise DatalogError::make(
            DecodeError,
            "ShredExpr expanded node count exceeded limit (\{MAX_SHRED_EXPR_NODES})",
          )
        }
        for i = cands.length() - 1; i >= 0; i = i - 1 {
          stack.push((cands[i], depth + 1))
        }
      }
      SelfVal | Field(_) | Path(_) => ()
    }
  }
}

///|
/// Iterative static validation of `ShredSpec` before touching JSON input.
fn Engine::validate_shred_spec(
  self : Engine,
  spec : ShredSpec,
) -> Unit raise DatalogError {
  if spec.max_depth <= 0 {
    raise DatalogError::make(
      DecodeError,
      "ShredSpec `max_depth` must be positive (got \{spec.max_depth})",
    )
  }
  if spec.rules.length() > MAX_SHRED_RULE_NODES {
    raise DatalogError::make(
      DecodeError,
      "ShredSpec expanded rule count exceeded limit (\{MAX_SHRED_RULE_NODES})",
    )
  }
  let work : Array[(ShredRule, Map[String, Bool], Int32)] = []
  let empty_env : Map[String, Bool] = Map([])
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push((spec.rules[i], empty_env, 0))
  }
  let mut rule_nodes = 0
  while work.length() > 0 {
    let (rule, parent_env, depth) = work.pop().unwrap()
    rule_nodes += 1
    if rule_nodes > MAX_SHRED_RULE_NODES {
      raise DatalogError::make(
        DecodeError,
        "ShredSpec expanded rule count exceeded limit (\{MAX_SHRED_RULE_NODES})",
      )
    }
    if depth > MAX_SHRED_RULE_DEPTH {
      raise DatalogError::make(
        DecodeError,
        "ShredSpec rule nesting depth exceeded limit (\{MAX_SHRED_RULE_DEPTH})",
      )
    }
    let env : Map[String, Bool] = Map([])
    parent_env.each((k, v) => env[k] = v)
    for st in rule.path {
      match st {
        Index(idx) =>
          if idx < 0 {
            raise DatalogError::make(
              DecodeError,
              "ShredStep::Index must be non-negative (got \{idx})",
            )
          }
        EachElemIndexed(name) | EachEntry(name) => env[name] = true
        _ => ()
      }
    }
    for pair in rule.bind {
      validate_shred_expr(pair.1, env)
      env[pair.0] = true
    }
    match rule.rel {
      None =>
        if rule.cols.length() > 0 {
          raise DatalogError::make(
            DecodeError,
            "ShredRule has non-empty `cols` without a target `rel`",
          )
        }
      Some(rname) => {
        let rid = self.resolve_rel_id(rname, context="in ShredRule")
        let expected_w = self.tables[rid].cols.length()
        if rule.cols.length() != expected_w {
          raise DatalogError::type_mismatch(
            "ShredRule column count mismatch for `\{rname}`: expected \{expected_w}, got \{rule.cols.length()}",
          )
        }
        for ce in rule.cols {
          validate_shred_expr(ce, env)
        }
      }
    }
    if rule.children.length() > 0 {
      if depth >= MAX_SHRED_RULE_DEPTH {
        raise DatalogError::make(
          DecodeError,
          "ShredSpec rule nesting depth exceeded limit (\{MAX_SHRED_RULE_DEPTH})",
        )
      }
      if rule.children.length() > MAX_SHRED_RULE_NODES - rule_nodes - work.length() {
        raise DatalogError::make(
          DecodeError,
          "ShredSpec expanded rule count exceeded limit (\{MAX_SHRED_RULE_NODES})",
        )
      }
      for i = rule.children.length() - 1; i >= 0; i = i - 1 {
        work.push((rule.children[i], env, depth + 1))
      }
    }
  }
}

///|
priv enum ShredWork {
  StepNode(ShredRule, Int32, Json, Int32) // (rule, step_idx, cur_json, depth)
  PushCtx(String, BoundVal)
  PopCtx(Int32) // truncate ctx stack back to saved len
}

///|
/// Selectively shreds a nested `Json` document into declared relations according to `spec`.
///
/// Uses an explicit iterative work stack (Wasm32 stack-safe) and commits atomically.
pub fn Engine::load_json_shred(
  self : Engine,
  doc : Json,
  spec : ShredSpec,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  self.validate_shred_spec(spec)
  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)

  let batch : Array[(Int32, Array[ValId])] = []
  let ctx : Array[(String, BoundVal)] = []
  let work : Array[ShredWork] = []
  let max_shred_steps = if self.config.max_arena_cells > 1_000_000 {
    self.config.max_arena_cells
  } else if self.config.max_arena_cells * 4 > 4096 {
    self.config.max_arena_cells * 4
  } else {
    4096
  }
  let rid_to_slot : Map[Int32, Int32] = Map([])
  let seen_edb : Array[StagedTable] = []
  let seen_pks : Array[StagedTable] = []
  let get_shred_slot = fn(rid : Int32) -> Int32 {
    match rid_to_slot.get(rid) {
      Some(slot) => slot
      None => {
        let slot = seen_edb.length()
        rid_to_slot[rid] = slot
        let tbl = self.tables[rid]
        let w = tbl.cols.length()
        seen_edb.push({
          rel_id: rid,
          key_arity: w,
          total_cols: w,
          lat_kind: None,
          data: [],
          row_count: 0,
          proofs: [],
          slots: [],
          mask: -1,
        })
        seen_pks.push(new_staged_table(tbl))
        slot
      }
    }
  }
  let mut shred_steps = 0
  let mut est_new_pks = 0
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push(StepNode(spec.rules[i], 0, doc, 0))
  }

  while work.length() > 0 {
    match work.pop().unwrap() {
      PushCtx(name, bv) => ctx.push((name, bv))
      PopCtx(target_len) =>
        while ctx.length() > target_len {
          ignore(ctx.pop())
        }
      StepNode(rule, step_idx, cur, depth) => {
        shred_steps += 1
        if shred_steps > max_shred_steps {
          raise DatalogError::resource_limit(
            "max_arena_cells",
            self.config.max_arena_cells,
          )
        }
        if depth > spec.max_depth {
          raise DatalogError::make(
            InvalidJson,
            "ShredSpec traversal depth exceeded max_depth=\{spec.max_depth}",
          )
        }
        if step_idx < rule.path.length() {
          match rule.path[step_idx] {
            Field(k) =>
              match cur {
                Object(m) =>
                  match m.get(k) {
                    None | Some(Null) =>
                      if !rule.optional {
                        raise DatalogError::make(
                          InvalidJson,
                          "missing or null JSON field `\{k}` along ShredRule path",
                        )
                      }
                    Some(v) =>
                      work.push(StepNode(rule, step_idx + 1, v, depth + 1))
                  }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON object at ShredStep::Field(\"\{k}\")",
                  )
              }
            Index(idx) =>
              match cur {
                Array(arr) =>
                  if idx < 0 || idx >= arr.length() {
                    if !rule.optional {
                      raise DatalogError::make(
                        InvalidJson,
                        "JSON array index \{idx} out of bounds (len=\{arr.length()})",
                      )
                    }
                  } else {
                    let elem = arr[idx]
                    if elem is Null {
                      if !rule.optional {
                        raise DatalogError::make(
                          InvalidJson,
                          "unexpected `null` at ShredStep::Index(\{idx})",
                        )
                      }
                    } else {
                      work.push(StepNode(rule, step_idx + 1, elem, depth + 1))
                    }
                  }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON array at ShredStep::Index(\{idx})",
                  )
              }
            EachElem =>
              match cur {
                Array(arr) => {
                  if arr.length() > max_shred_steps - work.length() {
                    raise DatalogError::resource_limit(
                      "max_arena_cells",
                      self.config.max_arena_cells,
                    )
                  }
                  for i = arr.length() - 1; i >= 0; i = i - 1 {
                    work.push(StepNode(rule, step_idx + 1, arr[i], depth + 1))
                  }
                }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON array at ShredStep::EachElem",
                  )
              }
            EachElemIndexed(var_name) =>
              match cur {
                Array(arr) => {
                  if arr.length() > (max_shred_steps - work.length()) / 3 {
                    raise DatalogError::resource_limit(
                      "max_arena_cells",
                      self.config.max_arena_cells,
                    )
                  }
                  let base_ctx = ctx.length()
                  for i = arr.length() - 1; i >= 0; i = i - 1 {
                    work.push(PopCtx(base_ctx))
                    work.push(StepNode(rule, step_idx + 1, arr[i], depth + 1))
                    work.push(PushCtx(var_name, ExactVal(Int(i.to_int64()))))
                  }
                }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON array at ShredStep::EachElemIndexed",
                  )
              }
            EachEntry(var_name) =>
              match cur {
                Object(m) => {
                  if m.length() > (max_shred_steps - work.length()) / 3 {
                    raise DatalogError::resource_limit(
                      "max_arena_cells",
                      self.config.max_arena_cells,
                    )
                  }
                  let keys : Array[String] = Array(capacity=m.length())
                  m.each((k, _) => keys.push(k))
                  keys.sort_by((a, b) => a.lexical_compare(b))
                  let base_ctx = ctx.length()
                  for i = keys.length() - 1; i >= 0; i = i - 1 {
                    let k = keys[i]
                    work.push(PopCtx(base_ctx))
                    work.push(StepNode(rule, step_idx + 1, m[k], depth + 1))
                    work.push(PushCtx(var_name, ExactVal(Str(k))))
                  }
                }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON object at ShredStep::EachEntry",
                  )
              }
          }
        } else {
          // Reached target node: evaluate `bind`, project `cols`, then schedule `children`
          let saved_ctx = ctx.length()
          let mut skipped = false
          for pair in rule.bind {
            match eval_shred_expr_raw(pair.1, cur, ctx, rule.optional) {
              Some(bv) => ctx.push((pair.0, bv))
              None => {
                skipped = true
                break
              }
            }
          }
          if skipped {
            while ctx.length() > saved_ctx {
              ignore(ctx.pop())
            }
            continue
          }
          if rule.rel is Some(rname) {
            let rid = self.name_to_id[rname]
            let sch = self.schemas[rid]
            let klen = sch.key_cols.length()
            let row : Array[ValId] = Array(capacity=rule.cols.length())
            let mut row_skipped = false
            for c = 0; c < klen; c = c + 1 {
              match eval_shred_expr_raw(rule.cols[c], cur, ctx, rule.optional) {
                Some(bv) =>
                  row.push(
                    intern_bound_for_col(bv, sch.key_cols[c].1, rname, self.vt),
                  )
                None => {
                  row_skipped = true
                  break
                }
              }
            }
            if !row_skipped && sch.lattice is Some((_, lk)) {
              match
                eval_shred_expr_raw(rule.cols[klen], cur, ctx, rule.optional) {
                Some(bv) =>
                  row.push(intern_bound_for_lat(bv, lk, rname, self.vt))
                None => row_skipped = true
              }
            }
            if row_skipped {
              while ctx.length() > saved_ctx {
                ignore(ctx.pop())
              }
              continue
            }
            let slot = get_shred_slot(rid)
            let row_fixed = FixedArray::makei(row.length(), i => row[i])
            if seen_edb[slot].find_key(row_fixed) < 0 {
              seen_edb[slot].insert_new(
                row_fixed,
                -1,
                false,
                self.idx_budget.max_entries,
              )
              let tbl = self.tables[rid]
              let s = self.compiled.unwrap().checked.rel_stratum[rid]
              let will_live = tbl.edb is None ||
                (!self.strata[s].needs_recompute && !self.stratum_has_widen[s])
              if will_live &&
                tbl.pk_lookup_vals(row) < 0 &&
                seen_pks[slot].find_key(row_fixed) < 0 {
                seen_pks[slot].insert_new(
                  row_fixed,
                  -1,
                  false,
                  self.idx_budget.max_entries,
                )
                est_new_pks += 1
                if self.total_facts + est_new_pks > self.config.max_facts {
                  raise DatalogError::resource_limit(
                    "max_facts",
                    self.config.max_facts,
                  )
                }
              }
              if batch.length() >= self.config.max_arena_cells {
                raise DatalogError::resource_limit(
                  "max_arena_cells",
                  self.config.max_arena_cells,
                )
              }
              batch.push((rid, row))
            }
          }
          if rule.children.length() > 0 {
            if rule.children.length() + 1 > max_shred_steps - work.length() {
              raise DatalogError::resource_limit(
                "max_arena_cells",
                self.config.max_arena_cells,
              )
            }
            work.push(PopCtx(saved_ctx))
            for i = rule.children.length() - 1; i >= 0; i = i - 1 {
              work.push(StepNode(rule.children[i], 0, cur, depth + 1))
            }
          } else {
            while ctx.length() > saved_ctx {
              ignore(ctx.pop())
            }
          }
        }
      }
    }
  }
  self.commit_fact_batch(batch)
}

///|
/// Parses a JSON string with `preserve_number_repr=true` and shreds it using `spec`.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program("rel Comp(name: Str, ver: Str).")
///   let spec = @latticelog.ShredSpec::new([
///     @latticelog.ShredRule::new(
///       path=[Field("components"), EachElem],
///       rel="Comp",
///       cols=[Field("name"), Field("version")],
///     ),
///   ])
///   let inserted = eng.load_json_str_shred(
///     "{\"components\":[{\"name\":\"core\",\"version\":\"1.0.0\"}]}", spec,
///   )
///   assert_eq(inserted, 1)
/// }
/// ```
pub fn Engine::load_json_str_shred(
  self : Engine,
  json_str : StringView,
  spec : ShredSpec,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let parsed = parse_json_strict(json_str)
  self.load_json_shred(parsed, spec)
}
