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
fn eval_shred_expr_raw(
  expr : ShredExpr,
  cur : Json,
  ctx : Array[(String, BoundVal)],
  optional : Bool,
) -> BoundVal? raise DatalogError {
  match expr {
    SelfVal =>
      if cur is Null {
        if optional {
          None
        } else {
          raise DatalogError::make(InvalidJson, "unexpected `null` at SelfVal")
        }
      } else {
        Some(JsonNode(cur))
      }
    Const(v) => Some(ExactVal(v))
    Ctx(name) =>
      match lookup_shred_ctx(ctx, name) {
        Some(b) => Some(b)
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
            None | Some(Null) =>
              if optional {
                None
              } else {
                raise DatalogError::make(
                  InvalidJson,
                  "missing or null JSON field `\{k}` in ShredRule",
                )
              }
            Some(v) => Some(JsonNode(v))
          }
        Null if optional => None
        _ =>
          raise DatalogError::make(
            InvalidJson,
            "expected JSON object to read field `\{k}` in ShredRule",
          )
      }
    Path(keys) => {
      let mut node = cur
      for k in keys {
        match node {
          Object(m) =>
            match m.get(k) {
              None | Some(Null) =>
                if optional {
                  return None
                } else {
                  raise DatalogError::make(
                    InvalidJson,
                    "missing or null JSON field `\{k}` in ShredExpr::Path",
                  )
                }
              Some(v) => node = v
            }
          Null if optional => return None
          _ =>
            raise DatalogError::make(
              InvalidJson,
              "expected JSON object along ShredExpr::Path at `\{k}`",
            )
        }
      }
      if node is Null {
        if optional {
          None
        } else {
          raise DatalogError::make(
            InvalidJson,
            "unexpected `null` at ShredExpr::Path",
          )
        }
      } else {
        Some(JsonNode(node))
      }
    }
  }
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
  let work : Array[(ShredRule, Map[String, Bool])] = []
  let empty_env : Map[String, Bool] = Map([])
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push((spec.rules[i], empty_env))
  }
  let check_expr_ctx = fn(
    e : ShredExpr,
    env : Map[String, Bool],
  ) -> Unit raise DatalogError {
    if e is Ctx(name) && !env.contains(name) {
      raise DatalogError::make(
        DecodeError,
        "ShredExpr::Ctx(\"\{name}\") is not bound in enclosing ShredRule scope",
      )
    }
  }
  while work.length() > 0 {
    let (rule, parent_env) = work.pop().unwrap()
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
      check_expr_ctx(pair.1, env)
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
          check_expr_ctx(ce, env)
        }
      }
    }
    for i = rule.children.length() - 1; i >= 0; i = i - 1 {
      work.push((rule.children[i], env))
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
                Array(arr) =>
                  for i = arr.length() - 1; i >= 0; i = i - 1 {
                    work.push(StepNode(rule, step_idx + 1, arr[i], depth + 1))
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
            if !row_skipped {
              batch.push((rid, row))
            }
          }
          if rule.children.length() > 0 {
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
