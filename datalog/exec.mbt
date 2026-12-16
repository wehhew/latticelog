///|
/// Single leaf emission seam (`Cut 5`) for all rule derivations into round-barrier `StagedTable`.
fn Engine::emit_head(
  self : Engine,
  head_rel_id : Int32,
  key_exprs : FixedArray[CompiledExpr],
  lat_expr : CompiledExpr?,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let klen = key_exprs.length()
  let rule = ctx.rule
  let sch_name = self.tables[head_rel_id].name
  for c = 0; c < klen; c = c + 1 {
    match
      eval_compiled_expr(
        key_exprs.unsafe_get(c),
        regs,
        self.vt,
        self.custom_fns,
      ) {
      Skip => return
      Val(vid) => {
        check_valid_col_type(rule.head_key_types.unsafe_get(c), vid, sch_name)
        ctx.row_buf.unsafe_set(c, vid)
      }
    }
  }
  match (lat_expr, rule.head_lat_kind) {
    (Some(le), Some(lk)) =>
      match eval_compiled_expr(le, regs, self.vt, self.custom_fns) {
        Skip => return
        Val(vid) => {
          check_valid_lattice_type(lk, vid, sch_name)
          ctx.row_buf.unsafe_set(klen, vid)
        }
      }
    _ => ()
  }
  self.stage_merge(head_rel_id, regs, ctx)
}

///|
fn Engine::stage_merge(
  self : Engine,
  head_rel_id : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let tbl = self.tables[head_rel_id]
  let staged = ctx.staged_by_rel[head_rel_id].unwrap()
  let row = ctx.row_buf
  let existing_tid = tbl.pk_lookup_vals(row)
  match tbl.lat_kind {
    None => {
      if existing_tid >= 0 {
        return
      }
      if staged.find_key(row) >= 0 {
        return
      }
      if self.total_facts + ctx.staged_novel + 1 > self.config.max_facts {
        raise DatalogError::resource_limit("max_facts", self.config.max_facts)
      }
      staged.check_can_insert(self.idx_budget.max_entries)
      let pid = if ctx.enable_provenance {
        let need = ctx.rule.neg_specs.length() + 1
        self.ensure_proof_capacity(need, Some(ctx.staged_list))
        self.alloc_rule_derivation_unchecked(head_rel_id, row, regs, ctx)
      } else {
        -1
      }
      ctx.staged_novel += 1
      staged.insert_new(
        row,
        pid,
        ctx.enable_provenance,
        self.idx_budget.max_entries,
      )
    }
    Some(lk) => {
      let klen = tbl.key_arity
      let cand = row.unsafe_get(klen)
      if existing_tid >= 0 {
        let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
        if lattice_leq_vid(lk, cand, old_v, self.vt, self.custom_lattices) {
          return
        }
      }
      let sidx = staged.find_key(row)
      if sidx >= 0 {
        let prev = staged.rows[sidx].unsafe_get(klen)
        let merged = lattice_join_vid(
          lk,
          prev,
          cand,
          self.vt,
          self.custom_lattices,
        )
        if merged == prev {
          return
        }
        if ctx.enable_provenance {
          let need = ctx.rule.neg_specs.length() +
            1 +
            (if merged == cand { 0 } else { 1 })
          self.ensure_proof_capacity(need, Some(ctx.staged_list))
          let prev_pid = staged.proofs[sidx]
          let deriv_pid = self.alloc_rule_derivation_unchecked(
            head_rel_id, row, regs, ctx,
          )
          if merged == cand {
            self.proofs.dead_hint += 1
            staged.proofs[sidx] = deriv_pid
          } else {
            let join_pid = self.proofs.alloc_unchecked(
              LatticeJoin(
                rel_id=head_rel_id,
                key=snap_key_fixed(row, klen),
                val=merged,
                prev_id=prev_pid,
                contrib_id=deriv_pid,
              ),
            )
            staged.proofs[sidx] = join_pid
          }
        }
        staged.rows[sidx].unsafe_set(klen, merged)
      } else {
        if existing_tid < 0 {
          if self.total_facts + ctx.staged_novel + 1 > self.config.max_facts {
            raise DatalogError::resource_limit(
              "max_facts",
              self.config.max_facts,
            )
          }
        }
        staged.check_can_insert(self.idx_budget.max_entries)
        let deriv_pid = if ctx.enable_provenance {
          let need = ctx.rule.neg_specs.length() + 1
          self.ensure_proof_capacity(need, Some(ctx.staged_list))
          self.alloc_rule_derivation_unchecked(head_rel_id, row, regs, ctx)
        } else {
          -1
        }
        if existing_tid < 0 {
          ctx.staged_novel += 1
        }
        staged.insert_new(
          row,
          deriv_pid,
          ctx.enable_provenance,
          self.idx_budget.max_entries,
        )
      }
    }
  }
}

