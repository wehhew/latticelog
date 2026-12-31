///|
fn register_rel_or_lat(
  schemas : Array[RelSchema],
  name_to_id : Map[String, Int32],
  name : String,
  kind_label : String,
  raw_cols : Array[ColSpec],
  lat_spec : (String, LatticeKind)?,
  sp : Span,
  src : String,
  env : CheckEnv,
) -> Unit raise DatalogError {
  if lookup_builtin_arity(name) is Some(_) || env.has_fn(name) {
    raise DatalogError::make(
      DuplicateDeclaration,
      "\{kind_label} name `\{name}` conflicts with registered function `\{name}`",
      span=sp,
      source=src,
      hint="choose a \{kind_label} name that does not shadow a built-in or custom function",
    )
  }
  if name_to_id.contains(name) {
    raise DatalogError::make(
      DuplicateDeclaration,
      "duplicate \{kind_label} declaration `\{name}`",
      span=sp,
      source=src,
    )
  }
  let extra_val : String? = match lat_spec {
    Some((vn, _)) => Some(vn)
    None => None
  }
  check_unique_col_names(name, raw_cols, extra_val, sp, src)
  if lat_spec is Some((_, Custom(lname))) && !env.has_lattice(lname) {
    let known : Array[String] = [
      "Min<Int>", "Max<Int>", "Min<Float>", "Max<Float>", "BoolOr", "BoolAnd", "SetUnion",
      "Flat<Int>", "Interval",
    ]
    env.push_lattice_names(known)
    let hint = match suggest_closest(lname, known) {
      Some(sug) =>
        Some(
          "did you mean `\{sug}`? Or register it via `engine.register_lattice(...)` before loading the program.",
        )
      None =>
        Some(
          "register custom lattice `\{lname}` via `engine.register_lattice(...)` before loading the program.",
        )
    }
    raise DatalogError::make(
      UnknownLattice,
      "unknown lattice `\{lname}` in declaration of `\{name}`",
      span=sp,
      source=src,
      hint?,
    )
  }
  let cols : Array[(String, ColType)] = Array(capacity=raw_cols.length())
  for c in raw_cols {
    cols.push((c.name, c.ty))
  }
  let id = schemas.length()
  schemas.push({ name, id, key_cols: cols, lattice: lat_spec, })
  name_to_id[name] = id
}

///|
fn check_value_atom_types(
  sch : RelSchema,
  rel_name : String,
  keys : Array[Expr],
  lat_val : Expr?,
  var_types : ExprTypeEnv,
  env : CheckEnv,
  src : String,
  prefix : String,
) -> Unit raise DatalogError {
  for ci = 0; ci < keys.length(); ci = ci + 1 {
    let ke = keys[ci]
    let actual = check_expr_type(
      ke,
      var_types,
      env,
      src,
      "\{prefix} `\{rel_name}`",
    )
    ignore(
      unify_expr_type_or_err(
        Scalar(sch.key_cols[ci].1),
        actual,
        ke.span(),
        src,
        "\{prefix} `\{rel_name}` column `\{sch.key_cols[ci].0}`",
      ),
    )
  }
  match (sch.lattice, lat_val) {
    (Some((vname, lat_kind)), Some(ve)) =>
      check_lattice_val_expr_type(
        lat_kind,
        ve,
        var_types,
        env,
        src,
        "\{prefix} `\{rel_name}` lattice column `\{vname}`",
      )
    _ => ()
  }
}

