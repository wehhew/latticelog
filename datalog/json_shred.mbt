// 【文件说明】按规则拆解嵌套 JSON（`ShredSpec`），只把关心的字段写进窄表。
// - 用显式工作栈迭代遍历，不依赖递归，避免撑爆 Wasm32 调用栈。
// - `optional=true` 只跳过缺键 / 越界 / null，真实的类型或精度错误照样报错；
//   整批写入要么全部提交，要么完全回滚。

///|
/// Lexical context binding value inside `ShredSpec` (preserves raw `Json` with `repr=Some`).
priv enum BoundVal {
  JsonNode(Json)
  ExactVal(Value)
}

///|
/// Shared work/context stack item for `json_shred.mbt` so traversal, validation,
/// `Coalesce`, and lexical context stacks reuse one `Array[ShredWork]` monomorphization.
priv enum ShredWork {
  StepNode(ShredRule, Int32, Json, Int32) // (rule, step_idx, cur_json, depth)
  PushCtx(String, BoundVal)
  PopCtx(Int32) // truncate ctx stack back to saved len
  CoalesceFrame(Array[ShredExpr], Int32)
  ValExpr(ShredExpr, Int32)
  ValRule(ShredRule, Map[String, Int32], Int32)
}

///|
fn lookup_shred_ctx(stack : Array[ShredWork], name : String) -> BoundVal? {
  let mut i = stack.length() - 1
  while i >= 0 {
    if stack[i] is PushCtx(k, v) && k == name {
      return Some(v)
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
const MAX_SHRED_SPEC_EXPR_NODES : Int32 = 65_536

///|
fn shred_step_limit(max_arena_cells : Int32) -> Int32 {
  if max_arena_cells >= 500_000_000 {
    2_000_000_000
  } else if max_arena_cells * 4 > 4096 {
    max_arena_cells * 4
  } else {
    4096
  }
}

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
  ctx : Array[ShredWork],
  optional : Bool,
) -> ShredEvalResult raise DatalogError {
  match expr {
    SelfVal => if cur is Null { BranchMiss } else { Found(JsonNode(cur)) }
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
  ctx : Array[ShredWork],
  optional : Bool,
) -> BoundVal? raise DatalogError {
  let stack : Array[ShredWork] = []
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
        stack.push(CoalesceFrame(cands, 1))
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
          guard stack[top] is CoalesceFrame(cands, next_i) else {
            abort("unreachable")
          }
          if next_i < cands.length() {
            stack[top] = CoalesceFrame(cands, next_i + 1)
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
/// `MAX_SET_DEPTH`, and a bounded node budget (`MAX_SET_TREE_NODES` by default).
fn validate_shred_const_value(
  root : Value,
  budget? : NodeBudget,
) -> Unit raise DatalogError {
  let b = match budget {
    Some(b) => b
    None => new_node_budget(MAX_SET_TREE_NODES)
  }
  let stack_arrs : Array[Array[Value]] = []
  let stack_pos : Array[Int32] = []
  match root {
    Float(d) => ignore(canon_float(d))
    Set(xs) => {
      if xs.length() > 0 {
        b.charge(1, "ShredExpr::Const Set")
      }
      stack_arrs.push(xs)
      stack_pos.push(0)
    }
    _ => return
  }
  while stack_arrs.length() > 0 {
    let top = stack_arrs.length() - 1
    let elems = stack_arrs[top]
    let pos = stack_pos[top]
    if pos < elems.length() {
      let elem = elems[pos]
      stack_pos[top] = pos + 1
      b.charge(1, "ShredExpr::Const Set")
      match elem {
        Float(d) => ignore(canon_float(d))
        Set(sub) => {
          if stack_arrs.length() >= MAX_SET_DEPTH {
            raise DatalogError::make(
              ResourceLimitExceeded,
              "nested Set depth exceeds limit \{MAX_SET_DEPTH}",
              hint="Flatten nested Set values to depth <= \{MAX_SET_DEPTH}.",
            )
          }
          stack_arrs.push(sub)
          stack_pos.push(0)
        }
        _ => ()
      }
    } else {
      ignore(stack_arrs.pop())
      ignore(stack_pos.pop())
    }
  }
}

///|
/// Iterative static validator for `ShredExpr` rejecting empty `Coalesce([])`,
/// nesting depth > `MAX_SHRED_EXPR_DEPTH`, per-expr node count > `MAX_SHRED_EXPR_NODES`,
/// spec-wide total expr nodes > `MAX_SHRED_SPEC_EXPR_NODES`, unbound nested `Ctx(name)`,
/// and invalid/oversized nested `Const(v)`.
fn validate_shred_expr(
  root : ShredExpr,
  env : Map[String, Int32],
  spec_expr_nodes : Ref[Int32],
  const_budget : NodeBudget,
) -> Unit raise DatalogError {
  let stack : Array[ShredWork] = [ValExpr(root, 0)]
  let mut nodes = 0
  while stack.length() > 0 {
    guard stack.pop().unwrap() is ValExpr(e, depth) else {
      abort("unreachable")
    }
    nodes += 1
    if nodes > MAX_SHRED_EXPR_NODES {
      raise DatalogError::make(
        DecodeError,
        "ShredExpr expanded node count exceeded limit (\{MAX_SHRED_EXPR_NODES})",
      )
    }
    spec_expr_nodes.val += 1
    if spec_expr_nodes.val > MAX_SHRED_SPEC_EXPR_NODES {
      raise DatalogError::make(
        DecodeError,
        "ShredSpec total expression node count exceeded limit (\{MAX_SHRED_SPEC_EXPR_NODES})",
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
      Const(v) => validate_shred_const_value(v, budget=const_budget)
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
        if cands.length() >
          MAX_SHRED_SPEC_EXPR_NODES - spec_expr_nodes.val - stack.length() {
          raise DatalogError::make(
            DecodeError,
            "ShredSpec total expression node count exceeded limit (\{MAX_SHRED_SPEC_EXPR_NODES})",
          )
        }
        for i = cands.length() - 1; i >= 0; i = i - 1 {
          stack.push(ValExpr(cands[i], depth + 1))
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
  let work : Array[ShredWork] = []
  let empty_env : Map[String, Int32] = Map([])
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push(ValRule(spec.rules[i], empty_env, 0))
  }
  let mut rule_nodes = 0
  let spec_expr_nodes : Ref[Int32] = Ref(0)
  let const_budget = new_node_budget(MAX_SET_TREE_NODES)
  while work.length() > 0 {
    guard work.pop().unwrap() is ValRule(rule, parent_env, depth) else {
      abort("unreachable")
    }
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
    let env : Map[String, Int32] = Map([])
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
        EachElemIndexed(name) | EachEntry(name) => env[name] = 1
        _ => ()
      }
    }
    for pair in rule.bind {
      validate_shred_expr(pair.1, env, spec_expr_nodes, const_budget)
      env[pair.0] = 1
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
          validate_shred_expr(ce, env, spec_expr_nodes, const_budget)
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
      if rule.children.length() >
        MAX_SHRED_RULE_NODES - rule_nodes - work.length() {
        raise DatalogError::make(
          DecodeError,
          "ShredSpec expanded rule count exceeded limit (\{MAX_SHRED_RULE_NODES})",
        )
      }
      for i = rule.children.length() - 1; i >= 0; i = i - 1 {
        work.push(ValRule(rule.children[i], env, depth + 1))
      }
    }
  }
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

  let stager = new_fact_batch_stager(self.tables.length())
  let ctx : Array[ShredWork] = []
  let work : Array[ShredWork] = []
  let max_shred_steps = shred_step_limit(self.config.max_arena_cells)
  let mut shred_steps = 0
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push(StepNode(spec.rules[i], 0, doc, 0))
  }

  while work.length() > 0 {
    match work.pop().unwrap() {
      PushCtx(name, bv) => ctx.push(PushCtx(name, bv))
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
                  let raw_keys : Array[String] = Array(capacity=m.length())
                  m.each((k, _) => raw_keys.push(k))
                  let keys = sort_strings_lex(raw_keys)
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
              Some(bv) => ctx.push(PushCtx(pair.0, bv))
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
            stager.stage_row(self, rid, row, true)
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
      CoalesceFrame(_) | ValExpr(_) | ValRule(_) => abort("unreachable")
    }
  }
  stager.commit(self)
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
