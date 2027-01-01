///|
/// Iterative bounded JSON -> `@latticelog.ShredSpec` decoder for `wehhew/latticelog_js_bridge`.
///
/// Enforces:
/// - Rule & expression nesting depth <= 64 (iterative stacks, zero unbounded recursion)
/// - Total rules <= 4,096
/// - Per-expression nodes <= 4,096; total expression nodes <= 65,536
/// - `bind` as ordered `[name, expr][]`
/// - Native RFC 8259 `Const(Value)` decoding (`Int64`, `Float`, `Bool`, `Str`, `Set`, `$interval`, `$top`, `$custom`)
/// - Strict Int32 validation for `Index` and `maxDepth`

///|
const MAX_SHRED_DEPTH : Int32 = 64

///|
const MAX_SHRED_RULES : Int32 = 4096

///|
const MAX_SHRED_EXPR_NODES : Int32 = 4096

///|
const MAX_SHRED_EXPRS : Int32 = 65_536

///|
fn bounded_shred_cap(want : Int32, budget_left : Int32) -> Int32 {
  if want <= 0 || budget_left <= 0 {
    0
  } else if want > budget_left {
    budget_left
  } else {
    want
  }
}

///|
priv struct ShredParseBudget {
  mut rules_left : Int32
  mut exprs_left : Int32
}

///|
fn ShredParseBudget::take_rule(
  self : ShredParseBudget,
) -> Unit raise @latticelog.DatalogError {
  if self.rules_left <= 0 {
    raise @latticelog.DatalogError::resource_limit(
      "ShredSpec rule count exceeds limit",
      MAX_SHRED_RULES,
    )
  }
  self.rules_left -= 1
}

///|
fn ShredParseBudget::take_expr(
  self : ShredParseBudget,
) -> Unit raise @latticelog.DatalogError {
  if self.exprs_left <= 0 {
    raise @latticelog.DatalogError::resource_limit(
      "ShredSpec expression node count exceeds limit",
      MAX_SHRED_EXPRS,
    )
  }
  self.exprs_left -= 1
}

///|
fn decode_shred_step(j : Json) -> @latticelog.ShredStep raise @latticelog.DatalogError {
  guard j is Object(obj) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "ShredStep must be a JSON object",
    )
  }
  let op = match obj.get("op") {
    Some(String(s)) => s
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredStep requires string `op` field",
      )
  }
  match op {
    "field" => {
      check_strict_keys_map(obj, ["op", "name"], "ShredStep(field)")
      match obj.get("name") {
        Some(String(name)) => Field(name)
        _ =>
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "ShredStep(field) requires string `name`",
          )
      }
    }
    "index" => {
      check_strict_keys_map(obj, ["op", "index"], "ShredStep(index)")
      match obj.get("index") {
        Some(idx_j) => Index(parse_nonneg_int32_json(idx_j, "index"))
        None =>
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "ShredStep(index) requires non-negative Int32 `index`",
          )
      }
    }
    "eachElem" => {
      check_strict_keys_map(obj, ["op"], "ShredStep(eachElem)")
      EachElem
    }
    "eachElemIndexed" => {
      check_strict_keys_map(obj, ["op", "bind"], "ShredStep(eachElemIndexed)")
      match obj.get("bind") {
        Some(String(b)) => EachElemIndexed(b)
        _ =>
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "ShredStep(eachElemIndexed) requires string `bind`",
          )
      }
    }
    "eachEntry" => {
      check_strict_keys_map(obj, ["op", "bind"], "ShredStep(eachEntry)")
      match obj.get("bind") {
        Some(String(b)) => EachEntry(b)
        _ =>
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "ShredStep(eachEntry) requires string `bind`",
          )
      }
    }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "unknown ShredStep op `\{op}`",
      )
  }
}

///|
priv struct CoalesceFrame {
  items : Array[Json]
  mut idx : Int32
  out : Array[@latticelog.ShredExpr]
}