///|
fn check_pat_atom_cols(
  sch : RelSchema,
  atom : AtomPat,
  src : String,
  key_desc_prefix : String,
  lat_desc_prefix : String,
  on_var : (String, Span, ExprType, String, Bool) -> Unit raise DatalogError,
) -> Unit raise DatalogError {
  for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
    let col_et = Scalar(sch.key_cols[ci].1)
    let desc = "\{key_desc_prefix} column `\{sch.key_cols[ci].0}`"
    match atom.keys[ci] {
      Var(vname, vsp) => on_var(vname, vsp, col_et, desc, false)
      pat => check_pattern_literal_type(pat, col_et, src, desc)
    }
  }
  match (sch.lattice, atom.lat_val) {
    (Some((vcol, lat_kind)), Some(pat)) => {
      let l_et = lattice_expr_type(lat_kind)
      let desc = "\{lat_desc_prefix} column `\{vcol}`"
      match pat {
        Var(vname, vsp) => on_var(vname, vsp, l_et, desc, true)
        _ => check_pattern_literal_type(pat, l_et, src, desc)
      }
    }
    _ => ()
  }
}

///|
fn require_agg_col(
  inner_types : ExprTypeEnv,
  col : String?,
  col_span : Span?,
  rel_name : String,
  src : String,
) -> (String, Span, ExprType) raise DatalogError {
  let col_name = col.unwrap()
  let csp = col_span.unwrap()
  match inner_types.get(col_name) {
    Some(et) => (col_name, csp, et)
    None =>
      raise DatalogError::make(
        UnboundVariable,
        "aggregation column `\{col_name}` does not appear in `over \{rel_name}(...)`",
        span=csp,
        source=src,
        hint="bind `\{col_name}` inside `over \{rel_name}(...)`",
      )
  }
}

