///|
/// Validates, order-independently type-checks, polarity-checks (two-pass E006),
/// and stratifies a parsed `ProgramAst` together with any previously committed
/// schemas and already-resolved rules (`existing_rules`).
fn check_program(
  ast : ProgramAst,
  base_schemas : Array[RelSchema],
  existing_rules : Array[(RuleStmt, String)],
  env : CheckEnv,
) -> CheckedProgram raise DatalogError {
  let schemas : Array[RelSchema] = []
  let name_to_id : Map[String, Int32] = Map([])
  for s in base_schemas {
    let id = schemas.length()
    schemas.push({ name: s.name, id, key_cols: s.key_cols, lattice: s.lattice, })
    name_to_id[s.name] = id
  }

  let facts : Array[FactStmt] = []
  let rules : Array[RuleStmt] = Array(capacity=existing_rules.length())
  let rule_sources : Array[String] = Array(capacity=existing_rules.length())
  let existing_rule_count = existing_rules.length()
  for pair in existing_rules {
    rules.push(pair.0)
    rule_sources.push(pair.1)
  }

  // Step 1: Collect & validate declarations (forbid built-in/custom fn & duplicate col names)
  for stmt in ast.stmts {
    match stmt {
      Rel(d) => {
        if lookup_builtin_arity(d.name) is Some(_) || env.has_fn(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "relation name `\{d.name}` conflicts with registered function `\{d.name}`",
            span=d.span,
            source=ast.source,
            hint="choose a relation name that does not shadow a built-in or custom function",
          )
        }
        if name_to_id.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate relation declaration `\{d.name}`",
            span=d.span,
            source=ast.source,
          )
        }
        check_unique_col_names(d.name, d.cols, None, d.span, ast.source)
        let cols : Array[(String, ColType)] = Array(capacity=d.cols.length())
        for c in d.cols {
          cols.push((c.name, c.ty))
        }
        let id = schemas.length()
        schemas.push({ name: d.name, id, key_cols: cols, lattice: None, })
        name_to_id[d.name] = id
      }
      Lat(d) => {
        if lookup_builtin_arity(d.name) is Some(_) || env.has_fn(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "lattice name `\{d.name}` conflicts with registered function `\{d.name}`",
            span=d.span,
            source=ast.source,
            hint="choose a lattice name that does not shadow a built-in or custom function",
          )
        }
        if name_to_id.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate lattice declaration `\{d.name}`",
            span=d.span,
            source=ast.source,
          )
        }
        check_unique_col_names(
          d.name,
          d.key_cols,
          Some(d.val_name),
          d.span,
          ast.source,
        )
        if d.lattice is Custom(lname) && !env.has_lattice(lname) {
          let known : Array[String] = [
            "Min<Int>", "Max<Int>", "Min<Float>", "Max<Float>", "BoolOr", "BoolAnd",
            "SetUnion", "Flat<Int>", "Interval",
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
            "unknown lattice `\{lname}` in declaration of `\{d.name}`",
            span=d.span,
            source=ast.source,
            hint?,
          )
        }
        let cols : Array[(String, ColType)] = Array(
          capacity=d.key_cols.length(),
        )
        for c in d.key_cols {
          cols.push((c.name, c.ty))
        }
        let id = schemas.length()
        schemas.push({
          name: d.name,
          id,
          key_cols: cols,
          lattice: Some((d.val_name, d.lattice)),
        })
        name_to_id[d.name] = id
      }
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
    for ci = 0; ci < f.keys.length(); ci = ci + 1 {
      let ke = f.keys[ci]
      let actual = check_expr_type(
        ke,
        empty_types,
        env,
        ast.source,
        "ground fact `\{f.rel}`",
      )
      ignore(
        unify_expr_type_or_err(
          Scalar(sch.key_cols[ci].1),
          actual,
          ke.span(),
          ast.source,
          "ground fact `\{f.rel}` column `\{sch.key_cols[ci].0}`",
        ),
      )
    }
    match (sch.lattice, f.lat_val) {
      (Some((vname, lat_kind)), Some(ve)) =>
        check_lattice_val_expr_type(
          lat_kind,
          ve,
          empty_types,
          env,
          ast.source,
          "ground fact `\{f.rel}` lattice column `\{vname}`",
        )
      _ => ()
    }
  }

  // Step 3: Validate all rules (order-independent unification + unified Let/Agg DAG + Pass 1 edges)
  let dep_edges : Array[DepEdge] = []
  let rule_body_schemas : Array[Array[RelSchema?]] = []
  let rule_bind_orders : Array[Array[Int32]] = []
  let agg_meta : Array[Array[(Int32, ColType, Array[String])]] = []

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
    let rule_aggs : Array[(Int32, ColType, Array[String])] = []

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
        for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
          let col_ty = Scalar(sch.key_cols[ci].1)
          let desc = "atom `\{atom.rel}` column `\{sch.key_cols[ci].0}`"
          match atom.keys[ci] {
            Var(vname, vsp) => {
              pos_vars[vname] = 1
              match var_types.get(vname) {
                Some(prev) =>
                  var_types.set(
                    vname,
                    unify_expr_type_or_err(
                      prev,
                      col_ty,
                      vsp,
                      r_src,
                      "join variable `\{vname}` in \{desc}",
                    ),
                  )
                None => var_types.set(vname, col_ty)
              }
            }
            pat => check_pattern_literal_type(pat, col_ty, r_src, desc)
          }
        }
        match (sch.lattice, atom.lat_val) {
          (Some((vcol, lat_kind)), Some(pat)) => {
            let l_ty = lattice_expr_type(lat_kind)
            let desc = "lattice atom `\{atom.rel}` column `\{vcol}`"
            match pat {
              Var(vname, vsp) => {
                pos_vars[vname] = 1
                match var_types.get(vname) {
                  Some(prev) =>
                    var_types.set(
                      vname,
                      unify_expr_type_or_err(
                        prev,
                        l_ty,
                        vsp,
                        r_src,
                        "variable `\{vname}` in \{desc}",
                      ),
                    )
                  None => var_types.set(vname, l_ty)
                }
              }
              _ => check_pattern_literal_type(pat, l_ty, r_src, desc)
            }
          }
          _ => ()
        }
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

          let group_by : Array[String] = []
          let group_seen : Map[String, Int32] = Map([])
          let inner_types = ExprTypeEnv::new()

          let check_agg_var = fn(
            vname : String,
            vsp : Span,
            col_et : ExprType,
            desc : String,
          ) -> Unit raise DatalogError {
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
                group_by.push(vname)
              }
            }
            inner_types.set(vname, merged)
          }

          for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
            let col_et = Scalar(agg_sch.key_cols[ci].1)
            let desc = "`agg over \{atom.rel}` column `\{agg_sch.key_cols[ci].0}`"
            match atom.keys[ci] {
              Var(vname, vsp) => check_agg_var(vname, vsp, col_et, desc)
              pat => check_pattern_literal_type(pat, col_et, r_src, desc)
            }
          }

          match (agg_sch.lattice, atom.lat_val) {
            (Some((vcol, lat_kind)), Some(pat)) => {
              let l_et = lattice_expr_type(lat_kind)
              let desc = "`agg over \{atom.rel}` lattice column `\{vcol}`"
              match pat {
                Var(vname, vsp) => check_agg_var(vname, vsp, l_et, desc)
                _ => check_pattern_literal_type(pat, l_et, r_src, desc)
              }
            }
            _ => ()
          }

          let res_ty : ColType = match op {
            Count => Int
            CountDistinct => {
              let col_name = col.unwrap()
              let csp = col_span.unwrap()
              match inner_types.get(col_name) {
                None =>
                  raise DatalogError::make(
                    UnboundVariable,
                    "aggregation column `\{col_name}` does not appear in `over \{atom.rel}(...)`",
                    span=csp,
                    source=r_src,
                    hint="bind `\{col_name}` inside `over \{atom.rel}(...)`",
                  )
                Some(_) => Int
              }
            }
            CollectSet => {
              let col_name = col.unwrap()
              let csp = col_span.unwrap()
              match inner_types.get(col_name) {
                None =>
                  raise DatalogError::make(
                    UnboundVariable,
                    "aggregation column `\{col_name}` does not appear in `over \{atom.rel}(...)`",
                    span=csp,
                    source=r_src,
                    hint="bind `\{col_name}` inside `over \{atom.rel}(...)`",
                  )
                Some(_) => Set
              }
            }
            Sum | Min | Max => {
              let col_name = col.unwrap()
              let csp = col_span.unwrap()
              match inner_types.get(col_name) {
                None =>
                  raise DatalogError::make(
                    UnboundVariable,
                    "aggregation column `\{col_name}` does not appear in `over \{atom.rel}(...)`",
                    span=csp,
                    source=r_src,
                    hint="bind `\{col_name}` inside `over \{atom.rel}(...)`",
                  )
                Some(Scalar(Int)) => Int
                Some(Scalar(Float)) => Float
                Some(Scalar(Any)) => Any
                Some(other) =>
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
          rule_aggs.push((b_idx, res_ty, group_by))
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
          for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
            let col_et = Scalar(neg_sch.key_cols[ci].1)
            let desc = "negated atom `not \{atom.rel}` column `\{neg_sch.key_cols[ci].0}`"
            match atom.keys[ci] {
              Var(vname, vsp) =>
                match var_types.get(vname) {
                  Some(vt) =>
                    ignore(unify_expr_type_or_err(col_et, vt, vsp, r_src, desc))
                  None =>
                    raise DatalogError::make(
                      UnboundVariable,
                      "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                      span=vsp,
                      source=r_src,
                      hint="bind `\{vname}` in a positive body atom or use `_`",
                    )
                }
              pat => check_pattern_literal_type(pat, col_et, r_src, desc)
            }
          }
          match (neg_sch.lattice, atom.lat_val) {
            (Some((vcol, lat_kind)), Some(pat)) => {
              let l_et = lattice_expr_type(lat_kind)
              let desc = "negated atom `not \{atom.rel}` column `\{vcol}`"
              match pat {
                Var(vname, vsp) =>
                  match var_types.get(vname) {
                    Some(vt) =>
                      ignore(unify_expr_type_or_err(l_et, vt, vsp, r_src, desc))
                    None =>
                      raise DatalogError::make(
                        UnboundVariable,
                        "variable `\{vname}` in negated atom `not \{atom.rel}` is not positively bound",
                        span=vsp,
                        source=r_src,
                        hint="use `_` to test key absence (`not \{atom.rel}(...; _)`) or bind `\{vname}` positively",
                      )
                  }
                _ => check_pattern_literal_type(pat, l_et, r_src, desc)
              }
            }
            _ => ()
          }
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
    for ci = 0; ci < rule.head.keys.length(); ci = ci + 1 {
      let ke = rule.head.keys[ci]
      let actual = check_expr_type(
        ke,
        var_types,
        env,
        r_src,
        "head `\{rule.head.rel}`",
      )
      ignore(
        unify_expr_type_or_err(
          Scalar(head_sch.key_cols[ci].1),
          actual,
          ke.span(),
          r_src,
          "head `\{rule.head.rel}` column `\{head_sch.key_cols[ci].0}`",
        ),
      )
    }
    match (head_sch.lattice, rule.head.lat_val) {
      (Some((vname, lat_kind)), Some(ve)) =>
        check_lattice_val_expr_type(
          lat_kind,
          ve,
          var_types,
          env,
          r_src,
          "head `\{rule.head.rel}` lattice column `\{vname}`",
        )
      _ => ()
    }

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

    agg_meta.push(rule_aggs)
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
        let to_name = schemas[e.to_rel].name
        if e.is_e006 {
          raise DatalogError::make(
            NonMonotoneLatticeRead,
            "\{reason} (cycle between `\{from_name}` and `\{to_name}`)",
            span=e.span,
            source=e.source,
            hint="move the non-monotone read of `\{from_name}` into a separate relation in a strictly higher stratum",
          )
        } else {
          raise DatalogError::make(
            StratificationCycle,
            "unstratifiable cycle through \{reason}: `\{from_name}` -> `\{to_name}` -> `\{from_name}`",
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

  let raw_edges : Array[(Int32, Int32, Bool)] = []
  for e in dep_edges {
    let fs = rel_stratum[e.from_rel]
    let ts = rel_stratum[e.to_rel]
    if fs != ts {
      raw_edges.push((fs, ts, e.kind is Strict(_)))
    }
  }
  let stratum_edges : Array[Array[(Int32, Bool)]] = Array::makei(n_strata, fn(
    _,
  ) {
    []
  })
  if raw_edges.length() > 0 {
    let idx : Array[Int32] = Array(capacity=raw_edges.length())
    for i = 0; i < raw_edges.length(); i = i + 1 {
      idx.push(i)
    }
    idx.sort_by((a, b) => {
      let ea = raw_edges[a]
      let eb = raw_edges[b]
      let c0 = ea.0.compare(eb.0)
      if c0 != 0 {
        c0
      } else {
        ea.1.compare(eb.1)
      }
    })
    let mut prev_fs = raw_edges[idx[0]].0
    let mut prev_ts = raw_edges[idx[0]].1
    let mut prev_strict = raw_edges[idx[0]].2
    for k = 1; k < idx.length(); k = k + 1 {
      let e = raw_edges[idx[k]]
      if e.0 == prev_fs && e.1 == prev_ts {
        prev_strict = prev_strict || e.2
      } else {
        stratum_edges[prev_fs].push((prev_ts, prev_strict))
        prev_fs = e.0
        prev_ts = e.1
        prev_strict = e.2
      }
    }
    stratum_edges[prev_fs].push((prev_ts, prev_strict))
  }

  {
    schemas,
    name_to_id,
    facts,
    rules,
    rule_sources,
    agg_meta,
    rel_stratum,
    strata_rels: sccs,
    strata_rules,
    strata_recursive,
    stratum_edges,
  }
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
