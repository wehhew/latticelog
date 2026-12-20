///|
fn Engine::eval_ground_fact(
  self : Engine,
  f : FactStmt,
  sch : RelSchema,
) -> Array[ValId]? raise DatalogError {
  let empty_vars : Map[String, Int32] = Map([])
  let empty_regs : FixedArray[ValId] = []
  let klen = sch.key_cols.length()
  let total_cols = match sch.lattice {
    None => klen
    Some(_) => klen + 1
  }
  let row : Array[ValId] = Array(capacity=total_cols)
  for ci = 0; ci < klen; ci = ci + 1 {
    let ce = compile_expr(f.keys[ci], empty_vars, self.vt)
    match eval_compiled_expr(ce, empty_regs, self.vt, self.custom_fns) {
      Skip => return None
      Val(vid) => {
        check_valid_col_type(sch.key_cols[ci].1, vid, sch.name)
        row.push(vid)
      }
    }
  }
  match (sch.lattice, f.lat_val) {
    (Some((_, lk)), Some(ve)) => {
      let ce = compile_expr(ve, empty_vars, self.vt)
      match eval_compiled_expr(ce, empty_regs, self.vt, self.custom_fns) {
        Skip => return None
        Val(vid) => {
          check_valid_lattice_type(lk, vid, sch.name)
          row.push(vid)
        }
      }
    }
    _ => ()
  }
  Some(row)
}