///|
/// Validates, order-independently type-checks, polarity-checks (two-pass E006),
/// and stratifies a parsed `ProgramAst` together with any previously committed
/// schemas and already-resolved rules (`existing_rules`).
fn check_program(
  ast : ProgramAst,
  base_schemas : Array[RelSchema],
  existing_rules : Array[RuleStmt],
  env : CheckEnv,
  existing_rule_sources~ : Array[String] = [],
) -> CheckedProgram raise DatalogError {
  let schemas : Array[RelSchema] = []
  let name_to_id : Map[String, Int32] = Map([])
  for s in base_schemas {
    let id = schemas.length()
    schemas.push({ name: s.name, id, key_cols: s.key_cols, lattice: s.lattice, })
    name_to_id[s.name] = id
  }

  let facts : Array[FactStmt] = []
  let existing_rule_count = existing_rules.length()
  let rules : Array[RuleStmt] = Array(capacity=existing_rule_count)
  let rule_sources : Array[String] = Array(capacity=existing_rule_count)
  for i = 0; i < existing_rule_count; i = i + 1 {
    rules.push(existing_rules[i])
    rule_sources.push(
      if i < existing_rule_sources.length() {
        existing_rule_sources[i]
      } else {
        ""
      },
    )
  }

  // Step 1: Collect & validate declarations (forbid built-in/custom fn & duplicate col names)
  for stmt in ast.stmts {
    match stmt {
      Rel(d) =>
        register_rel_or_lat(
          schemas,
          name_to_id,
          d.name,
          "relation",
          d.cols,
          None,
          d.span,
          ast.source,
          env,
        )
      Lat(d) =>
        register_rel_or_lat(
          schemas,
          name_to_id,
          d.name,
          "lattice",
          d.key_cols,
          Some((d.val_name, d.lattice)),
          d.span,
          ast.source,
          env,
        )
      Fact(f) => facts.push(f)
      Rule(r) => {
        rules.push(r)
        rule_sources.push(ast.source)
      }
    }
  }

  // Step 2: Validate ground facts (arity, groundness, static column types)
  let empty_types = ExprTypeEnv::new()
  for f in facts {
    let sch = find_rel_schema(
      schemas,
      name_to_id,
      f.rel,
      f.span,
      ast.source,
      env,
      false,
    )
    check_atom_arity(
      sch,
      f.keys.length(),
      f.lat_val is Some(_),
      f.span,
      ast.source,
    )
    check_value_atom_types(
      sch,
      f.rel,
      f.keys,
      f.lat_val,
      empty_types,
      env,
      ast.source,
      "ground fact",
    )
  }

  // Step 3: Validate all rules (order-independent unification + unified Let/Agg DAG + Pass 1 edges)
  let dep_edges : Array[DepEdge] = []
  let rule_body_schemas : Array[Array[RelSchema?]] = []
  let rule_bind_orders : Array[Array[Int32]] = []
  let agg_rule_starts : Array[Int32] = [0]
  let agg_body_idx : Array[Int32] = []
  let agg_res_types : Array[ExprType] = []
  let agg_group_starts : Array[Int32] = [0]
  let agg_group_names : Array[String] = []

  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let is_new_rule = r_idx >= existing_rule_count
    let r_src = rule_sources[r_idx]
    let rule = if is_new_rule {
      let raw = rules[r_idx]
      let resolved_body = resolve_rule_body_calls(
        raw.body,
        schemas,
        name_to_id,
        env,
        r_src,
      )
      let resolved : RuleStmt = {
        head: raw.head,
        body: resolved_body,
        span: raw.span,
      }
      rules[r_idx] = resolved
      resolved
    } else {
      rules[r_idx]
    }
    let head_sch = find_rel_schema(
      schemas,
      name_to_id,
      rule.head.rel,
      rule.head.span,
      r_src,
      env,
      false,
    )
    check_atom_arity(
      head_sch,
      rule.head.keys.length(),
      rule.head.lat_val is Some(_),
      rule.head.span,
      r_src,
    )

    let var_types = ExprTypeEnv::new()
    let pos_vars : Map[String, Int32] = Map([])
    let b_schemas : Array[RelSchema?] = Array::make(rule.body.length(), None)

    // Pass 1a: PosAtom bindings, literal pattern type checks, & cross-atom join type unification
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      if rule.body[b_idx] is PosAtom(atom) {
        let sch = find_rel_schema(
          schemas,
          name_to_id,
          atom.rel,
          atom.span,
          r_src,
          env,
          false,
        )
        check_atom_arity(
          sch,
          atom.keys.length(),
          atom.lat_val is Some(_),
          atom.span,
          r_src,
        )
        b_schemas[b_idx] = Some(sch)
        check_pat_atom_cols(
          sch,
          atom,
          r_src,
          "atom `\{atom.rel}`",
          "lattice atom `\{atom.rel}`",
          (vname, vsp, col_et, desc, is_lat) => {
            pos_vars[vname] = 1
            match var_types.get(vname) {
              Some(prev) => {
                let role = if is_lat { "variable" } else { "join variable" }
                var_types.set(
                  vname,
                  unify_expr_type_or_err(
                    prev,
                    col_et,
                    vsp,
                    r_src,
                    "\{role} `\{vname}` in \{desc}",
                  ),
                )
              }
              None => var_types.set(vname, col_et)
            }
          },
        )
      }
    }

    // Pass 1b: Unified topological DAG over `LetBind ∪ AggBind`
    let bind_order = topo_sort_binds(rule, pos_vars, r_src)
    rule_bind_orders.push(bind_order)

    let outer_groupable : Map[String, Int32] = Map([])
    pos_vars.each(fn(k, _) { outer_groupable[k] = 1 })

    for b_idx in bind_order {
      match rule.body[b_idx] {
        LetBind(target~, target_span~, expr~) => {
          let rhs_ty = check_expr_type(
            expr,
            var_types,
            env,
            r_src,
            "`let \{target}` expression",
          )
          match var_types.get(target) {
            Some(prev) =>
              var_types.set(
                target,
                unify_expr_type_or_err(
                  prev,
                  rhs_ty,
                  target_span,
                  r_src,
                  "unified `let \{target}` binding",
                ),
              )
            None => var_types.set(target, rhs_ty)
          }
          outer_groupable[target] = 1
        }
        AggBind(target~, op~, col~, col_span~, atom~, span~, ..) => {
          let agg_sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            r_src,
            env,
            false,
          )
          check_atom_arity(
            agg_sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            r_src,
          )
          b_schemas[b_idx] = Some(agg_sch)

          let group_seen : Map[String, Int32] = Map([])
          let inner_types = ExprTypeEnv::new()

          check_pat_atom_cols(
            agg_sch,
            atom,
            r_src,
            "`agg over \{atom.rel}`",
            "`agg over \{atom.rel}` lattice",
            (vname, vsp, col_et, desc, _is_lat) => {
              let mut merged = match inner_types.get(vname) {
                Some(prev) =>
                  unify_expr_type_or_err(
                    prev,
                    col_et,
                    vsp,
                    r_src,
                    "repeated variable `\{vname}` in \{desc}",
                  )
                None => col_et
              }
              if outer_groupable.contains(vname) {
                merged = unify_expr_type_or_err(
                  var_types.get(vname).unwrap(),
                  merged,
                  vsp,
                  r_src,
                  "group-by variable `\{vname}` in \{desc}",
                )
                var_types.set(vname, merged)
                if !group_seen.contains(vname) {
                  group_seen[vname] = 1
                  agg_group_names.push(vname)
                }
              }
              inner_types.set(vname, merged)
            },
          )

          let res_ty : ColType = match op {
            Count => Int
            CountDistinct => {
              ignore(
                require_agg_col(inner_types, col, col_span, atom.rel, r_src),
              )
              Int
            }
            CollectSet => {
              ignore(
                require_agg_col(inner_types, col, col_span, atom.rel, r_src),
              )
              Set
            }
            Sum | Min | Max => {
              let (col_name, csp, et) = require_agg_col(
                inner_types,
                col,
                col_span,
                atom.rel,
                r_src,
              )
              match et {
                Scalar(Int) => Int
                Scalar(Float) => Float
                Scalar(Any) => Any
                other =>
                  raise DatalogError::make(
                    TypeMismatch,
                    "cannot apply numeric aggregation to non-numeric column `\{col_name}` of type `\{expr_type_name(other)}`",
                    span=csp,
                    source=r_src,
                    hint="`sum`/`min`/`max` only support `Int`, `Float`, `Min<T>`, or `Max<T>` columns",
                  )
              }
            }
          }
          agg_body_idx.push(b_idx)
          agg_res_types.push(Scalar(res_ty))
          agg_group_starts.push(agg_group_names.length())
          var_types.set(target, Scalar(res_ty))
          outer_groupable[target] = 1

          dep_edges.push({
            from_rel: agg_sch.id,
            to_rel: head_sch.id,
            kind: Strict("aggregation over `\{agg_sch.name}`"),
            span,
            source: r_src,
            is_e006: false,
            is_new: is_new_rule,
          })
        }
        _ => ()
      }
    }

    // Pass 2: Check NegAtoms, Filters (must be Bool!), and Head column types
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      match rule.body[b_idx] {
        NegAtom(atom, nsp) => {
          let neg_sch = find_rel_schema(
            schemas,
            name_to_id,
            atom.rel,
            atom.span,
            r_src,
            env,
            true,
          )
          check_atom_arity(
            neg_sch,
            atom.keys.length(),
            atom.lat_val is Some(_),
            atom.span,
            r_src,
          )
          b_schemas[b_idx] = Some(neg_sch)
          check_pat_atom_cols(
            neg_sch,
            atom,
            r_src,
            "negated atom `not \{atom.rel}`",
            "negated atom `not \{atom.rel}`",
            (vname, vsp, col_et, desc, is_lat) => {
              match var_types.get(vname) {
                Some(vt) =>
                  ignore(unify_expr_type_or_err(col_et, vt, vsp, r_src, desc))
                None => {
                  let hint = if is_lat {
                    "use `_` to test key absence (`not \{atom.rel}(...; _)`) or bind `\{vname}` positively"
                  } else {
                    "bind `\{vname}` in a positive body atom or use `_`"
                  }
                  raise DatalogError::make(
                    UnboundVariable,
                    "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                    span=vsp,
                    source=r_src,
                    hint~,
                  )
                }
              }
            },
          )
          dep_edges.push({
            from_rel: neg_sch.id,
            to_rel: head_sch.id,
            kind: Strict("negation `not \{neg_sch.name}`"),
            span: nsp,
            source: r_src,
            is_e006: false,
            is_new: is_new_rule,
          })
        }
        Filter(e) => {
          let ft = check_expr_type(e, var_types, env, r_src, "rule filter")
          ignore(
            unify_expr_type_or_err(
              Scalar(Bool),
              ft,
              e.span(),
              r_src,
              "rule filter",
            ),
          )
        }
        _ => ()
      }
    }

    // Head key columns & lattice value column type checks
    check_value_atom_types(
      head_sch,
      rule.head.rel,
      rule.head.keys,
      rule.head.lat_val,
      var_types,
      env,
      r_src,
      "head",
    )

    // Pass 1 E006 edge labeling per positive body atom
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      if rule.body[b_idx] is PosAtom(atom) {
        let b_sch = b_schemas[b_idx].unwrap()
        match b_sch.lattice {
          None =>
            dep_edges.push({
              from_rel: b_sch.id,
              to_rel: head_sch.id,
              kind: Monotone,
              span: atom.span,
              source: r_src,
              is_e006: false,
              is_new: is_new_rule,
            })
          Some(_) => {
            let single = Array::make(rule.body.length(), false)
            single[b_idx] = true
            match
              check_rule_monotonicity(
                rule, head_sch, b_schemas, bind_order, single, env,
              ) {
              None =>
                dep_edges.push({
                  from_rel: b_sch.id,
                  to_rel: head_sch.id,
                  kind: Monotone,
                  span: atom.span,
                  source: r_src,
                  is_e006: false,
                  is_new: is_new_rule,
                })
              Some((reason, err_sp)) =>
                dep_edges.push({
                  from_rel: b_sch.id,
                  to_rel: head_sch.id,
                  kind: Strict(reason),
                  span: err_sp,
                  source: r_src,
                  is_e006: true,
                  is_new: is_new_rule,
                })
            }
          }
        }
      }
    }

    agg_rule_starts.push(agg_body_idx.length())
    rule_body_schemas.push(b_schemas)
  }

  // Step 4: Tarjan SCC stratification
  let n_rels = schemas.length()
  let adj : Array[Array[Int32]] = Array::makei(n_rels, fn(_) { [] })
  for e in dep_edges {
    adj[e.to_rel].push(e.from_rel)
  }
  let sccs = tarjan_scc(n_rels, adj)
  let rel_stratum = Array::make(n_rels, 0)
  for s_idx = 0; s_idx < sccs.length(); s_idx = s_idx + 1 {
    for rid in sccs[s_idx] {
      rel_stratum[rid] = s_idx
    }
  }

  let check_strict_edge = fn(e : DepEdge) -> Unit raise DatalogError {
    if rel_stratum[e.from_rel] == rel_stratum[e.to_rel] {
      if e.kind is Strict(reason) {
        let from_name = schemas[e.from_rel].name
        let cycle = format_scc_cycle(
          schemas,
          rel_stratum,
          adj,
          e.from_rel,
          e.to_rel,
        )
        if e.is_e006 {
          raise DatalogError::make(
            NonMonotoneLatticeRead,
            "\{reason} (cycle: \{cycle})",
            span=e.span,
            source=e.source,
            hint="move the non-monotone read of `\{from_name}` into a separate relation in a strictly higher stratum",
          )
        } else {
          raise DatalogError::make(
            StratificationCycle,
            "unstratifiable cycle through \{reason}: \{cycle}",
            span=e.span,
            source=e.source,
            hint="break the cycle so negation or aggregation only reads relations from strictly lower strata",
          )
        }
      }
    }
  }
  // Prefer blaming newly-added edges when a multi-round load closes an illegal cycle
  for e in dep_edges {
    if e.is_new {
      check_strict_edge(e)
    }
  }
  for e in dep_edges {
    if !e.is_new {
      check_strict_edge(e)
    }
  }

  // Step 5: Pass 2 — Joint intra-SCC ValTone check
  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let rule = rules[r_idx]
    let head_id = name_to_id[rule.head.rel]
    let head_sch = schemas[head_id]
    let h_stratum = rel_stratum[head_id]
    let b_schemas = rule_body_schemas[r_idx]
    let active_in_scc = Array::make(rule.body.length(), false)
    let mut active_cnt = 0
    for b_idx = 0; b_idx < rule.body.length(); b_idx = b_idx + 1 {
      if rule.body[b_idx] is PosAtom(_) {
        let b_sch = b_schemas[b_idx].unwrap()
        if b_sch.lattice is Some(_) && rel_stratum[b_sch.id] == h_stratum {
          active_in_scc[b_idx] = true
          active_cnt += 1
        }
      }
    }
    if active_cnt > 0 {
      match
        check_rule_monotonicity(
          rule,
          head_sch,
          b_schemas,
          rule_bind_orders[r_idx],
          active_in_scc,
          env,
        ) {
        Some((reason, err_sp)) =>
          raise DatalogError::make(
            NonMonotoneLatticeRead,
            reason,
            span=err_sp,
            source=rule_sources[r_idx],
            hint="separate conflicting lattice reads across strata or avoid non-monotone operations inside recursive cycles",
          )
        None => ()
      }
    }
  }

  // Step 6: Group rules by stratum & build inter-stratum DAG
  let n_strata = sccs.length()
  let strata_rules : Array[Array[Int32]] = Array::makei(n_strata, fn(_) { [] })
  let strata_recursive = Array::make(n_strata, false)
  for r_idx = 0; r_idx < rules.length(); r_idx = r_idx + 1 {
    let head_id = name_to_id[rules[r_idx].head.rel]
    let s = rel_stratum[head_id]
    strata_rules[s].push(r_idx)
    let b_schemas = rule_body_schemas[r_idx]
    for b_idx = 0; b_idx < rules[r_idx].body.length(); b_idx = b_idx + 1 {
      if rules[r_idx].body[b_idx] is PosAtom(_) {
        let b_id = b_schemas[b_idx].unwrap().id
        if rel_stratum[b_id] == s {
          strata_recursive[s] = true
        }
      }
    }
  }

  let raw_fs : Array[Int32] = []
  let raw_ts : Array[Int32] = []
  let raw_strict : Array[Bool] = []
  for e in dep_edges {
    let fs = rel_stratum[e.from_rel]
    let ts = rel_stratum[e.to_rel]
    if fs != ts {
      raw_fs.push(fs)
      raw_ts.push(ts)
      raw_strict.push(e.kind is Strict(_))
    }
  }
  let stratum_edge_starts = Array::make(n_strata + 1, 0)
  let stratum_edge_tos : Array[Int32] = []
  let stratum_edge_strict : Array[Bool] = []
  let mut cur_s = 0
  let emit_edge = fn(fs : Int32, ts : Int32, is_strict : Bool) -> Unit {
    while cur_s < fs {
      cur_s += 1
      stratum_edge_starts[cur_s] = stratum_edge_tos.length()
    }
    stratum_edge_tos.push(ts)
    stratum_edge_strict.push(is_strict)
  }
  if raw_fs.length() > 0 {
    let idx : Array[Int32] = Array(capacity=raw_fs.length())
    for i = 0; i < raw_fs.length(); i = i + 1 {
      idx.push(i)
    }
    idx.sort_by((a, b) => {
      let c0 = raw_fs[a].compare(raw_fs[b])
      if c0 != 0 {
        c0
      } else {
        raw_ts[a].compare(raw_ts[b])
      }
    })
    let i0 = idx[0]
    let mut prev_fs = raw_fs[i0]
    let mut prev_ts = raw_ts[i0]
    let mut prev_strict = raw_strict[i0]
    for k = 1; k < idx.length(); k = k + 1 {
      let ik = idx[k]
      let efs = raw_fs[ik]
      let ets = raw_ts[ik]
      let est = raw_strict[ik]
      if efs == prev_fs && ets == prev_ts {
        prev_strict = prev_strict || est
      } else {
        emit_edge(prev_fs, prev_ts, prev_strict)
        prev_fs = efs
        prev_ts = ets
        prev_strict = est
      }
    }
    emit_edge(prev_fs, prev_ts, prev_strict)
  }
  while cur_s < n_strata {
    cur_s += 1
    stratum_edge_starts[cur_s] = stratum_edge_tos.length()
  }

  {
    schemas,
    name_to_id,
    facts,
    rules,
    rule_sources,
    agg_rule_starts,
    agg_body_idx,
    agg_res_types,
    agg_group_starts,
    agg_group_names,
    rel_stratum,
    strata_rels: sccs,
    strata_rules,
    strata_recursive,
    stratum_edge_starts,
    stratum_edge_tos,
    stratum_edge_strict,
  }
}