///|
/// Iterative `ShredExpr` decoder (max depth 64, per-expr nodes <= 4,096, total expr nodes <= 65,536).
fn decode_shred_expr(
  root : Json,
  budget : ShredParseBudget,
  val_budget : NodeBudget,
) -> @latticelog.ShredExpr raise @latticelog.DatalogError {
  let mut expr_nodes : Int32 = 0
  let decode_leaf = fn(
    j : Json,
  ) -> (@latticelog.ShredExpr?, Array[Json]?) raise @latticelog.DatalogError {
    if expr_nodes >= MAX_SHRED_EXPR_NODES {
      raise @latticelog.DatalogError::resource_limit(
        "ShredExpr node count exceeds limit",
        MAX_SHRED_EXPR_NODES,
      )
    }
    expr_nodes += 1
    budget.take_expr()
    guard j is Object(obj) else {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredExpr must be a JSON object",
      )
    }
    let op = match obj.get("op") {
      Some(String(s)) => s
      _ =>
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "ShredExpr requires string `op` field",
        )
    }
    match op {
      "self" => {
        check_strict_keys_map(obj, ["op"], "ShredExpr(self)")
        (Some(SelfVal), None)
      }
      "field" => {
        check_strict_keys_map(obj, ["op", "name"], "ShredExpr(field)")
        match obj.get("name") {
          Some(String(name)) => (Some(Field(name)), None)
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "ShredExpr(field) requires string `name`",
            )
        }
      }
      "path" => {
        check_strict_keys_map(obj, ["op", "segments"], "ShredExpr(path)")
        match obj.get("segments") {
          Some(Array(segs)) => {
            let out : Array[String] = Array(capacity=segs.length())
            for seg in segs {
              match seg {
                String(s) => out.push(s)
                _ =>
                  raise @latticelog.DatalogError::make(
                    InvalidJson,
                    "ShredExpr(path) segments must be strings",
                  )
              }
            }
            (Some(Path(out)), None)
          }
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "ShredExpr(path) requires string array `segments`",
            )
        }
      }
      "ctx" => {
        check_strict_keys_map(obj, ["op", "name"], "ShredExpr(ctx)")
        match obj.get("name") {
          Some(String(name)) => (Some(Ctx(name)), None)
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "ShredExpr(ctx) requires string `name`",
            )
        }
      }
      "const" => {
        check_strict_keys_map(obj, ["op", "value"], "ShredExpr(const)")
        match obj.get("value") {
          Some(vj) => {
            let v = decode_strict_any_scalar(vj, true, val_budget)
            (Some(Const(v)), None)
          }
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "ShredExpr(const) requires `value`",
            )
        }
      }
      "coalesce" => {
        check_strict_keys_map(obj, ["op", "exprs"], "ShredExpr(coalesce)")
        match obj.get("exprs") {
          Some(Array(items)) => (None, Some(items))
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "ShredExpr(coalesce) requires array `exprs`",
            )
        }
      }
      _ =>
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "unknown ShredExpr op `\{op}`",
        )
    }
  }
  match decode_leaf(root) {
    (Some(expr), _) => expr
    (_, Some(root_items)) => {
      let rem_expr_cap = bounded_shred_cap(
        MAX_SHRED_EXPR_NODES - expr_nodes,
        budget.exprs_left,
      )
      let rem_cap = bounded_shred_cap(root_items.length(), rem_expr_cap)
      let stack : Array[CoalesceFrame] = [
        {
          items: root_items,
          idx: 0,
          out: Array(capacity=rem_cap),
        },
      ]
      while stack.length() > 0 {
        let top_i = stack.length() - 1
        let frame = stack[top_i]
        if frame.idx < frame.items.length() {
          let item = frame.items[frame.idx]
          frame.idx += 1
          match decode_leaf(item) {
            (Some(expr), _) => frame.out.push(expr)
            (_, Some(sub_items)) => {
              if stack.length() >= MAX_SHRED_DEPTH {
                raise @latticelog.DatalogError::resource_limit(
                  "ShredExpr coalesce nesting exceeds depth limit",
                  MAX_SHRED_DEPTH,
                )
              }
              let sub_expr_cap = bounded_shred_cap(
                MAX_SHRED_EXPR_NODES - expr_nodes,
                budget.exprs_left,
              )
              let sub_cap = bounded_shred_cap(sub_items.length(), sub_expr_cap)
              stack.push({
                items: sub_items,
                idx: 0,
                out: Array(capacity=sub_cap),
              })
            }
            _ => ()
          }
        } else {
          let finished = stack.unsafe_pop()
          let expr : @latticelog.ShredExpr = Coalesce(finished.out)
          if stack.length() == 0 {
            return expr
          }
          stack[stack.length() - 1].out.push(expr)
        }
      }
      Coalesce([])
    }
    _ => SelfVal
  }
}

///|
priv struct RuleDecodeFrame {
  path : Array[@latticelog.ShredStep]
  rel : String?
  cols : Array[@latticelog.ShredExpr]
  bind : Array[(String, @latticelog.ShredExpr)]
  optional : Bool
  raw_children : Array[Json]
  mut child_idx : Int32
  children : Array[@latticelog.ShredRule]
}