///|
/// Parses, validates, compiles, and atomically loads declarations, rules, and ground facts.
///
/// Any failure during parsing, checking, ground-fact evaluation, or budget pre-flight
/// rolls back `ValTable` cleanly without mutating existing state or setting `aborted`.
pub fn Engine::load_program(
  self : Engine,
  source : StringView,
) -> Unit raise DatalogError {
  self.ensure_not_aborted()
  // Phase 1: Parse + static check (zero state mutation)
  let ast = parse_program(source.to_owned())
  let checked = check_program(
    ast,
    self.schemas,
    self.rules_with_sources,
    self.build_check_env(),
  )
  let old_rel_count = self.schemas.length()
  let old_rule_count = self.rules_with_sources.length()
  let new_rel_count = checked.schemas.length()
  let new_rule_count = checked.rules.length()
  let topology_changed = new_rel_count > old_rel_count ||
    new_rule_count > old_rule_count
  let rules_added = new_rule_count > old_rule_count

  // Phase 2 & 3: Evaluate facts, compile rules, pre-join custom lattices, pre-check budgets.
  // Any error rolls back `vt` via `errdefer` without mutating state or setting `aborted`.
  let load_snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(load_snap)
  let eval_facts : Array[(Int32, Array[ValId])] = []
  let has_rule_head = Array::make(new_rel_count, false)
  for r in checked.rules {
    has_rule_head[checked.name_to_id[r.head.rel]] = true
  }
  for f in checked.facts {
    let rid = checked.name_to_id[f.rel]
    match self.eval_ground_fact(f, checked.schemas[rid]) {
      Some(row) => eval_facts.push((rid, row))
      None => ()
    }
  }
  let new_compiled : CompiledProgram? = if topology_changed {
    Some(compile_program(checked, self.vt))
  } else {
    None
  }

  // Pre-flight exact budget calculation + eager lattice joins (catch errors BEFORE commit)
  let per_rel_added_edb = Array::make(new_rel_count, 0)
  let per_rel_added_edb_rows = Array::make(new_rel_count, 0)
  let per_rel_added_pks = Array::make(new_rel_count, 0)
  let mut pre_proof_needed = 0
  let batch_edb_seen : Array[StagedTable] = Array::makei(new_rel_count, rid => {
    let sch = checked.schemas[rid]
    let w = sch.key_cols.length() + (if sch.lattice is Some(_) { 1 } else { 0 })
    {
      rel_id: rid,
      key_arity: w,
      total_cols: w,
      lat_kind: None,
      data: [],
      row_count: 0,
      proofs: [],
      slots: [],
      mask: -1,
    }
  })
  let batch_pk_seen : Array[StagedTable] = Array::makei(new_rel_count, rid => {
    let sch = checked.schemas[rid]
    let klen = sch.key_cols.length()
    let w = klen + (if sch.lattice is Some(_) { 1 } else { 0 })
    let lk = match sch.lattice {
      Some((_, k)) => Some(k)
      None => None
    }
    {
      rel_id: rid,
      key_arity: klen,
      total_cols: w,
      lat_kind: lk,
      data: [],
      row_count: 0,
      proofs: [],
      slots: [],
      mask: -1,
    }
  })

  for pair in eval_facts {
    let (rid, row) = pair
    let sch = checked.schemas[rid]
    let klen = sch.key_cols.length()
    let row_fixed = FixedArray::makei(row.length(), i => row[i])
    let is_pure_after = !has_rule_head[rid]
    let will_have_edb = sch.lattice is Some(_) || !is_pure_after

    let in_existing_edb = if rid < old_rel_count {
      match self.tables[rid].edb {
        Some(edb) => edb.contains(row)
        None =>
          self.tables[rid].lat_kind is None &&
          self.tables[rid].pk_lookup_vals(row) >= 0
      }
    } else {
      false
    }
    if will_have_edb &&
      !in_existing_edb &&
      batch_edb_seen[rid].find_key(row_fixed) < 0 {
      per_rel_added_edb[rid] += if row.length() > 0 { row.length() } else { 1 }
      per_rel_added_edb_rows[rid] += 1
      batch_edb_seen[rid].insert_new(
        row_fixed,
        -1,
        false,
        self.idx_budget.max_entries,
      )
    }

    let is_pure_rel_after = is_pure_after && sch.lattice is None
    let will_live_insert = if is_pure_rel_after {
      true
    } else if rules_added {
      is_pure_after &&
      !(rid < old_rel_count &&
      self.strata[self.compiled.unwrap().checked.rel_stratum[rid]].needs_recompute)
    } else if rid < old_rel_count {
      let os = self.compiled.unwrap().checked.rel_stratum[rid]
      !self.strata[os].needs_recompute && !self.stratum_has_widen[os]
    } else {
      true
    }
    if will_live_insert {
      let existing_tid = if rid < old_rel_count {
        self.tables[rid].pk_lookup_vals(row)
      } else {
        -1
      }
      let sidx = batch_pk_seen[rid].find_key(row_fixed)
      match sch.lattice {
        None =>
          if existing_tid < 0 && sidx < 0 {
            batch_pk_seen[rid].insert_new(
              row_fixed,
              -1,
              false,
              self.idx_budget.max_entries,
            )
            per_rel_added_pks[rid] += 1
            if self.config.enable_provenance {
              pre_proof_needed += 1
            }
          }
        Some((_, lk)) => {
          let cand = row[klen]
          if sidx >= 0 {
            let prev = batch_pk_seen[rid].get_val(sidx, klen)
            let merged = lattice_join_vid(
              lk,
              prev,
              cand,
              self.vt,
              self.custom_lattices,
            )
            if merged != prev {
              batch_pk_seen[rid].set_val(sidx, klen, merged)
              if self.config.enable_provenance {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
            }
          } else {
            let init_v = if existing_tid >= 0 {
              let old_v = self.tables[rid].cols
                .unsafe_get(klen)
                .get(existing_tid)
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                self.vt,
                self.custom_lattices,
              )
              if merged != old_v && self.config.enable_provenance {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
              merged
            } else {
              per_rel_added_pks[rid] += 1
              if self.config.enable_provenance {
                pre_proof_needed += 1
              }
              cand
            }
            row_fixed.unsafe_set(klen, init_v)
            batch_pk_seen[rid].insert_new(
              row_fixed,
              -1,
              false,
              self.idx_budget.max_entries,
            )
          }
        }
      }
    }
  }

  let mut pre_ext_needed = 0
  let mut pre_idx_needed = 0
  let mut pre_net_facts = 0
  let mut freed_ext = 0
  let mut freed_idx = 0
  let mut freed_facts = 0
  let max_edb_fit = MAX_SLOT_CAP - (MAX_SLOT_CAP >> 2) - 1
  for rid = 0; rid < old_rel_count; rid = rid + 1 {
    let tbl = self.tables[rid]
    if topology_changed {
      for idx in tbl.indexes {
        freed_idx += idx.charged_entries()
      }
    }
    if rules_added && has_rule_head[rid] {
      if tbl.is_pure_edb && tbl.lat_kind is None {
        let ec = if tbl.cols.length() > 0 { tbl.cols.length() } else { 1 }
        pre_ext_needed += tbl.len * ec
        if tbl.cols.length() > 0 &&
          tbl.len + per_rel_added_edb_rows[rid] > max_edb_fit {
          raise DatalogError::resource_limit(
            "max_arena_cells",
            self.vt.max_arena_cells,
          )
        }
      }
      freed_ext += tbl.row_cap * tbl.col_count_for_arena()
      freed_idx += tbl.pk_slots.length()
      freed_facts += tbl.len
    }
    if per_rel_added_edb_rows[rid] > 0 {
      if tbl.edb is Some(edb) {
        edb.check_can_insert(per_rel_added_edb_rows[rid], self.vt)
      }
    }
  }
  for rid = 0; rid < new_rel_count; rid = rid + 1 {
    if rid >= old_rel_count && per_rel_added_edb_rows[rid] > 0 {
      let sch = checked.schemas[rid]
      let w = sch.key_cols.length() +
        (if sch.lattice is Some(_) { 1 } else { 0 })
      if w > 0 && per_rel_added_edb_rows[rid] > max_edb_fit {
        raise DatalogError::resource_limit(
          "max_arena_cells",
          self.vt.max_arena_cells,
        )
      }
    }
    pre_ext_needed += per_rel_added_edb[rid]
    let add_pks = per_rel_added_pks[rid]
    if add_pks > 0 {
      pre_net_facts += add_pks
      let sch = checked.schemas[rid]
      let klen = sch.key_cols.length()
      let lat_k = match sch.lattice {
        Some((_, lk)) => Some(lk)
        None => None
      }
      let keep_old = rid < old_rel_count && !(rules_added && has_rule_head[rid])
      let cur_len = if keep_old { self.tables[rid].len } else { 0 }
      let cur_cap = if keep_old { self.tables[rid].row_cap } else { 0 }
      let cur_pk = if keep_old { self.tables[rid].pk_slots.length() } else { 0 }
      let target_len = cur_len + add_pks
      let target_cap = compute_paged_cap_for(target_len)
      let arena_cols = klen +
        (if lat_k is Some(_) { 1 } else { 0 }) +
        1 +
        (if self.lattice_has_widen(lat_k) { 1 } else { 0 }) +
        (if self.config.enable_provenance { 1 } else { 0 })
      if target_cap > cur_cap {
        pre_ext_needed += (target_cap - cur_cap) * arena_cols
      }
      if klen > 0 {
        let target_pk = needed_pow2_cap(target_len, self.idx_budget)
        if target_pk > cur_pk {
          pre_idx_needed += target_pk - cur_pk
        }
      }
    }
  }
  if pre_ext_needed > freed_ext {
    self.vt.check_ext_budget(pre_ext_needed - freed_ext)
  }
  if pre_idx_needed > freed_idx {
    self.idx_budget.check_delta(pre_idx_needed - freed_idx)
  }
  if self.total_facts - freed_facts + pre_net_facts > self.config.max_facts {
    raise DatalogError::resource_limit("max_facts", self.config.max_facts)
  }
  if self.config.enable_provenance &&
    pre_proof_needed > 0 &&
    !self.proofs.has_room(pre_proof_needed) {
    let skip_rel = Array::make(old_rel_count, false)
    if rules_added {
      for rid = 0; rid < old_rel_count; rid = rid + 1 {
        if has_rule_head[rid] {
          skip_rel[rid] = true
        }
      }
    }
    let surviving = count_surviving_proofs(self.proofs, self.tables, skip_rel)
    let total_after = surviving + pre_proof_needed
    if total_after < surviving || total_after > self.config.max_proof_nodes {
      raise DatalogError::resource_limit(
        "max_proof_nodes",
        self.config.max_proof_nodes,
      )
    }
  }

  // Phase 4: Infallible commit (all validations, joins, and budget checks already passed!)
  if topology_changed {
    let cp = new_compiled.unwrap()
    // Capture per-relation stratum state before re-indexing strata
    let old_rel_init = Array::make(old_rel_count, false)
    let old_rel_recomp = Array::make(old_rel_count, false)
    let old_rel_seen = Array::make(old_rel_count, 0)
    match self.compiled {
      Some(old_cp) =>
        for rid = 0; rid < old_rel_count; rid = rid + 1 {
          let os = old_cp.checked.rel_stratum[rid]
          old_rel_init[rid] = self.strata[os].initialized
          old_rel_recomp[rid] = self.strata[os].needs_recompute
          old_rel_seen[rid] = self.strata[os].last_seen_epoch
        }
      None => ()
    }

    // Release old secondary indexes across existing tables
    for rid = 0; rid < old_rel_count; rid = rid + 1 {
      for idx in self.tables[rid].indexes {
        idx.clear_release(self.idx_budget)
      }
      self.tables[rid].indexes.clear()
    }

    // Promote existing pure-EDB `rel`s and clear all rule-headed tables BEFORE charging EdbStore
    // so refunded `freed_ext`/`freed_idx`/`freed_facts` are realized first (infallible Phase 4).
    if rules_added {
      let promoted_snaps : Array[(Int32, Array[Array[ValId]])] = []
      for rid = 0; rid < old_rel_count; rid = rid + 1 {
        let tbl = self.tables[rid]
        if has_rule_head[rid] && tbl.is_pure_edb && tbl.lat_kind is None {
          let rows : Array[Array[ValId]] = Array(capacity=tbl.len)
          let w = tbl.cols.length()
          for tid = 0; tid < tbl.len; tid = tid + 1 {
            rows.push(Array::makei(w, c => tbl.cols.unsafe_get(c).get(tid)))
          }
          promoted_snaps.push((rid, rows))
        }
      }
      for rid = 0; rid < old_rel_count; rid = rid + 1 {
        if has_rule_head[rid] {
          let tbl = self.tables[rid]
          tbl.is_pure_edb = false
          self.clear_table_release(rid)
        }
      }
      for pair in promoted_snaps {
        let (rid, rows) = pair
        let tbl = self.tables[rid]
        let store = new_edb_store(tbl.cols.length())
        for r in rows {
          ignore(store.insert(r, self.vt))
        }
        tbl.edb = Some(store)
      }
    }

    // Append new Table objects for newly declared schemas
    for rid = old_rel_count; rid < new_rel_count; rid = rid + 1 {
      let sch = checked.schemas[rid]
      let lat_k = match sch.lattice {
        Some((_, lk)) => Some(lk)
        None => None
      }
      let tbl = new_table(
        rid,
        sch.name,
        sch.key_cols.length(),
        lat_k,
        self.lattice_has_widen(lat_k),
        self.config.enable_provenance,
        !has_rule_head[rid],
        key_cols=sch.key_cols,
      )
      self.tables.push(tbl)
    }

    // Attach fresh empty `FlatHashIndex`es from new `IndexRegistry`
    for rid = 0; rid < new_rel_count; rid = rid + 1 {
      for spec in cp.index_reg.per_rel[rid] {
        self.tables[rid].indexes.push(
          new_flat_hash_index(
            spec.cols,
            spec.includes_val_col,
            track_counts=spec.track_counts,
          ),
        )
      }
    }

    // Rebuild StratumState array and `stratum_has_widen`
    let n_strata = checked.strata_rels.length()
    let next_strata = Array::makei(n_strata, s => {
      new_stratum_state(cp.stratum_agg_slots[s])
    })
    let next_has_widen = Array::make(n_strata, false)
    for s = 0; s < n_strata; s = s + 1 {
      if checked.strata_recursive[s] {
        for rid in checked.strata_rels[s] {
          if self.tables[rid].has_widen {
            next_has_widen[s] = true
            break
          }
        }
      }
      if rules_added {
        if checked.strata_rules[s].length() > 0 {
          next_strata[s].needs_recompute = true
          next_strata[s].initialized = false
          next_strata[s].last_seen_epoch = 0
        } else {
          // 0-rule pure-EDB stratum: carry forward any pending retract reseed!
          let rid0 = checked.strata_rels[s][0]
          if rid0 < old_rel_count {
            next_strata[s].needs_recompute = old_rel_recomp[rid0]
            next_strata[s].initialized = old_rel_init[rid0]
            next_strata[s].last_seen_epoch = old_rel_seen[rid0]
          }
        }
      } else {
        // 0 new rules: preserve existing strata states cleanly
        let rid0 = checked.strata_rels[s][0]
        if rid0 < old_rel_count {
          next_strata[s].needs_recompute = old_rel_recomp[rid0]
          next_strata[s].initialized = old_rel_init[rid0]
          next_strata[s].last_seen_epoch = old_rel_seen[rid0]
        }
      }
    }

    self.schemas = checked.schemas
    self.name_to_id = checked.name_to_id
    self.rules_with_sources = Array::makei(checked.rules.length(), i => {
      (checked.rules[i], checked.rule_sources[i])
    })
    self.compiled = Some(cp)
    self.strata = next_strata
    self.stratum_has_widen = next_has_widen
  }

  // Realize reclaimed proof slots from cleared rule-headed tables BEFORE inserting new facts (infallible Phase 4)
  if self.config.enable_provenance &&
    pre_proof_needed > 0 &&
    !self.proofs.has_room(pre_proof_needed) {
    self.compact_proofs(None)
  }

  // Insert evaluated ground facts into `edb` and (when live & not needs_recompute) live `Table`
  if eval_facts.length() > 0 {
    let cp = self.compiled.unwrap()
    let ep = self.next_epoch()
    for pair in eval_facts {
      let (rid, row) = pair
      let tbl = self.tables[rid]
      let s = cp.checked.rel_stratum[rid]
      let mut edb_novel = false
      match tbl.edb {
        Some(edb) => edb_novel = edb.insert(row, self.vt)
        None => ()
      }
      if tbl.edb is None ||
        (!self.strata[s].needs_recompute && !self.stratum_has_widen[s]) {
        match tbl.lat_kind {
          None =>
            if tbl.pk_lookup_vals(row) < 0 {
              let pid = if tbl.has_proofs {
                self.alloc_edb_proof_unchecked(
                  rid,
                  row,
                  tbl.key_arity,
                  false,
                  ep,
                )
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
              edb_novel = true
            }
          Some(lk) => {
            let existing_tid = tbl.pk_lookup_vals(row)
            if existing_tid < 0 {
              let pid = if tbl.has_proofs {
                self.alloc_edb_proof_unchecked(
                  rid,
                  row,
                  tbl.key_arity,
                  true,
                  ep,
                )
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
            } else {
              let klen = tbl.key_arity
              let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
              let cand = row[klen]
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                self.vt,
                self.custom_lattices,
              )
              if merged != old_v {
                let new_pid = if tbl.has_proofs {
                  let old_pid = tbl.proofs.get(existing_tid)
                  let edb_pid = self.alloc_edb_proof_unchecked(
                    rid, row, klen, true, ep,
                  )
                  if merged == cand {
                    self.proofs.dead_hint += 1
                    edb_pid
                  } else {
                    self.proofs.alloc_unchecked(
                      LatticeJoin(
                        rel_id=rid,
                        key=snap_key_slice(row, klen),
                        val=merged,
                        prev_id=old_pid,
                        contrib_id=edb_pid,
                      ),
                    )
                  }
                } else {
                  -1
                }
                tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
              }
            }
          }
        }
      }
      if edb_novel {
        self.propagate_dirty_from_add(s)
      }
    }
  }
}

///|
/// Inserts a single EDB fact tuple into `rel`, returning `true` iff newly added to EDB.
///
/// Atomic on error (validation, `NaN`, or budget exceeded rolls back `ValTable` cleanly).
pub fn Engine::add_fact(
  self : Engine,
  rel : String,
  tuple : ArrayView[Value],
) -> Bool raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let sch = self.schemas[rid]
  let tbl = self.tables[rid]
  let expected_len = tbl.cols.length()
  if tuple.length() != expected_len {
    raise DatalogError::type_mismatch(
      "arity mismatch for `\{rel}`: expected \{expected_len}, got \{tuple.length()}",
    )
  }

  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)
  let row : Array[ValId] = Array(capacity=expected_len)
  for c = 0; c < sch.key_cols.length(); c = c + 1 {
    let vid = self.vt.intern_value(tuple[c])
    check_valid_col_type(sch.key_cols[c].1, vid, rel)
    row.push(vid)
  }
  if sch.lattice is Some((_, lk)) {
    let vid = self.vt.intern_value(tuple[tbl.key_arity])
    check_valid_lattice_type(lk, vid, rel)
    row.push(vid)
  }

  // Duplicate check
  let already_in_edb = match tbl.edb {
    Some(edb) => edb.contains(row)
    None => tbl.pk_lookup_vals(row) >= 0
  }
  if already_in_edb {
    return false
  }

  let cp = self.compiled.unwrap()
  let s = cp.checked.rel_stratum[rid]
  let will_live = tbl.edb is None ||
    (!self.strata[s].needs_recompute && !self.stratum_has_widen[s])

  let mut pre_joined : ValId? = None
  let mut need_new_live_row = false
  if will_live {
    let existing_tid = tbl.pk_lookup_vals(row)
    if existing_tid < 0 {
      need_new_live_row = true
    } else if tbl.lat_kind is Some(lk) {
      let old_v = tbl.cols.unsafe_get(tbl.key_arity).get(existing_tid)
      pre_joined = Some(
        lattice_join_vid(
          lk,
          old_v,
          row[tbl.key_arity],
          self.vt,
          self.custom_lattices,
        ),
      )
    }
  }

  // Atomic budget pre-checks BEFORE any mutation
  let mut need_ext = 0
  if tbl.edb is Some(edb) {
    edb.check_can_insert(1, self.vt)
    need_ext = edb.entry_cells()
  }
  let mut need_idx = 0
  let mut need_proofs = 0
  if need_new_live_row {
    if self.total_facts + 1 > self.config.max_facts {
      raise DatalogError::resource_limit("max_facts", self.config.max_facts)
    }
    if tbl.len >= tbl.row_cap {
      need_ext += next_paged_delta(tbl.row_cap) * tbl.col_count_for_arena()
    }
    if tbl.key_arity > 0 {
      let req_cap = needed_pow2_cap(tbl.len + 1, self.idx_budget)
      if req_cap > tbl.pk_slots.length() {
        need_idx = req_cap - tbl.pk_slots.length()
      }
    }
    if tbl.has_proofs {
      need_proofs = 1
    }
  } else if pre_joined is Some(merged) && tbl.has_proofs {
    let existing_tid = tbl.pk_lookup_vals(row)
    let old_v = tbl.cols.unsafe_get(tbl.key_arity).get(existing_tid)
    if merged != old_v {
      need_proofs = if merged == row[tbl.key_arity] { 1 } else { 2 }
    }
  }
  if need_ext > 0 {
    self.vt.check_ext_budget(need_ext)
  }
  if need_idx > 0 {
    self.idx_budget.check_delta(need_idx)
  }
  if need_proofs > 0 {
    self.ensure_proof_capacity(need_proofs, None)
  }

  // Infallible commit
  if tbl.edb is Some(edb) {
    ignore(edb.insert(row, self.vt))
  }
  if will_live {
    let ep = self.next_epoch()
    if need_new_live_row {
      let pid = if tbl.has_proofs {
        self.alloc_edb_proof_unchecked(
          rid,
          row,
          tbl.key_arity,
          tbl.lat_kind is Some(_),
          ep,
        )
      } else {
        -1
      }
      ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
      self.total_facts += 1
    } else if pre_joined is Some(merged) {
      let existing_tid = tbl.pk_lookup_vals(row)
      let klen = tbl.key_arity
      let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
      if merged != old_v {
        let new_pid = if tbl.has_proofs {
          let old_pid = tbl.proofs.get(existing_tid)
          let edb_pid = self.alloc_edb_proof_unchecked(rid, row, klen, true, ep)
          if merged == row[klen] {
            self.proofs.dead_hint += 1
            edb_pid
          } else {
            self.proofs.alloc_unchecked(
              LatticeJoin(
                rel_id=rid,
                key=snap_key_slice(row, klen),
                val=merged,
                prev_id=old_pid,
                contrib_id=edb_pid,
              ),
            )
          }
        } else {
          -1
        }
        tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
      }
    }
  }
  self.propagate_dirty_from_add(s)
  true
}