///|
fn format_scc_cycle(
  schemas : Array[RelSchema],
  rel_stratum : Array[Int32],
  adj : Array[Array[Int32]],
  from_rel : Int32,
  to_rel : Int32,
) -> String {
  let n_rels = schemas.length()
  let scc_id = rel_stratum[from_rel]
  // Backward BFS from `from_rel` to `to_rel` over incoming edges `adj`:
  // -2 = unvisited, -3 = predecessor of current node, -1 = root, >= 0 = next hop
  let next_hop = Array::make(n_rels, -2)
  let queue : Array[Int32] = [from_rel]
  next_hop[from_rel] = -1
  let mut head = 0
  while head < queue.length() {
    let u = queue[head]
    head += 1
    if u == to_rel {
      break
    }
    for v in adj[u] {
      if rel_stratum[v] == scc_id && next_hop[v] == -2 {
        next_hop[v] = -3
      }
    }
    for v = 0; v < n_rels; v = v + 1 {
      if next_hop[v] == -3 {
        next_hop[v] = u
        queue.push(v)
      }
    }
  }
  let sb = StringBuilder()
  sb.write_char('`')
  sb.write_string(schemas[from_rel].name)
  sb.write_char('`')
  let mut cur = to_rel
  while cur >= 0 {
    sb.write_string(" -> `")
    sb.write_string(schemas[cur].name)
    sb.write_char('`')
    cur = next_hop[cur]
  }
  sb.to_string()
}

///|
/// Builds a human- and JSON-inspectable `PlanSummary` from a `CheckedProgram`.
fn build_plan_summary(
  checked : CheckedProgram,
  indexes : Array[String],
) -> PlanSummary {
  let strata : Array[StratumPlan] = Array(capacity=checked.strata_rels.length())
  for s = 0; s < checked.strata_rels.length(); s = s + 1 {
    let rel_names : Array[String] = Array(
      capacity=checked.strata_rels[s].length(),
    )
    for rid in checked.strata_rels[s] {
      rel_names.push(checked.schemas[rid].name)
    }
    strata.push({
      stratum: s,
      relations: rel_names,
      is_recursive: checked.strata_recursive[s],
      rule_count: checked.strata_rules[s].length(),
    })
  }
  let relations = Array::makei(checked.schemas.length(), i => {
    let s = checked.schemas[i]
    { name: s.name, id: s.id, key_cols: s.key_cols.copy(), lattice: s.lattice, }
  })
  {
    relations,
    strata,
    rule_count: checked.rules.length(),
    fact_count: checked.facts.length(),
    indexes,
  }
}