///|
fn parse_rule_header(
  j : Json,
  budget : ShredParseBudget,
  val_budget : NodeBudget,
) -> RuleDecodeFrame raise @latticelog.DatalogError {
  budget.take_rule()
  guard j is Object(obj) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "ShredRule must be a JSON object",
    )
  }
  check_strict_keys_map(
    obj,
    ["path", "rel", "cols", "bind", "children", "optional"],
    "ShredRule",
  )
  let path : Array[@latticelog.ShredStep] = []
  match obj.get("path") {
    None => ()
    Some(Array(arr)) =>
      for s in arr {
        path.push(decode_shred_step(s))
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredRule `path` must be an array of ShredStep",
      )
  }
  let rel : String? = match obj.get("rel") {
    None => None
    Some(String(s)) => Some(s)
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredRule `rel` must be a string",
      )
  }
  let cols : Array[@latticelog.ShredExpr] = []
  match obj.get("cols") {
    None => ()
    Some(Array(arr)) =>
      for e in arr {
        cols.push(decode_shred_expr(e, budget, val_budget))
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredRule `cols` must be an array of ShredExpr",
      )
  }
  let bind : Array[(String, @latticelog.ShredExpr)] = []
  match obj.get("bind") {
    None => ()
    Some(Array(pairs)) =>
      for pair in pairs {
        match pair {
          Array(p) if p.length() == 2 =>
            match p[0] {
              String(bname) =>
                bind.push((bname, decode_shred_expr(p[1], budget, val_budget)))
              _ =>
                raise @latticelog.DatalogError::make(
                  InvalidJson,
                  "ShredRule `bind` entry name must be a string",
                )
            }
          _ =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "ShredRule `bind` must be an array of [name, expr] pairs",
            )
        }
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredRule `bind` must be an ordered array of [name, expr] pairs",
      )
  }
  let optional : Bool = match obj.get("optional") {
    None => false
    Some(True) => true
    Some(False) => false
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredRule `optional` must be a boolean",
      )
  }
  let raw_children : Array[Json] = match obj.get("children") {
    None => []
    Some(Array(arr)) => arr
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredRule `children` must be an array of ShredRule",
      )
  }
  {
    path,
    rel,
    cols,
    bind,
    optional,
    raw_children,
    child_idx: 0,
    children: Array(
      capacity=bounded_shred_cap(raw_children.length(), budget.rules_left),
    ),
  }
}

///|
fn decode_shred_rule_iter(
  root : Json,
  budget : ShredParseBudget,
  val_budget : NodeBudget,
) -> @latticelog.ShredRule raise @latticelog.DatalogError {
  let stack : Array[RuleDecodeFrame] = [
    parse_rule_header(root, budget, val_budget),
  ]
  while stack.length() > 0 {
    let top_i = stack.length() - 1
    let frame = stack[top_i]
    if frame.child_idx < frame.raw_children.length() {
      let child_j = frame.raw_children[frame.child_idx]
      frame.child_idx += 1
      // Root rule is depth 0 (`stack.length() == 1`); depth 64 has `stack.length() == 65`.
      // Reject pushing a child at depth 65 to match `datalog/json_shred.mbt` (`MAX_SHRED_RULE_DEPTH = 64`).
      if stack.length() > MAX_SHRED_DEPTH {
        raise @latticelog.DatalogError::resource_limit(
          "ShredRule nesting exceeds depth limit",
          MAX_SHRED_DEPTH,
        )
      }
      stack.push(parse_rule_header(child_j, budget, val_budget))
    } else {
      let f = stack.unsafe_pop()
      let rule = match f.rel {
        Some(r) =>
          @latticelog.ShredRule::new(
            path=f.path,
            rel=r,
            cols=f.cols,
            bind=f.bind,
            children=f.children,
            optional=f.optional,
          )
        None =>
          @latticelog.ShredRule::new(
            path=f.path,
            cols=f.cols,
            bind=f.bind,
            children=f.children,
            optional=f.optional,
          )
      }
      if stack.length() == 0 {
        return rule
      }
      stack[stack.length() - 1].children.push(rule)
    }
  }
  @latticelog.ShredRule::new()
}

///|
fn decode_shred_spec_json(
  spec_j : Json,
  val_budget : NodeBudget,
) -> @latticelog.ShredSpec raise @latticelog.DatalogError {
  guard spec_j is Object(obj) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "ShredSpec must be a JSON object",
    )
  }
  check_strict_keys_map(obj, ["rules", "maxDepth"], "ShredSpec")
  let raw_rules = match obj.get("rules") {
    Some(Array(arr)) => arr
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "ShredSpec requires array `rules`",
      )
  }
  let max_depth : Int32 = match obj.get("maxDepth") {
    None => 256
    Some(md_j) => {
      let md = parse_nonneg_int32_json(md_j, "maxDepth")
      if md <= 0 {
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "ShredSpec `maxDepth` must be >= 1",
        )
      }
      md
    }
  }
  let budget : ShredParseBudget = {
    rules_left: MAX_SHRED_RULES,
    exprs_left: MAX_SHRED_EXPRS,
  }
  let rules : Array[@latticelog.ShredRule] = Array(
    capacity=bounded_shred_cap(raw_rules.length(), budget.rules_left),
  )
  for rj in raw_rules {
    rules.push(decode_shred_rule_iter(rj, budget, val_budget))
  }
  @latticelog.ShredSpec::new(rules, max_depth~)
}