///|
/// Single-pass atomic staging accumulator shared by `commit_fact_batch` and `load_json_shred`.
///
/// Deduplicates candidate EDB rows once (skipping rows already present in EDB),
/// tracks exact per-table new primary keys and projected arena-cell deltas in O(1),
/// and executes custom lattice joins and all budget pre-checks BEFORE mutating any table.
priv struct FactBatchStager {
  touched_rids : Array[Int32]
  rid_to_slot : Array[Int32]
  edb_seen : Array[StagedTable]
  pk_seen : Array[StagedTable]
  add_edb_cells : Array[Int32]
  add_edb_rows : Array[Int32]
  add_pks : Array[Int32]
  add_page_ext : Array[Int32]
  novel_rows : Array[(Int32, Array[ValId])]
  mut total_new_pks : Int32
  mut total_ext_est : Int32
  mut added_count : Int32
  mut has_live_lat : Bool
}

///|
fn new_fact_batch_stager(n_rels : Int32) -> FactBatchStager {
  {
    touched_rids: [],
    rid_to_slot: Array::make(n_rels, -1),
    edb_seen: [],
    pk_seen: [],
    add_edb_cells: [],
    add_edb_rows: [],
    add_pks: [],
    add_page_ext: [],
    novel_rows: [],
    total_new_pks: 0,
    total_ext_est: 0,
    added_count: 0,
    has_live_lat: false,
  }
}

