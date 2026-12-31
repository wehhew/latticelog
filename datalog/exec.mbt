// 【文件说明】执行内核：按分层跑不动点循环，解释执行 `PlanOp` 指令流。
// - 所有推导结果都经由唯一出口 `emit_head` 写入轮次屏障暂存表（StagedTable），
//   本轮结束后统一提交，保证同一轮内读到的数据不被本轮写入干扰。
// - 只在循环扫描类指令处递归，Wasm32 调用栈深度被限制在正原子个数以内。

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
    let ke = key_exprs.unsafe_get(c)
    let vid = match ke {
      Reg(r) => regs.unsafe_get(r)
      Const(v) => v
      _ => eval_compiled_expr(ke, regs, self.vt, self.custom_fns)
    }
    if vid == val_skip {
      return
    }
    check_valid_col_type(rule.head_key_types.unsafe_get(c), vid, sch_name)
    ctx.row_buf.unsafe_set(c, vid)
  }
  if lat_expr is Some(le) {
    if rule.head_lat_kind is Some(lk) {
      let vid = match le {
        Reg(r) => regs.unsafe_get(r)
        Const(v) => v
        _ => eval_compiled_expr(le, regs, self.vt, self.custom_fns)
      }
      if vid == val_skip {
        return
      }
      check_valid_lattice_type(lk, vid, sch_name)
      ctx.row_buf.unsafe_set(klen, vid)
    }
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
      if ctx.isolated_rhs {
        if existing_tid < 0 {
          return
        }
      } else if existing_tid >= 0 {
        let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
        if lattice_leq_vid(lk, cand, old_v, self.vt, self.custom_lattices) {
          return
        }
      }
      let sidx = staged.find_key(row)
      if sidx >= 0 {
        let prev = staged.get_val(sidx, klen)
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
          let prev_pid = staged.proofs[sidx]
          if !(merged == cand &&
            self.try_overwrite_staged_derivation(
              prev_pid, head_rel_id, cand, ctx,
            )) {
            let need = ctx.rule.neg_specs.length() +
              1 +
              (if merged == cand { 0 } else { 1 })
            self.ensure_proof_capacity(need, Some(ctx.staged_list))
            let prev_pid2 = staged.proofs[sidx]
            let deriv_pid = self.alloc_rule_derivation_unchecked(
              head_rel_id, row, regs, ctx,
            )
            staged.proofs[sidx] = self.alloc_join_proof_unchecked(
              head_rel_id, row, klen, merged, cand, prev_pid2, deriv_pid,
            )
          }
        }
        staged.set_val(sidx, klen, merged)
      } else {
        if !ctx.isolated_rhs && existing_tid < 0 {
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
        if !ctx.isolated_rhs && existing_tid < 0 {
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
fn Engine::exec_intersect_dir(
  self : Engine,
  outer : IntersectSide,
  inner : IntersectSide,
  outer_head : Int32,
  ops : FixedArray[PlanOp],
  next_idx : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let tbl_out = self.tables[outer.rel_id]
  let tbl_in = self.tables[inner.rel_id]
  let win_out = ctx.windows.for_role(outer.role)
  let win_in = ctx.windows.for_role(inner.role)
  let fidx_out = tbl_out.indexes[outer.idx_id]
  let jb = self.join_budget
  let eff_limit = jb.eff_limit
  let mut s = jb.steps
  let mut tid_out = outer_head
  while tid_out != -1 {
    s += 1L
    if s > eff_limit {
      jb.steps = s
      jb.fail()
    }
    if win_out.matches(tbl_out.epochs.get(tid_out)) &&
      check_row_predicates(
        tbl_out,
        tid_out,
        regs,
        outer.eq_outer,
        outer.intra_outer,
      ) {
      ctx.matched_tids.unsafe_set(outer.pos_idx, tid_out)
      bind_row_cols(tbl_out, tid_out, regs, outer.binds_outer)
      let tid_in = tbl_in.pk_lookup_regs(regs, inner.key_regs_inner)
      if tid_in >= 0 &&
        win_in.matches(tbl_in.epochs.get(tid_in)) &&
        check_row_predicates(
          tbl_in,
          tid_in,
          regs,
          inner.eq_inner,
          inner.intra_inner,
        ) {
        jb.steps = s
        ctx.matched_tids.unsafe_set(inner.pos_idx, tid_in)
        bind_row_cols(tbl_in, tid_in, regs, inner.binds_inner)
        self.exec_ops(ops, next_idx, regs, ctx)
        s = jb.steps
      }
    }
    tid_out = fidx_out.next_tid.get(tid_out)
  }
  jb.steps = s
}

///|
fn Engine::exec_intersect_ordered(
  self : Engine,
  first : IntersectSide,
  second : IntersectSide,
  tbl_first : Table,
  tbl_second : Table,
  fidx_first : FlatHashIndex,
  fidx_second : FlatHashIndex,
  first_ready : Bool,
  ops : FixedArray[PlanOp],
  next_idx : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  if !first_ready {
    fidx_first.ensure_ready(tbl_first, self.idx_budget)
  }
  let (head_first, len_first) = fidx_first.probe_bucket(regs, first.probe_regs)
  if len_first == 0 {
    return
  }
  if !fidx_second.is_fresh_for(tbl_second) {
    if len_first <= 8 || len_first.to_int64() * 64L < tbl_second.len.to_int64() {
      self.exec_intersect_dir(
        first, second, head_first, ops, next_idx, regs, ctx,
      )
      return
    }
    fidx_second.ensure_ready(tbl_second, self.idx_budget)
  }
  let (head_second, len_second) = fidx_second.probe_bucket(
    regs,
    second.probe_regs,
  )
  if len_second == 0 {
    return
  }
  if len_first <= len_second {
    self.exec_intersect_dir(first, second, head_first, ops, next_idx, regs, ctx)
  } else {
    self.exec_intersect_dir(
      second, first, head_second, ops, next_idx, regs, ctx,
    )
  }
}

///|
fn Engine::exec_scan_page_fast1(
  self : Engine,
  tbl : Table,
  col0 : PagedU32,
  br0 : Int32,
  pos_idx : Int32,
  lo_excl : Int32,
  hi_incl : Int32,
  page : Int32,
  ops : FixedArray[PlanOp],
  next_idx : Int32,
  regs : FixedArray[ValId],
  ctx : EvalCtx,
) -> Unit raise DatalogError {
  let page_start = page * PAGE_SIZE
  let rem = tbl.len - page_start
  let page_len = if rem < PAGE_SIZE { rem } else { PAGE_SIZE }
  let ep_pg = tbl.epochs.pages.unsafe_get(page)
  let c0_pg = col0.pages.unsafe_get(page)
  let track_prov = ctx.enable_provenance
  let jb = self.join_budget
  let eff_limit = jb.eff_limit
  let mut s = jb.steps
  for off = 0; off < page_len; off = off + 1 {
    s += 1L
    if s > eff_limit {
      jb.steps = s
      jb.fail()
    }
    let ep = ep_pg.unsafe_get(off)
    if ep > lo_excl && ep <= hi_incl {
      jb.steps = s
      if track_prov {
        ctx.matched_tids.unsafe_set(pos_idx, page_start + off)
      }
      regs.unsafe_set(br0, c0_pg.unsafe_get(off))
      self.exec_ops(ops, next_idx, regs, ctx)
      s = jb.steps
    }
  }
  jb.steps = s
}

///|
/// Linear `PlanOp` executor (`Cut 4`): uses a flat `while` loop for non-branching
/// steps and recurses ONLY across looping joins (`ScanFull` / `ProbeIndex` / `ProbeIntersectMin`).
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
      ScanFull(
        rel_id~,
        pos_idx~,
        role~,
        eq_checks~,
        intra_eq~,
        binds~,
        zone_preds~,
      ) => {
        let tbl = self.tables[rel_id]
        let win = ctx.windows.for_role(role)
        let jb = self.join_budget
        let eff_limit = jb.eff_limit
        if win.use_delta_tids {
          if tbl.delta_epoch != win.hi_incl {
            return
          }
          let mut s = jb.steps
          if eq_checks.length() == 0 &&
            intra_eq.length() == 0 &&
            binds.length() == 4 {
            let c0 = binds.unsafe_get(0)
            let r0 = binds.unsafe_get(1)
            let c1 = binds.unsafe_get(2)
            let r1 = binds.unsafe_get(3)
            let col0 = tbl.cols.unsafe_get(c0)
            let col1 = tbl.cols.unsafe_get(c1)
            for tid in tbl.delta_tids {
              s += 1L
              if s > eff_limit {
                jb.steps = s
                jb.fail()
              }
              jb.steps = s
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              regs.unsafe_set(r0, col0.get(tid))
              regs.unsafe_set(r1, col1.get(tid))
              self.exec_ops(ops, idx + 1, regs, ctx)
              s = jb.steps
            }
          } else {
            for tid in tbl.delta_tids {
              s += 1L
              if s > eff_limit {
                jb.steps = s
                jb.fail()
              }
              if check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
                jb.steps = s
                ctx.matched_tids.unsafe_set(pos_idx, tid)
                bind_row_cols(tbl, tid, regs, binds)
                self.exec_ops(ops, idx + 1, regs, ctx)
                s = jb.steps
              }
            }
          }
          jb.steps = s
        } else if zone_preds.length() == 0 {
          if eq_checks.length() == 0 &&
            intra_eq.length() == 0 &&
            binds.length() == 2 {
            let bc0 = binds.unsafe_get(0)
            let br0 = binds.unsafe_get(1)
            let col0 = tbl.cols.unsafe_get(bc0)
            let n_pages = (tbl.len + PAGE_SIZE - 1) >> PAGE_SHIFT
            for page = 0; page < n_pages; page = page + 1 {
              self.exec_scan_page_fast1(
                tbl,
                col0,
                br0,
                pos_idx,
                win.lo_excl,
                win.hi_incl,
                page,
                ops,
                idx + 1,
                regs,
                ctx,
              )
            }
          } else {
            let mut s = jb.steps
            for tid = 0; tid < tbl.len; tid = tid + 1 {
              s += 1L
              if s > eff_limit {
                jb.steps = s
                jb.fail()
              }
              if win.matches(tbl.epochs.get(tid)) &&
                check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
                jb.steps = s
                ctx.matched_tids.unsafe_set(pos_idx, tid)
                bind_row_cols(tbl, tid, regs, binds)
                self.exec_ops(ops, idx + 1, regs, ctx)
                s = jb.steps
              }
            }
            jb.steps = s
          }
        } else {
          let fast1 = eq_checks.length() == 0 &&
            intra_eq.length() == 0 &&
            binds.length() == 2
          let mut page = 0
          let mut page_start = 0
          while page_start < tbl.len {
            let page_end_raw = page_start + PAGE_SIZE
            let page_end = if page_end_raw < tbl.len {
              page_end_raw
            } else {
              tbl.len
            }
            if !tbl.zone_page_excluded(page, zone_preds, regs, self.vt) {
              if fast1 {
                let bc0 = binds.unsafe_get(0)
                let br0 = binds.unsafe_get(1)
                self.exec_scan_page_fast1(
                  tbl,
                  tbl.cols.unsafe_get(bc0),
                  br0,
                  pos_idx,
                  win.lo_excl,
                  win.hi_incl,
                  page,
                  ops,
                  idx + 1,
                  regs,
                  ctx,
                )
              } else {
                let mut s = jb.steps
                for tid = page_start; tid < page_end; tid = tid + 1 {
                  s += 1L
                  if s > eff_limit {
                    jb.steps = s
                    jb.fail()
                  }
                  if win.matches(tbl.epochs.get(tid)) &&
                    check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
                    jb.steps = s
                    ctx.matched_tids.unsafe_set(pos_idx, tid)
                    bind_row_cols(tbl, tid, regs, binds)
                    self.exec_ops(ops, idx + 1, regs, ctx)
                    s = jb.steps
                  }
                }
                jb.steps = s
              }
            } else {
              // Charge 1 step per ZoneMap-excluded page to prevent O(outer * pages) CPU DoS bypass.
              let s = jb.steps + 1L
              jb.steps = s
              if s > eff_limit {
                jb.fail()
              }
            }
            page = page + 1
            page_start = page_end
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
        let jb = self.join_budget
        let s = jb.steps + 1L
        jb.steps = s
        if s > jb.eff_limit {
          jb.fail()
        }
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
        if tbl.len == 0 {
          return
        }
        let win = ctx.windows.for_role(role)
        let fidx = tbl.indexes[idx_id]
        if !fidx.is_fresh_for(tbl) {
          fidx.ensure_ready(tbl, self.idx_budget)
        }
        let jb = self.join_budget
        let eff_limit = jb.eff_limit
        let lo_excl = win.lo_excl
        let hi_incl = win.hi_incl
        if idx + 1 < ops.length() {
          match ops.unsafe_get(idx + 1) {
            DedupCut(
              slot~,
              live_regs~,
              precheck_rel_id~,
              precheck_idx_id~,
              precheck_regs~,
            ) => {
              let dset = ctx.dedup_sets[ctx.dedup_base + slot]
              let next_i = idx + 2
              if precheck_rel_id >= 0 {
                let ptbl = self.tables[precheck_rel_id]
                if ptbl.len == 0 {
                  return
                }
                let pfidx = ptbl.indexes[precheck_idx_id]
                let mut pc_ready = pfidx.is_fresh_for(ptbl)
                let pc_single = precheck_regs.length() == 1
                let pc_r0 = if pc_single {
                  precheck_regs.unsafe_get(0)
                } else {
                  0
                }
                if eq_checks.length() == 2 &&
                  intra_eq.length() == 0 &&
                  binds.length() == 2 {
                  let ec0 = eq_checks.unsafe_get(0)
                  let er0 = eq_checks.unsafe_get(1)
                  let eq_col = tbl.cols.unsafe_get(ec0)
                  let eq_val = regs.unsafe_get(er0)
                  let bc0 = binds.unsafe_get(0)
                  let br0 = binds.unsafe_get(1)
                  let bind_col = tbl.cols.unsafe_get(bc0)
                  if pc_single &&
                    pc_r0 == br0 &&
                    probe_regs.length() == 1 &&
                    probe_regs.unsafe_get(0) == er0 {
                    // Check direct-mapped semi-join cache BEFORE probing `fidx` (avoids L3 bucket miss!)
                    let track_prov = ctx.enable_provenance
                    let eq_hash = finalize_hash(mix_u32(HASH_SEED, eq_val.0))
                    let pc_slot = (eq_hash & 1023U).reinterpret_as_int()
                    let mut s = jb.steps
                    if dset.pc_gens.length() > 0 &&
                      dset.pc_gens.unsafe_get(pc_slot) == dset.gen &&
                      dset.pc_keys.unsafe_get(pc_slot) == eq_val {
                      let st = dset.pc_starts.unsafe_get(pc_slot)
                      let en = st + dset.pc_lens.unsafe_get(pc_slot)
                      for k = st; k < en; k = k + 1 {
                        s += 1L
                        if s > eff_limit {
                          jb.steps = s
                          jb.fail()
                        }
                        regs.unsafe_set(br0, dset.pc_vals.unsafe_get(k))
                        if !dset.seen_or_insert(regs, live_regs) {
                          jb.steps = s
                          if track_prov {
                            ctx.matched_tids.unsafe_set(
                              pos_idx,
                              dset.pc_tids.unsafe_get(k),
                            )
                          }
                          self.exec_ops(ops, next_i, regs, ctx)
                          s = jb.steps
                        }
                      }
                    } else {
                      let mut tid = fidx.buckets.unsafe_get(
                        (eq_hash & fidx.bucket_mask.reinterpret_as_uint()).reinterpret_as_int(),
                      )
                      let mut caching = dset.pc_vals.length() < 16_384
                      if caching {
                        dset.ensure_pc_tables()
                      }
                      let pc_start = dset.pc_vals.length()
                      let pcol = ptbl.cols.unsafe_get(pfidx.cols.unsafe_get(0))
                      while tid != -1 {
                        s += 1L
                        if s > eff_limit {
                          jb.steps = s
                          jb.fail()
                        }
                        let ep = tbl.epochs.get(tid)
                        if ep > lo_excl &&
                          ep <= hi_incl &&
                          eq_col.get(tid) == eq_val {
                          let bv = bind_col.get(tid)
                          if !pc_ready {
                            pfidx.ensure_ready(ptbl, self.idx_budget)
                            pc_ready = true
                          }
                          let mut ph = pfidx.probe_head_1(bv)
                          let mut found = false
                          while ph != -1 {
                            s += 1L
                            if s > eff_limit {
                              jb.steps = s
                              jb.fail()
                            }
                            if pcol.get(ph) == bv {
                              found = true
                              break
                            }
                            ph = pfidx.next_tid.get(ph)
                          }
                          if found {
                            if caching {
                              if dset.pc_vals.length() < 16_384 {
                                dset.pc_vals.push(bv)
                                if track_prov {
                                  dset.pc_tids.push(tid)
                                }
                              } else {
                                caching = false
                              }
                            }
                            regs.unsafe_set(br0, bv)
                            if !dset.seen_or_insert(regs, live_regs) {
                              jb.steps = s
                              if track_prov {
                                ctx.matched_tids.unsafe_set(pos_idx, tid)
                              }
                              self.exec_ops(ops, next_i, regs, ctx)
                              s = jb.steps
                            }
                          }
                        }
                        tid = fidx.next_tid.get(tid)
                      }
                      if caching {
                        dset.pc_gens.unsafe_set(pc_slot, dset.gen)
                        dset.pc_keys.unsafe_set(pc_slot, eq_val)
                        dset.pc_starts.unsafe_set(pc_slot, pc_start)
                        dset.pc_lens.unsafe_set(
                          pc_slot,
                          dset.pc_vals.length() - pc_start,
                        )
                      } else {
                        while dset.pc_vals.length() > pc_start {
                          ignore(dset.pc_vals.pop())
                        }
                        if track_prov {
                          while dset.pc_tids.length() > pc_start {
                            ignore(dset.pc_tids.pop())
                          }
                        }
                      }
                    }
                    jb.steps = s
                  } else {
                    let mut s = jb.steps
                    let mut tid = fidx.probe_head(regs, probe_regs)
                    while tid != -1 {
                      s += 1L
                      if s > eff_limit {
                        jb.steps = s
                        jb.fail()
                      }
                      let ep = tbl.epochs.get(tid)
                      if ep > lo_excl &&
                        ep <= hi_incl &&
                        eq_col.get(tid) == eq_val {
                        ctx.matched_tids.unsafe_set(pos_idx, tid)
                        regs.unsafe_set(br0, bind_col.get(tid))
                        if !pc_ready {
                          pfidx.ensure_ready(ptbl, self.idx_budget)
                          pc_ready = true
                        }
                        let ph = if pc_single {
                          pfidx.probe_head_1(regs.unsafe_get(pc_r0))
                        } else {
                          pfidx.probe_head(regs, precheck_regs)
                        }
                        if ph != -1 && !dset.seen_or_insert(regs, live_regs) {
                          jb.steps = s
                          self.exec_ops(ops, next_i, regs, ctx)
                          s = jb.steps
                        }
                      }
                      tid = fidx.next_tid.get(tid)
                    }
                    jb.steps = s
                  }
                } else {
                  let mut s = jb.steps
                  let mut tid = fidx.probe_head(regs, probe_regs)
                  while tid != -1 {
                    s += 1L
                    if s > eff_limit {
                      jb.steps = s
                      jb.fail()
                    }
                    let ep = tbl.epochs.get(tid)
                    if ep > lo_excl &&
                      ep <= hi_incl &&
                      check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
                      ctx.matched_tids.unsafe_set(pos_idx, tid)
                      bind_row_cols(tbl, tid, regs, binds)
                      if !pc_ready {
                        pfidx.ensure_ready(ptbl, self.idx_budget)
                        pc_ready = true
                      }
                      let ph = if pc_single {
                        pfidx.probe_head_1(regs.unsafe_get(pc_r0))
                      } else {
                        pfidx.probe_head(regs, precheck_regs)
                      }
                      if ph != -1 && !dset.seen_or_insert(regs, live_regs) {
                        jb.steps = s
                        self.exec_ops(ops, next_i, regs, ctx)
                        s = jb.steps
                      }
                    }
                    tid = fidx.next_tid.get(tid)
                  }
                  jb.steps = s
                }
              } else if eq_checks.length() == 2 &&
                intra_eq.length() == 0 &&
                binds.length() == 2 {
                let mut s = jb.steps
                let mut tid = fidx.probe_head(regs, probe_regs)
                let ec0 = eq_checks.unsafe_get(0)
                let er0 = eq_checks.unsafe_get(1)
                let eq_col = tbl.cols.unsafe_get(ec0)
                let eq_val = regs.unsafe_get(er0)
                let bc0 = binds.unsafe_get(0)
                let br0 = binds.unsafe_get(1)
                let bind_col = tbl.cols.unsafe_get(bc0)
                while tid != -1 {
                  s += 1L
                  if s > eff_limit {
                    jb.steps = s
                    jb.fail()
                  }
                  let ep = tbl.epochs.get(tid)
                  if ep > lo_excl && ep <= hi_incl && eq_col.get(tid) == eq_val {
                    ctx.matched_tids.unsafe_set(pos_idx, tid)
                    regs.unsafe_set(br0, bind_col.get(tid))
                    if !dset.seen_or_insert(regs, live_regs) {
                      jb.steps = s
                      self.exec_ops(ops, next_i, regs, ctx)
                      s = jb.steps
                    }
                  }
                  tid = fidx.next_tid.get(tid)
                }
                jb.steps = s
              } else {
                let mut s = jb.steps
                let mut tid = fidx.probe_head(regs, probe_regs)
                while tid != -1 {
                  s += 1L
                  if s > eff_limit {
                    jb.steps = s
                    jb.fail()
                  }
                  let ep = tbl.epochs.get(tid)
                  if ep > lo_excl &&
                    ep <= hi_incl &&
                    check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
                    ctx.matched_tids.unsafe_set(pos_idx, tid)
                    bind_row_cols(tbl, tid, regs, binds)
                    if !dset.seen_or_insert(regs, live_regs) {
                      jb.steps = s
                      self.exec_ops(ops, next_i, regs, ctx)
                      s = jb.steps
                    }
                  }
                  tid = fidx.next_tid.get(tid)
                }
                jb.steps = s
              }
              return
            }
            _ => ()
          }
        }
        let mut tid = fidx.probe_head(regs, probe_regs)
        if tid == -1 {
          return
        }
        let mut s = jb.steps
        if eq_checks.length() == 2 &&
          intra_eq.length() == 0 &&
          binds.length() == 2 {
          let ec0 = eq_checks.unsafe_get(0)
          let er0 = eq_checks.unsafe_get(1)
          let eq_col = tbl.cols.unsafe_get(ec0)
          let eq_val = regs.unsafe_get(er0)
          let bc0 = binds.unsafe_get(0)
          let br0 = binds.unsafe_get(1)
          let bind_col = tbl.cols.unsafe_get(bc0)
          while tid != -1 {
            s += 1L
            if s > eff_limit {
              jb.steps = s
              jb.fail()
            }
            let ep = tbl.epochs.get(tid)
            if ep > lo_excl && ep <= hi_incl && eq_col.get(tid) == eq_val {
              jb.steps = s
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              regs.unsafe_set(br0, bind_col.get(tid))
              self.exec_ops(ops, idx + 1, regs, ctx)
              s = jb.steps
            }
            tid = fidx.next_tid.get(tid)
          }
        } else {
          while tid != -1 {
            s += 1L
            if s > eff_limit {
              jb.steps = s
              jb.fail()
            }
            let ep = tbl.epochs.get(tid)
            if ep > lo_excl &&
              ep <= hi_incl &&
              check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
              jb.steps = s
              ctx.matched_tids.unsafe_set(pos_idx, tid)
              bind_row_cols(tbl, tid, regs, binds)
              self.exec_ops(ops, idx + 1, regs, ctx)
              s = jb.steps
            }
            tid = fidx.next_tid.get(tid)
          }
        }
        jb.steps = s
        return
      }
      ProbeIntersectMin(side_a~, side_b~) => {
        let tbl_a = self.tables[side_a.rel_id]
        let tbl_b = self.tables[side_b.rel_id]
        if tbl_a.len == 0 || tbl_b.len == 0 {
          return
        }
        let fidx_a = tbl_a.indexes[side_a.idx_id]
        let fidx_b = tbl_b.indexes[side_b.idx_id]
        let a_ready = fidx_a.is_fresh_for(tbl_a)
        let b_ready = fidx_b.is_fresh_for(tbl_b)
        let first_a = if a_ready && !b_ready {
          true
        } else if b_ready && !a_ready {
          false
        } else {
          tbl_a.len <= tbl_b.len
        }
        if first_a {
          self.exec_intersect_ordered(
            side_a,
            side_b,
            tbl_a,
            tbl_b,
            fidx_a,
            fidx_b,
            a_ready,
            ops,
            idx + 1,
            regs,
            ctx,
          )
        } else {
          self.exec_intersect_ordered(
            side_b,
            side_a,
            tbl_b,
            tbl_a,
            fidx_b,
            fidx_a,
            b_ready,
            ops,
            idx + 1,
            regs,
            ctx,
          )
        }
        return
      }
      DedupCut(
        slot~,
        live_regs~,
        precheck_rel_id~,
        precheck_idx_id~,
        precheck_regs~,
      ) => {
        if precheck_rel_id >= 0 {
          let ptbl = self.tables[precheck_rel_id]
          if ptbl.len == 0 {
            return
          }
          let pfidx = ptbl.indexes[precheck_idx_id]
          if !pfidx.is_fresh_for(ptbl) {
            pfidx.ensure_ready(ptbl, self.idx_budget)
          }
          if pfidx.probe_head(regs, precheck_regs) == -1 {
            return
          }
        }
        if ctx.dedup_sets[ctx.dedup_base + slot].seen_or_insert(regs, live_regs) {
          return
        }
        idx += 1
      }
      NegCheck(rel_id~, mode~, eq_checks~) => {
        let tbl = self.tables[rel_id]
        let empty_intra : FixedArray[Int32] = []
        let mut matched = false
        let jb = self.join_budget
        let eff_limit = jb.eff_limit
        match mode {
          NegPk(key_regs) => {
            let s = jb.steps + 1L
            jb.steps = s
            if s > eff_limit {
              jb.fail()
            }
            let tid = tbl.pk_lookup_regs(regs, key_regs)
            if tid >= 0 &&
              check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
              matched = true
            }
          }
          NegIndex(idx_id, probe_regs) =>
            if tbl.len > 0 {
              let fidx = tbl.indexes[idx_id]
              if !fidx.is_fresh_for(tbl) {
                fidx.ensure_ready(tbl, self.idx_budget)
              }
              let mut s = jb.steps
              let mut tid = fidx.probe_head(regs, probe_regs)
              while tid != -1 {
                s += 1L
                if s > eff_limit {
                  jb.steps = s
                  jb.fail()
                }
                if check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
                  matched = true
                  break
                }
                tid = fidx.next_tid.get(tid)
              }
              jb.steps = s
            }
          NegScan => {
            let mut s = jb.steps
            for tid = 0; tid < tbl.len; tid = tid + 1 {
              s += 1L
              if s > eff_limit {
                jb.steps = s
                jb.fail()
              }
              if check_row_predicates(tbl, tid, regs, eq_checks, empty_intra) {
                matched = true
                break
              }
            }
            jb.steps = s
          }
        }
        if matched {
          return
        }
        idx += 1
      }
      Filter(expr) => {
        if expr is Binary(op, Reg(r0), Reg(r1)) {
          let lv = regs.unsafe_get(r0)
          let rv = regs.unsafe_get(r1)
          if (lv.0 | rv.0) < 0x2000_0000U {
            let a = (lv.0 << 3).reinterpret_as_int()
            let b = (rv.0 << 3).reinterpret_as_int()
            let res = match op {
              Lt => if a < b { 1 } else { 0 }
              Le => if a <= b { 1 } else { 0 }
              Gt => if a > b { 1 } else { 0 }
              Ge => if a >= b { 1 } else { 0 }
              Eq => if a == b { 1 } else { 0 }
              Ne => if a != b { 1 } else { 0 }
              _ => -1
            }
            if res == 1 {
              idx += 1
              continue
            } else if res == 0 {
              return
            }
          }
        }
        let v = eval_compiled_expr(expr, regs, self.vt, self.custom_fns)
        if v == val_true {
          idx += 1
        } else if v == val_false || v == val_skip {
          return
        } else {
          raise DatalogError::type_mismatch("filter expects Bool")
        }
      }
      EvalLet(dst_reg~, expr~) => {
        let v = eval_compiled_expr(expr, regs, self.vt, self.custom_fns)
        if v == val_skip {
          return
        }
        regs.unsafe_set(dst_reg, v)
        idx += 1
      }
      CheckLetEq(dst_reg~, expr~) => {
        let v = eval_compiled_expr(expr, regs, self.vt, self.custom_fns)
        if v == val_skip || regs.unsafe_get(dst_reg) != v {
          return
        }
        idx += 1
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
        let v = eval_agg_step(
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
          ctx.agg_counts,
          agg_idx,
          self.join_budget,
        )
        if v == val_skip {
          return
        }
        regs.unsafe_set(dst_reg, v)
        idx += 1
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
  for i = 0; i < br.atom_checks.length(); i = i + 2 {
    let rid = br.atom_checks.unsafe_get(i)
    let win = windows.for_role_tag(br.atom_checks.unsafe_get(i + 1))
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
  let mut cleared_rows = 0
  for rid in cp.checked.strata_rels[s] {
    let tbl = self.tables[rid]
    if tbl.is_pure_edb && tbl.lat_kind is None {
      continue
    }
    cleared_rows = sat_add_i32(cleared_rows, self.clear_table_release(rid))
  }
  if self.config.enable_provenance {
    self.proofs.bump_dead_hint(self.strata[s].proof_alloc_bound - cleared_rows)
  }
  self.strata[s].proof_alloc_bound = 0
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
        ignore(self.insert_or_join_live_edb_row(rid, s, row, ep))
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
) -> (Bool, Int32, Int32) raise DatalogError {
  // Always clear stale `delta_tids` on EVERY table in stratum `s` first
  for rid in cp.checked.strata_rels[s] {
    self.tables[rid].delta_tids.clear()
    self.tables[rid].delta_epoch = -1
  }
  let mut has_any_staged = false
  for st in staged_list {
    if st.row_count > 0 {
      has_any_staged = true
      break
    }
  }
  if !has_any_staged {
    return (false, -1, 0)
  }
  let round_ep = self.next_epoch()
  let mut changed = false
  let mut round_widened = 0
  for st in staged_list {
    if st.row_count == 0 {
      continue
    }
    let tbl = self.tables[st.rel_id]
    match st.lat_kind {
      None => {
        // Every staged `rel` row is already deduplicated and verified absent from `tbl` in `stage_merge`.
        tbl.reserve_pk_for(tbl.len + st.row_count, self.idx_budget)
        for ri = 0; ri < st.row_count; ri = ri + 1 {
          let row = st.row_view(ri)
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
        }
      }
      Some(lk) => {
        let klen = tbl.key_arity
        for ri = 0; ri < st.row_count; ri = ri + 1 {
          let row = st.row_view(ri)
          let cand = st.get_val(ri, klen)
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
                lattice_widen_vid(
                  lk,
                  old_v,
                  joined,
                  self.vt,
                  self.custom_lattices,
                  self.config.widen_thresholds,
                )
              } else {
                joined
              }
              let was_widened = final_v != joined
              if was_widened {
                self.last_widening += 1
                round_widened += 1
              }
              let new_pid = if tbl.has_proofs {
                let need = if was_widened || joined != cand { 1 } else { 0 }
                self.ensure_proof_capacity(need, Some(staged_list))
                let old_pid = tbl.proofs.get(existing_tid)
                let cand_pid = st.proofs[ri]
                st.proofs[ri] = -1
                if was_widened {
                  self.proofs.alloc_unchecked(
                    Widened(
                      rel_id=tbl.id,
                      key=snap_key_slice(row, klen),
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
                } else {
                  self.alloc_join_proof_unchecked(
                    tbl.id,
                    row,
                    klen,
                    joined,
                    cand,
                    old_pid,
                    cand_pid,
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
              self.mark_staged_dead_proof(st, ri)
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
  (changed, round_ep, round_widened)
}

///|
fn Engine::setup_eval_ctx(
  self : Engine,
  windows : BranchWindows,
  rule : CompiledRule,
  agg_caches : Array[LazyGroupCache],
  staged_by_rel : Array[StagedTable?],
  staged_list : Array[StagedTable],
  dedup_sets : Array[DedupSet],
  isolated_rhs : Bool,
  staged_novel : Int32,
) -> EvalCtx {
  let head_width = self.tables[rule.head_rel_id].cols.length()
  {
    windows,
    rule,
    agg_caches,
    staged_by_rel,
    staged_list,
    matched_tids: FixedArray::make(rule.pos_count, -1),
    agg_counts: FixedArray::make(rule.agg_count, 0),
    row_buf: FixedArray::make(head_width, val_bottom),
    enable_provenance: self.config.enable_provenance,
    isolated_rhs,
    dedup_sets,
    dedup_base: 0,
    staged_novel,
  }
}

///|
fn Engine::run_stratum(
  self : Engine,
  cp : CompiledProgram,
  s : Int32,
) -> Bool raise DatalogError {
  // Re-seed BEFORE the 0-rule skip so 0-rule pure-EDB `lat` retracts re-seed properly!
  if self.strata[s].needs_recompute {
    self.clear_and_reseed_stratum(cp, s)
  }
  let rule_ids = cp.checked.strata_rules[s]
  if rule_ids.length() == 0 {
    self.strata[s].initialized = true
    self.strata[s].last_seen_epoch = self.global_epoch
    return false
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
      return false
    }
  }

  let stratum_alloc_before = self.proofs.total_allocated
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
  // Pre-allocate flat CSR pool of lazy `DedupSet`s per (rule, branch, dedup_slot)
  let all_dedups : Array[DedupSet] = []
  let branch_dedup_starts : Array[Int32] = [0]
  let rule_br_base : Array[Int32] = Array(capacity=rule_ids.length())
  for ri = 0; ri < rule_ids.length(); ri = ri + 1 {
    let r = cp.rules[rule_ids[ri]]
    rule_br_base.push(branch_dedup_starts.length() - 1)
    for bi = 0; bi < r.branches.length(); bi = bi + 1 {
      let ws = r.branches.unsafe_get(bi).dedup_slot_widths
      for si = 0; si < ws.length(); si = si + 1 {
        all_dedups.push(
          new_dedup_set(ws.unsafe_get(si), self.config.max_index_entries),
        )
      }
      branch_dedup_starts.push(all_dedups.length())
    }
  }

  let mut round_no = 1
  let mut prev_delta_ep = -1
  let mut stratum_widened = 0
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
      let ctx = self.setup_eval_ctx(
        windows, rule, agg_caches, staged_by_rel, staged_list, all_dedups, false,
        staged_novel_round,
      )
      if rule.pos_count == 0 {
        if round_no == 1 && !self.strata[s].initialized {
          self.exec_ops(rule.branches.unsafe_get(0).ops, 0, regs, ctx)
        }
      } else {
        let br_base = rule_br_base[ri]
        for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
          let br = rule.branches.unsafe_get(bi)
          if round_no > 1 && !br.drive_in_stratum {
            continue
          }
          if !self.branch_is_active(br, windows) {
            continue
          }
          let dlo = branch_dedup_starts[br_base + bi]
          let dhi = branch_dedup_starts[br_base + bi + 1]
          for di = dlo; di < dhi; di = di + 1 {
            all_dedups[di].reset_generation()
          }
          ctx.dedup_base = dlo
          self.exec_ops(br.ops, 0, regs, ctx)
        }
      }
      staged_novel_round = ctx.staged_novel
    }

    let (changed, committed_ep, round_widened) = self.commit_staged_round(
      cp, s, is_rec, staged_list,
    )
    stratum_widened += round_widened
    if !changed || !is_rec {
      break
    }
    prev_delta_ep = committed_ep
    round_no += 1
  }

  // Optional bounded descending narrowing phase (strictly gated on cumulative `stratum_widened > 0`)
  let mut did_narrow_run = false
  if is_rec && self.config.narrow_iterations > 0 && stratum_widened > 0 {
    let rhs_by_rel : Array[StagedTable?] = Array::make(n_rels, None)
    let rhs_list : Array[StagedTable] = []
    for rid in cp.checked.strata_rels[s] {
      let tbl = self.tables[rid]
      if self.lattice_has_narrow(tbl.lat_kind) {
        let st = new_staged_table(tbl)
        rhs_by_rel[rid] = Some(st)
        rhs_list.push(st)
      }
    }
    if rhs_list.length() > 0 {
      did_narrow_run = true
      for step_no = 1
          step_no <= self.config.narrow_iterations
          step_no = step_no + 1 {
        self.last_iterations += 1
        if self.last_iterations > self.config.max_iterations {
          raise DatalogError::resource_limit(
            "max_iterations",
            self.config.max_iterations,
          )
        }
        // Capture `pre_step_ep` BEFORE allocating `step_ep` inside EVERY step so Step k+1 sees Step k!
        let pre_step_ep = self.global_epoch
        let step_ep = self.next_epoch()
        self.seed_narrow_rhs(rhs_list, step_ep)
        let full_win : EpochWindow = {
          lo_excl: 0,
          hi_incl: pre_step_ep,
          use_delta_tids: false,
        }
        let narrow_windows : BranchWindows = {
          old_win: full_win,
          delta_win: full_win,
          total_win: full_win,
        }
        for ri = 0; ri < rule_ids.length(); ri = ri + 1 {
          let rule = cp.rules[rule_ids[ri]]
          if rhs_by_rel[rule.head_rel_id] is None {
            continue
          }
          let regs = rule_frames[ri]
          let ctx = self.setup_eval_ctx(
            narrow_windows, rule, agg_caches, rhs_by_rel, rhs_list, all_dedups, true,
            0,
          )
          let br0 = rule.branches.unsafe_get(0)
          if rule.pos_count == 0 {
            self.exec_ops(br0.ops, 0, regs, ctx)
          } else if self.branch_is_active(br0, narrow_windows) {
            let dlo = branch_dedup_starts[rule_br_base[ri]]
            let dhi = branch_dedup_starts[rule_br_base[ri] + 1]
            for di = dlo; di < dhi; di = di + 1 {
              all_dedups[di].reset_generation()
            }
            ctx.dedup_base = dlo
            self.exec_ops(br0.ops, 0, regs, ctx)
          }
        }
        if !self.commit_narrow_step(rhs_list, step_ep, step_no) {
          break
        }
      }
    }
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
  self.credit_stratum_proofs(s, stratum_alloc_before)
  self.strata[s].initialized = true
  self.strata[s].last_seen_epoch = self.global_epoch
  did_narrow_run
}

///|
/// Returns `true` iff calling `run()` would recompute or evaluate at least one stratum
/// (or if the engine is currently aborted and requires `clear_derived()` / `reset()` first).
///
/// In particular, after `add_fact` / `add_facts` targets a widenable recursive lattice
/// relation (such as a recursive `Interval`), facts stay staged in EDB until `run()`
/// executes; `needs_run()` returns `true` so callers can detect unmaterialized state.
pub fn Engine::needs_run(self : Engine) -> Bool {
  if self.aborted {
    return true
  }
  match self.compiled {
    None => false
    Some(cp) => {
      let n_strata = cp.checked.strata_rels.length()
      for s = 0; s < n_strata; s = s + 1 {
        if self.strata[s].needs_recompute {
          return true
        }
        let rule_ids = cp.checked.strata_rules[s]
        if rule_ids.length() == 0 {
          continue
        }
        if !self.strata[s].initialized {
          return true
        }
        let seen = self.strata[s].last_seen_epoch
        let frozen_limit = self.global_epoch
        if seen < frozen_limit {
          let r1_windows : BranchWindows = {
            old_win: { lo_excl: 0, hi_incl: seen, use_delta_tids: false, },
            delta_win: {
              lo_excl: seen,
              hi_incl: frozen_limit,
              use_delta_tids: false,
            },
            total_win: {
              lo_excl: 0,
              hi_incl: frozen_limit,
              use_delta_tids: false,
            },
          }
          for r_idx in rule_ids {
            let rule = cp.rules[r_idx]
            if rule.pos_count == 0 {
              continue
            }
            for bi = 0; bi < rule.branches.length(); bi = bi + 1 {
              if self.branch_is_active(rule.branches.unsafe_get(bi), r1_windows) {
                return true
              }
            }
          }
        }
      }
      false
    }
  }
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
  self.last_narrowing = 0
  self.last_strata_evaluated = 0
  self.join_budget = new_join_budget(self.config.max_join_steps)
  match self.compiled {
    None => return self.stats()
    Some(cp) => {
      let need_raw = cp.checked.strata_rels.length().to_int64() +
        self.config.max_iterations.to_int64() +
        1L
      let max_headroom = (MAX_EPOCH / 2).to_int64()
      let headroom = if need_raw > max_headroom {
        MAX_EPOCH / 2
      } else {
        need_raw.to_int()
      }
      if self.global_epoch > MAX_EPOCH - headroom {
        self.renormalize_epochs()
      }
      self.pre_run_snap = self.vt.snapshot()
      self.aborted = true
      let mut any_narrowing_ran = false
      for s = 0; s < cp.checked.strata_rels.length(); s = s + 1 {
        if self.run_stratum(cp, s) {
          any_narrowing_ran = true
        }
      }
      if self.config.enable_provenance &&
        self.proofs.dead_hint > 0 &&
        (
          any_narrowing_ran ||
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