///|
/// Linear `PlanOp` executor (`Cut 4`): uses a flat `while` loop for non-branching
/// steps and recurses ONLY across looping joins (`ScanFull` / `ProbeIndex`).
fn Engine::exec_ops(
  self : Engine,
  ops : FixedArray[PlanOp],
  start_idx : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let mut idx = start_idx
  while idx < ops.length() {
    match ops.unsafe_get(idx) {
      ScanFull(rel_id~, pos_idx~, role~, eq_checks~, intra_eq~, binds~) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        if win.use_delta_tids {
          if tbl.delta_epoch != win.hi_incl {
            return
          }
          for tid in tbl.delta_tids {
            if check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              bind_row_cols(tbl, tid, regs, binds)
              self.exec_ops(ops, idx + 1, regs, ctx)
            }
          }
        } else {
          for tid = 0; tid < tbl.len; tid = tid + 1 {
            if win.matches(tbl.epochs.get(tid)) &&
              check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              bind_row_cols(tbl, tid, regs, binds)
              self.exec_ops(ops, idx + 1, regs, ctx)
            }
          }
        }
        return
      }
      ProbePk(
        rel_id~,
        pos_idx~,
        role~,
        key_regs~,
        eq_checks~,
        intra_eq~,
        binds~,
      ) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        let tid = tbl.pk_lookup_regs(regs, key_regs)
        if tid < 0 ||
          !win.matches(tbl.epochs.get(tid)) ||
          !check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
          return
        }
        ctx.matched_tids.unsafe_set(pos_idx, tid)
        bind_row_cols(tbl, tid, regs, binds)
        idx += 1
      }
      ProbeIndex(
        rel_id~,
        pos_idx~,
        role~,
        idx_id~,
        probe_regs~,
        eq_checks~,
        intra_eq~,
        binds~,
      ) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        let fidx = tbl.indexes[idx_id]
        fidx.ensure_ready(tbl, self.idx_budget)
        let mut tid = fidx.probe_head(regs, probe_regs)
        while tid != -1 {
          if win.matches(tbl.epochs.get(tid)) &&
            check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
            ctx.matched_tids.unsafe_set(pos_idx, tid)
            bind_row_cols(tbl, tid, regs, binds)
            self.exec_ops(ops, idx + 1, regs, ctx)
          }
          tid = fidx.next_tid.get(tid)
        }
        return
      }
      NegCheck(rel_id~, mode~, eq_checks~) => {
        let tbl = self.tables[rel_id]
        let empty_intra : FixedArray[(Int32, Int32)] = []
        let mut matched = false
        match mode {
          NegPk(key_regs) => {
            let tid = tbl.pk_lookup_regs(regs, key_regs)
            if tid >= 0 &&
              check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
              matched = true
            }
          }
          NegIndex(idx_id, probe_regs) => {
            let fidx = tbl.indexes[idx_id]
            fidx.ensure_ready(tbl, self.idx_budget)
            let mut tid = fidx.probe_head(regs, probe_regs)
            while tid != -1 {
              if check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
                matched = true
                break
              }
              tid = fidx.next_tid.get(tid)
            }
          }
          NegScan =>
            for tid = 0; tid < tbl.len; tid = tid + 1 {
              if check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
                matched = true
                break
              }
            }
        }
        if matched {
          return
        }
        idx += 1
      }
      Filter(expr) =>
        match eval_compiled_expr(expr, regs, self.vt, self.custom_fns) {
          Val(v) if v == val_true => idx += 1
          Val(v) if v == val_false => return
          Skip => return
          _ => raise DatalogError::type_mismatch("filter expects Bool")
        }
      EvalLet(dst_reg~, expr~) =>
        match eval_compiled_expr(expr, regs, self.vt, self.custom_fns) {
          Skip => return
          Val(v) => {
            regs.unsafe_set(dst_reg, v)
            idx += 1
          }
        }
      CheckLetEq(dst_reg~, expr~) =>
        match eval_compiled_expr(expr, regs, self.vt, self.custom_fns) {
          Skip => return
          Val(v) =>
            if regs.unsafe_get(dst_reg) != v {
              return
            } else {
              idx += 1
            }
        }
      Agg(
        cache_slot~,
        agg_idx~,
        dst_reg~,
        rel_id~,
        op~,
        col_idx~,
        static_ty~,
        agg_col_outer_reg~,
        group_cols~,
        group_regs~,
        eq_checks~,
        intra_eq~,
      ) => {
        let (outcome, cnt) = eval_agg_step(
          ctx.agg_caches[cache_slot],
          self.tables[rel_id],
          op,
          col_idx,
          static_ty,
          agg_col_outer_reg,
          group_cols,
          group_regs,
          eq_checks,
          intra_eq,
          regs,
          self.vt,
          self.idx_budget.max_entries,
        )
        ctx.agg_counts.unsafe_set(agg_idx, cnt)
        match outcome {
          Skip => return
          Val(v) => {
            regs.unsafe_set(dst_reg, v)
            idx += 1
          }
        }
      }
      EmitHead(head_rel_id~, key_exprs~, lat_expr~) => {
        self.emit_head(head_rel_id, key_exprs, lat_expr, regs, ctx)
        return
      }
    }
  }
}