///|
fn FactBatchStager::get_slot(
  self : FactBatchStager,
  eng : Engine,
  rid : Int32,
) -> Int32 {
  let existing = self.rid_to_slot[rid]
  if existing >= 0 {
    return existing
  }
  let slot = self.touched_rids.length()
  self.rid_to_slot[rid] = slot
  self.touched_rids.push(rid)
  let tbl = eng.tables[rid]
  let w = tbl.cols.length()
  self.edb_seen.push({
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
  self.pk_seen.push(new_staged_table(tbl))
  self.add_edb_cells.push(0)
  self.add_edb_rows.push(0)
  self.add_pks.push(0)
  self.add_page_ext.push(0)
  slot
}

///|
fn FactBatchStager::stage_row(
  self : FactBatchStager,
  eng : Engine,
  rid : Int32,
  row : Array[ValId],
  online_budget_check : Bool,
) -> Unit raise DatalogError {
  let tbl = eng.tables[rid]
  let in_existing_edb = match tbl.edb {
    Some(edb) => edb.contains(row)
    None => tbl.pk_lookup_vals(row) >= 0
  }
  if in_existing_edb {
    return
  }
  let slot = self.get_slot(eng, rid)
  if self.edb_seen[slot].find_key_vals(row) >= 0 {
    return
  }
  self.edb_seen[slot].insert_new_vals(row, eng.idx_budget.max_entries)
  self.added_count += 1
  if tbl.edb is Some(edb) {
    let ec = edb.entry_cells()
    self.add_edb_cells[slot] += ec
    self.add_edb_rows[slot] += 1
    self.total_ext_est += ec
  }
  let cp = eng.compiled.unwrap()
  let s = cp.checked.rel_stratum[rid]
  let will_live = tbl.edb is None ||
    (!eng.strata[s].needs_recompute && !eng.stratum_has_widen[s])
  if will_live {
    if tbl.lat_kind is Some(_) {
      self.has_live_lat = true
    }
    let is_new_pk = if tbl.edb is None {
      true
    } else {
      tbl.pk_lookup_vals(row) < 0 && self.pk_seen[slot].find_key_vals(row) < 0
    }
    if is_new_pk {
      if tbl.edb is Some(_) {
        self.pk_seen[slot].insert_new_vals(row, eng.idx_budget.max_entries)
      }
      self.add_pks[slot] += 1
      self.total_new_pks += 1
      let col_cnt = tbl.col_count_for_arena()
      if col_cnt > 0 {
        let target_cap = compute_paged_cap_for(tbl.len + self.add_pks[slot])
        let new_page_ext = if target_cap > tbl.row_cap {
          (target_cap - tbl.row_cap) * col_cnt
        } else {
          0
        }
        let old_page_ext = self.add_page_ext[slot]
        if new_page_ext != old_page_ext {
          self.add_page_ext[slot] = new_page_ext
          self.total_ext_est += new_page_ext - old_page_ext
        }
      }
    }
  }
  if online_budget_check {
    if eng.total_facts + self.total_new_pks > eng.config.max_facts {
      raise DatalogError::resource_limit("max_facts", eng.config.max_facts)
    }
    if self.total_ext_est > 0 {
      eng.vt.check_ext_budget(self.total_ext_est)
    }
  }
  self.novel_rows.push((rid, row))
}

///|
fn FactBatchStager::commit(
  self : FactBatchStager,
  eng : Engine,
) -> Int32 raise DatalogError {
  if self.added_count == 0 {
    return 0
  }
  let cp = eng.compiled.unwrap()
  let mut pre_proof_needed = 0

  if self.has_live_lat {
    let lat_join_seen : Array[StagedTable?] = Array::makei(
      self.touched_rids.length(),
      slot => {
        let tbl = eng.tables[self.touched_rids[slot]]
        if tbl.lat_kind is Some(_) {
          Some(new_staged_table(tbl))
        } else {
          None
        }
      },
    )
    for pair in self.novel_rows {
      let (rid, row) = pair
      let tbl = eng.tables[rid]
      if tbl.lat_kind is Some(lk) {
        let s = cp.checked.rel_stratum[rid]
        let will_live = tbl.edb is None ||
          (!eng.strata[s].needs_recompute && !eng.stratum_has_widen[s])
        if will_live {
          let slot = self.rid_to_slot[rid]
          let lseen = lat_join_seen[slot].unwrap()
          let klen = tbl.key_arity
          let cand = row[klen]
          let sidx = lseen.find_key_vals(row)
          if sidx >= 0 {
            let prev = lseen.get_val(sidx, klen)
            let merged = lattice_join_vid(
              lk,
              prev,
              cand,
              eng.vt,
              eng.custom_lattices,
            )
            if merged != prev {
              lseen.set_val(sidx, klen, merged)
              if tbl.has_proofs {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
            }
          } else {
            let existing_tid = tbl.pk_lookup_vals(row)
            let init_v = if existing_tid >= 0 {
              let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                eng.vt,
                eng.custom_lattices,
              )
              if merged != old_v && tbl.has_proofs {
                pre_proof_needed += if merged == cand { 1 } else { 2 }
              }
              merged
            } else {
              if tbl.has_proofs {
                pre_proof_needed += 1
              }
              cand
            }
            lseen.insert_new_vals(row, eng.idx_budget.max_entries)
            lseen.set_val(lseen.row_count - 1, klen, init_v)
          }
        }
      }
    }
  }

  // Atomic budget pre-checks BEFORE any table mutation
  let mut pre_ext = 0
  let mut pre_idx = 0
  let mut pre_facts = 0
  for slot = 0; slot < self.touched_rids.length(); slot = slot + 1 {
    let rid = self.touched_rids[slot]
    let tbl = eng.tables[rid]
    if self.add_edb_rows[slot] > 0 {
      if tbl.edb is Some(edb) {
        edb.check_can_insert(self.add_edb_rows[slot], eng.vt)
      }
      pre_ext += self.add_edb_cells[slot]
    }
    let ap = self.add_pks[slot]
    if ap > 0 {
      pre_facts += ap
      if tbl.lat_kind is None && tbl.has_proofs {
        pre_proof_needed += ap
      }
      pre_ext += self.add_page_ext[slot]
      if tbl.key_arity > 0 {
        let target_pk = needed_pow2_cap(tbl.len + ap, eng.idx_budget)
        if target_pk > tbl.pk_slots.length() {
          pre_idx += target_pk - tbl.pk_slots.length()
        }
      }
    }
  }
  if eng.total_facts + pre_facts > eng.config.max_facts {
    raise DatalogError::resource_limit("max_facts", eng.config.max_facts)
  }
  if pre_ext > 0 {
    eng.vt.check_ext_budget(pre_ext)
  }
  if pre_idx > 0 {
    eng.idx_budget.check_delta(pre_idx)
  }
  if pre_proof_needed > 0 {
    eng.ensure_proof_capacity(pre_proof_needed, None)
  }

  // Infallible commit over already-deduplicated novel EDB rows
  let ep = eng.next_epoch()
  let dirty_strata = Array::make(eng.strata.length(), false)
  for pair in self.novel_rows {
    let (rid, row) = pair
    let tbl = eng.tables[rid]
    let s = cp.checked.rel_stratum[rid]
    let mut edb_novel = false
    match tbl.edb {
      Some(edb) => edb_novel = edb.insert(row, eng.vt)
      None => ()
    }
    if tbl.edb is None ||
      (!eng.strata[s].needs_recompute && !eng.stratum_has_widen[s]) {
      match tbl.lat_kind {
        None =>
          if tbl.pk_lookup_vals(row) < 0 {
            let pid = if tbl.has_proofs {
              eng.alloc_edb_proof_unchecked(rid, row, tbl.key_arity, false, ep)
            } else {
              -1
            }
            ignore(tbl.insert_new_row(row, ep, pid, eng.vt, eng.idx_budget))
            eng.total_facts += 1
            edb_novel = true
          }
        Some(lk) => {
          let existing_tid = tbl.pk_lookup_vals(row)
          let klen = tbl.key_arity
          if existing_tid < 0 {
            let pid = if tbl.has_proofs {
              eng.alloc_edb_proof_unchecked(rid, row, klen, true, ep)
            } else {
              -1
            }
            ignore(tbl.insert_new_row(row, ep, pid, eng.vt, eng.idx_budget))
            eng.total_facts += 1
          } else {
            let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
            let cand = row[klen]
            let merged = lattice_join_vid(
              lk,
              old_v,
              cand,
              eng.vt,
              eng.custom_lattices,
            )
            if merged != old_v {
              let new_pid = if tbl.has_proofs {
                let old_pid = tbl.proofs.get(existing_tid)
                let edb_pid = eng.alloc_edb_proof_unchecked(
                  rid, row, klen, true, ep,
                )
                if merged == cand {
                  eng.proofs.dead_hint += 1
                  edb_pid
                } else {
                  eng.proofs.alloc_unchecked(
                    LatticeJoin(
                      rel_id=rid,
                      key=snap_key_slice(row, klen),
                      val=merged,
                      prev_id=old_pid,
                      contrib_id=edb_pid,
                    ),
                  )
                }
              } else {
                -1
              }
              tbl.overwrite_lat_val(existing_tid, merged, ep, 0, new_pid)
            }
          }
        }
      }
    }
    if edb_novel {
      dirty_strata[s] = true
    }
  }
  for s = 0; s < dirty_strata.length(); s = s + 1 {
    if dirty_strata[s] {
      eng.propagate_dirty_from_add(s)
    }
  }
  self.added_count
}

///|
/// Atomically commits a pre-interned multi-relation EDB batch (used by JSON loaders).
///
/// Pre-checks all budgets (`max_facts`, `max_arena_cells`, `max_index_entries`,
/// `max_proof_nodes`, `EdbStore` `MAX_SLOT_CAP`) and executes custom lattice joins
/// BEFORE mutating any table, returning the count of newly added EDB rows.
fn Engine::commit_fact_batch(
  self : Engine,
  batch : Array[(Int32, Array[ValId])],
) -> Int32 raise DatalogError {
  if batch.length() == 0 {
    return 0
  }
  let stager = new_fact_batch_stager(self.tables.length())
  for pair in batch {
    stager.stage_row(self, pair.0, pair.1, false)
  }
  stager.commit(self)
}

///|
/// Retracts an exact EDB fact tuple from `rel`, returning `true` iff it existed in EDB.
///
/// Allowed even when `engine.is_aborted()` is `true` (so bad facts can be removed before
/// calling `clear_derived()`). Never interns new values into `ValTable`.
pub fn Engine::retract(
  self : Engine,
  rel : String,
  tuple : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  if tuple.length() != tbl.cols.length() {
    raise DatalogError::type_mismatch(
      "arity mismatch for `\{rel}`: expected \{tbl.cols.length()}, got \{tuple.length()}",
    )
  }
  let ids = match self.lookup_values_readonly(tuple) {
    Some(xs) => xs
    None => return false
  }
  let s = self.compiled.unwrap().checked.rel_stratum[rid]
  match tbl.edb {
    Some(edb) => {
      let removed = edb.remove_exact(ids, self.vt)
      if removed {
        self.mark_recompute_closure(s)
      }
      removed
    }
    None => {
      let tid = tbl.pk_lookup_vals(ids)
      if tid < 0 {
        return false
      }
      tbl.remove_tid(tid, self.vt, self.idx_budget)
      self.total_facts -= 1
      if tbl.has_proofs {
        self.proofs.dead_hint += 1
      }
      self.mark_recompute_closure(s)
      true
    }
  }
}

///|
/// Retracts all EDB facts in `rel` matching primary `key`, returning `true` iff >= 1 removed.
///
/// Allowed even when `engine.is_aborted()` is `true`. Never interns new values into `ValTable`.
pub fn Engine::retract_key(
  self : Engine,
  rel : String,
  key : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = self.resolve_rel_id(rel)
  let tbl = self.tables[rid]
  if key.length() != tbl.key_arity {
    raise DatalogError::type_mismatch(
      "key arity mismatch for `\{rel}`: expected \{tbl.key_arity}, got \{key.length()}",
    )
  }
  let ids = match self.lookup_values_readonly(key) {
    Some(xs) => xs
    None => return false
  }
  let s = self.compiled.unwrap().checked.rel_stratum[rid]
  match tbl.edb {
    Some(edb) => {
      let removed = edb.remove_key(ids, tbl.key_arity, self.vt)
      if removed {
        self.mark_recompute_closure(s)
      }
      removed
    }
    None => {
      let tid = tbl.pk_lookup_vals(ids)
      if tid < 0 {
        return false
      }
      tbl.remove_tid(tid, self.vt, self.idx_budget)
      self.total_facts -= 1
      if tbl.has_proofs {
        self.proofs.dead_hint += 1
      }
      self.mark_recompute_closure(s)
      true
    }
  }
}