///|
fn Engine::branch_is_active(
  self : Engine,
  br : CompiledBranch,
  windows : BranchWindows,
) -> Bool {
  for i = 0; i < br.atom_checks.length(); i = i + 1 {
    let (rid, role) = br.atom_checks.unsafe_get(i)
    let win = windows.for_role(role)
    if win.is_empty() {
      return false
    }
    let tbl = self.tables[rid]
    if tbl.len == 0 {
      return false
    }
    if win.use_delta_tids {
      if tbl.delta_epoch != win.hi_incl || tbl.delta_tids.length() == 0 {
        return false
      }
    } else if tbl.max_epoch <= win.lo_excl {
      return false
    }
  }
  true
}

///|
fn Engine::clear_and_reseed_stratum(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
) -> Unit raise DatalogError {
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    if tbl.is_pure_edb && tbl.lat_kind is None {
      continue
    }
    self.clear_table_release(rid)
  }
  let mut seeded_any = false
  let mut ep = 0
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    if tbl.is_pure_edb && tbl.lat_kind is None {
      continue
    }
    if tbl.edb is Some(edb) && edb.entries.length() > 0 {
      if !seeded_any {
        ep = self.next_epoch()
        seeded_any = true
      }
      for row in edb.entries {
        match tbl.lat_kind {
          None =>
            if tbl.pk_lookup_vals(row) < 0 {
              if self.total_facts + 1 > self.config.max_facts {
                raise DatalogError::resource_limit(
                  "max_facts",
                  self.config.max_facts,
                )
              }
              let pid = if tbl.has_proofs {
                self.ensure_proof_capacity(1, None)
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
            }
          Some(lk) => {
            let klen = tbl.key_arity
            let existing_tid = tbl.pk_lookup_vals(row)
            if existing_tid < 0 {
              if self.total_facts + 1 > self.config.max_facts {
                raise DatalogError::resource_limit(
                  "max_facts",
                  self.config.max_facts,
                )
              }
              let pid = if tbl.has_proofs {
                self.ensure_proof_capacity(1, None)
                self.alloc_edb_proof_unchecked(rid, row, klen, true, ep)
              } else {
                -1
              }
              ignore(tbl.insert_new_row(row, ep, pid, self.vt, self.idx_budget))
              self.total_facts += 1
            } else {
              let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
              let cand = row.unsafe_get(klen)
              let merged = lattice_join_vid(
                lk,
                old_v,
                cand,
                self.vt,
                self.custom_lattices,
              )
              if merged != old_v {
                let new_pid = if tbl.has_proofs {
                  let need = if merged == cand { 1 } else { 2 }
                  self.ensure_proof_capacity(need, None)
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
                        key=snap_key_fixed(row, klen),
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
    }
  }
  self.strata[s].needs_recompute = false
  self.strata[s].initialized = false
  self.strata[s].last_seen_epoch = 0
}

///|
fn Engine::commit_staged_round(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
  is_rec : Bool,
  staged_list : Array[StagedTable],
) -> (Bool, Int32) raise DatalogError {
  // Always clear stale `delta_tids` on EVERY table in stratum `s` first
  for rid in cp.checked.strata_rels[s] {
    self.tables[rid].delta_tids.clear()
    self.tables[rid].delta_epoch = -1
  }
  let mut has_any_staged = false
  for st in staged_list {
    if st.rows.length() > 0 {
      has_any_staged = true
      break
    }
  }
  if !has_any_staged {
    return (false, -1)
  }
  let round_ep = self.next_epoch()
  let mut changed = false
  for st in staged_list {
    if st.rows.length() == 0 {
      continue
    }
    let tbl = self.tables[st.rel_id]
    match st.lat_kind {
      None =>
        for ri = 0; ri < st.rows.length(); ri = ri + 1 {
          let row = st.rows[ri]
          if tbl.pk_lookup_vals(row) < 0 {
            let pid = if tbl.has_proofs {
              let p = st.proofs[ri]
              st.proofs[ri] = -1
              p
            } else {
              -1
            }
            let tid = tbl.insert_new_row(
              row,
              round_ep,
              pid,
              self.vt,
              self.idx_budget,
            )
            self.total_facts += 1
            tbl.delta_tids.push(tid)
            tbl.delta_epoch = round_ep
            changed = true
          } else if tbl.has_proofs {
            st.proofs[ri] = -1
            self.proofs.dead_hint += 1
          }
        }
      Some(lk) => {
        let klen = tbl.key_arity
        for ri = 0; ri < st.rows.length(); ri = ri + 1 {
          let row = st.rows[ri]
          let cand = row.unsafe_get(klen)
          let existing_tid = tbl.pk_lookup_vals(row)
          if existing_tid < 0 {
            let pid = if tbl.has_proofs {
              let p = st.proofs[ri]
              st.proofs[ri] = -1
              p
            } else {
              -1
            }
            let tid = tbl.insert_new_row(
              row,
              round_ep,
              pid,
              self.vt,
              self.idx_budget,
            )
            self.total_facts += 1
            tbl.delta_tids.push(tid)
            tbl.delta_epoch = round_ep
            changed = true
          } else {
            let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
            let joined = lattice_join_vid(
              lk,
              old_v,
              cand,
              self.vt,
              self.custom_lattices,
            )
            if joined != old_v {
              let next_up = if tbl.has_widen {
                let old_up = tbl.upgrades.get(existing_tid)
                if old_up <= self.config.widen_delay {
                  old_up + 1
                } else {
                  old_up
                }
              } else {
                0
              }
              let final_v = if is_rec &&
                tbl.has_widen &&
                next_up > self.config.widen_delay {
                let w = lattice_widen_vid(
                  lk,
                  old_v,
                  joined,
                  self.vt,
                  self.custom_lattices,
                )
                self.last_widening += 1
                w
              } else {
                joined
              }
              let new_pid = if tbl.has_proofs {
                let was_widened = final_v != joined
                let need = if was_widened || joined != cand { 1 } else { 0 }
                self.ensure_proof_capacity(need, Some(staged_list))
                let old_pid = tbl.proofs.get(existing_tid)
                let cand_pid = st.proofs[ri]
                st.proofs[ri] = -1
                if was_widened {
                  self.proofs.alloc_unchecked(
                    Widened(
                      rel_id=tbl.id,
                      key=snap_key_fixed(row, klen),
                      prev_id=old_pid,
                      trigger_id=cand_pid,
                      prev_val=old_v,
                      trigger_val=cand,
                      joined_val=joined,
                      widened_val=final_v,
                      upgrades_count=next_up,
                      threshold_k=self.config.widen_delay,
                    ),
                  )
                } else if joined == cand {
                  self.proofs.dead_hint += 1
                  cand_pid
                } else {
                  self.proofs.alloc_unchecked(
                    LatticeJoin(
                      rel_id=tbl.id,
                      key=snap_key_fixed(row, klen),
                      val=joined,
                      prev_id=old_pid,
                      contrib_id=cand_pid,
                    ),
                  )
                }
              } else {
                -1
              }
              tbl.overwrite_lat_val(
                existing_tid, final_v, round_ep, next_up, new_pid,
              )
              tbl.delta_tids.push(existing_tid)
              tbl.delta_epoch = round_ep
              changed = true
            } else if tbl.has_proofs {
              st.proofs[ri] = -1
              self.proofs.dead_hint += 1
            }
          }
        }
      }
    }
    st.clear()
  }
  if self.config.enable_provenance &&
    self.proofs.len() >= self.proofs.next_gc_at &&
    self.proofs.dead_hint > self.proofs.len() / 2 {
    self.compact_proofs(None)
  }
  (changed, round_ep)
}

///|
fn Engine::run_stratum(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
) -> Bool raise DatalogError {
  // Re-seed BEFORE the 0-rule skip so 0-rule pure-EDB `lat` retracts re-seed properly!
  let mut did_recompute = false
  if self.strata[s].needs_recompute {
    self.clear_and_reseed_stratum(cp, s)
    did_recompute = true
  }
  let rule_ids = cp.checked.strata_rules[s]
  if rule_ids.length() == 0 {
    self.strata[s].initialized = true
    self.strata[s].last_seen_epoch = self.global_epoch
    return did_recompute
  }

  // Unified Round 1 window: `(0, seen]` / `(seen, frozen_limit]` / `(0, frozen_limit]`
  let seen = self.strata[s].last_seen_epoch
  let frozen_limit = self.global_epoch
  let r1_windows : BranchWindows = {
    old_win: { lo_excl: 0, hi_incl: seen, use_delta_tids: false, },
    delta_win: { lo_excl: seen, hi_incl: frozen_limit, use_delta_tids: false, },
    total_win: { lo_excl: 0, hi_incl: frozen_limit, use_delta_tids: false, },
  }

  // O(1) incremental skip: if already initialized and NO rule branch can fire, skip stratum!
  if self.strata[s].initialized {
    let mut any_active = false
    for r_idx in rule_ids {
      let rule = cp.rules[r_idx]
      if rule.pos_count == 0 {
        continue
      }
      for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
        if self.branch_is_active(rule.branches.unsafe_get(bi), r1_windows) {
          any_active = true
          break
        }
      }
      if any_active {
        break
      }
    }
    if !any_active {
      self.strata[s].last_seen_epoch = self.global_epoch
      return did_recompute
    }
  }

  self.last_strata_evaluated += 1
  let is_rec = cp.checked.strata_recursive[s]
  let n_rels = self.tables.length()
  let staged_by_rel : Array[StagedTable?] = Array::make(n_rels, None)
  let staged_list : Array[StagedTable] = []
  for rid in cp.checked.strata_rels[s] {
    let st = new_staged_table(self.tables[rid])
    staged_by_rel[rid] = Some(st)
    staged_list.push(st)
  }
  let agg_caches = self.strata[s].agg_caches

  // Pre-allocate reusable per-rule register frames (`var_count + const_vals.length()`)
  let rule_frames : Array[FixedArray[ValId]] = Array::makei(rule_ids.length(), i => {
    let r = cp.rules[rule_ids[i]]
    let f = FixedArray::make(r.var_count + r.const_vals.length(), val_bottom)
    for ci = 0; ci < r.const_vals.length(); ci = ci + 1 {
      f.unsafe_set(r.var_count + ci, r.const_vals.unsafe_get(ci))
    }
    f
  })

  let mut round_no = 1
  let mut prev_delta_ep = -1
  while true {
    self.last_iterations += 1
    if self.last_iterations > self.config.max_iterations {
      raise DatalogError::resource_limit(
        "max_iterations",
        self.config.max_iterations,
      )
    }

    let windows : BranchWindows = if round_no == 1 {
      r1_windows
    } else {
      {
        old_win: {
          lo_excl: 0,
          hi_incl: prev_delta_ep - 1,
          use_delta_tids: false,
        },
        delta_win: {
          lo_excl: prev_delta_ep - 1,
          hi_incl: prev_delta_ep,
          use_delta_tids: true,
        },
        total_win: {
          lo_excl: 0,
          hi_incl: prev_delta_ep,
          use_delta_tids: false,
        },
      }
    }

    let mut staged_novel_round = 0
    for ri = 0; ri < rule_ids.length(); ri = ri + 1 {
      let rule = cp.rules[rule_ids[ri]]
      let regs = rule_frames[ri]
      let head_width = self.tables[rule.head_rel_id].cols.length()
      let ctx : EvalCtx = {
        windows,
        rule,
        agg_caches,
        staged_by_rel,
        staged_list,
        matched_tids: FixedArray::make(rule.pos_count, -1),
        agg_counts: FixedArray::make(rule.agg_count, 0),
        row_buf: FixedArray::make(head_width, val_bottom),
        enable_provenance: self.config.enable_provenance,
        staged_novel: staged_novel_round,
      }
      if rule.pos_count == 0 {
        if round_no == 1 && !self.strata[s].initialized {
          self.exec_ops(rule.branches.unsafe_get(0).ops, 0, regs, ctx)
        }
      } else {
        for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
          let br = rule.branches.unsafe_get(bi)
          if round_no > 1 && !br.drive_in_stratum {
            continue
          }
          if !self.branch_is_active(br, windows) {
            continue
          }
          self.exec_ops(br.ops, 0, regs, ctx)
        }
      }
      staged_novel_round = ctx.staged_novel
    }

    let (changed, committed_ep) = self.commit_staged_round(
      cp, s, is_rec, staged_list,
    )
    if !changed || !is_rec {
      break
    }
    prev_delta_ep = committed_ep
    round_no += 1
  }

  // End-of-stratum cleanup: clear LazyGroupCaches & reset per-key upgrades
  for c in agg_caches {
    c.clear()
  }
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    tbl.delta_tids.clear()
    tbl.delta_epoch = -1
    if tbl.has_widen {
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        tbl.upgrades.set(tid, 0)
      }
    }
  }
  self.strata[s].initialized = true
  self.strata[s].last_seen_epoch = self.global_epoch
  did_recompute
}

///|
/// Evaluates all strata to fixpoint using semi-naive epoch-windowed execution.
///
/// Sets the transaction lock (`aborted = true`) before mutating derived state and clears
/// it only on normal completion; on any runtime error call `clear_derived()` or `reset()`.
pub fn Engine::run(self : Engine) -> RunStats raise DatalogError {
  self.ensure_not_aborted()
  self.last_iterations = 0
  self.last_widening = 0
  self.last_strata_evaluated = 0
  match self.compiled {
    None => return self.stats()
    Some(cp) => {
      self.pre_run_snap = self.vt.snapshot()
      self.aborted = true
      let mut any_recomputed = false
      for s = 0; s < cp.checked.strata_rels.length(); s = s + 1 {
        if self.run_stratum(cp, s) {
          any_recomputed = true
        }
      }
      if self.config.enable_provenance &&
        self.proofs.dead_hint > 0 &&
        (
          any_recomputed ||
          self.proofs.len() <= 4096 ||
          (
            self.proofs.len() >= self.proofs.next_gc_at &&
            self.proofs.dead_hint > self.proofs.len() / 2
          )
        ) {
        self.compact_proofs(None)
      }
      self.aborted = false
      self.stats()
    }
  }
}
