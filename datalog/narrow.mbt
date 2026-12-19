// 【文件说明】有界窄化（Stage 9）：加宽收敛后用有限步下降把区间重新收紧。
// - 只对可窄化的格生效，结果始终保持健全（仍是不动点的上近似）。
// - 分层约束：本文件只被 exec.mbt 单向调用，绝不反向调用 exec.mbt。

///|
/// Isolated full-$T_P$ descending narrowing helpers (Stage 9, Rank 9).
///
/// Architectural layering: `exec.mbt` (Rank 9) calls `seed_narrow_rhs` and
/// `commit_narrow_step` strictly one-way; this file NEVER calls `exec.mbt`,
/// preserving the single-cycle kernel graph invariant.

///|
/// Seeds each narrowable `lat` table's isolated `rhs` staging buffer from
/// `tbl.edb` before evaluating full $T_{\text{stratum}}(X^{(k)})$ rules.
///
/// Preserves reserve-before-read provenance safety (`ensure_proof_capacity`
/// with `Some(rhs_list)` BEFORE reading `st.proofs`).
fn Engine::seed_narrow_rhs(
  self : Engine,
  rhs_list : Array[StagedTable],
  step_ep : Int32,
) -> Unit raise DatalogError {
  for st in rhs_list {
    let rid = st.rel_id
    let tbl = self.tables[rid]
    let lk = st.lat_kind.unwrap()
    let klen = tbl.key_arity
    match tbl.edb {
      None => ()
      Some(edb) =>
        for row in edb.entries {
          let cand = row.unsafe_get(klen)
          let sidx = st.find_key(row)
          if sidx >= 0 {
            let prev = st.get_val(sidx, klen)
            let merged = lattice_join_vid(
              lk,
              prev,
              cand,
              self.vt,
              self.custom_lattices,
            )
            if merged != prev {
              if tbl.has_proofs {
                let need = if merged == cand { 1 } else { 2 }
                self.ensure_proof_capacity(need, Some(rhs_list))
                let prev_pid = st.proofs[sidx]
                let edb_pid = self.alloc_edb_proof_unchecked(
                  rid, row, klen, true, step_ep,
                )
                if merged == cand {
                  self.proofs.dead_hint += 1
                  st.proofs[sidx] = edb_pid
                } else {
                  let join_pid = self.proofs.alloc_unchecked(
                    LatticeJoin(
                      rel_id=rid,
                      key=snap_key_fixed(row, klen),
                      val=merged,
                      prev_id=prev_pid,
                      contrib_id=edb_pid,
                    ),
                  )
                  st.proofs[sidx] = join_pid
                }
              }
              st.set_val(sidx, klen, merged)
            }
          } else {
            st.check_can_insert(self.idx_budget.max_entries)
            let pid = if tbl.has_proofs {
              self.ensure_proof_capacity(1, Some(rhs_list))
              self.alloc_edb_proof_unchecked(rid, row, klen, true, step_ep)
            } else {
              -1
            }
            st.insert_new(
              row,
              pid,
              tbl.has_proofs,
              self.idx_budget.max_entries,
            )
          }
        }
    }
  }
}

///|
/// Commits one isolated descending narrowing step from `rhs_list` into live
/// `Table` rows, applying `lattice_narrow_vid` strictly when `rhs <= old`.
///
/// Key invariants:
/// - Absent keys (`rhs == Bottom`) keep their existing value (sound `⊥ <= x <= x`).
/// - All four non-update branches clear `st.proofs[ri] = -1` and bump `dead_hint`
///   so dead temporary `rhs` proof subgraphs never pin roots or leak.
/// - On strict refinement (`narrowed_v != old_v`), reserves capacity BEFORE
///   reading `prior_id`/`rhs_id` and appends `ProofNode::Narrowed`.
fn Engine::commit_narrow_step(
  self : Engine,
  rhs_list : Array[StagedTable],
  step_ep : Int32,
  step_no : Int32,
) -> Bool raise DatalogError {
  let mut changed = false
  for st in rhs_list {
    if st.row_count == 0 {
      st.clear()
      continue
    }
    let tbl = self.tables[st.rel_id]
    let lk = st.lat_kind.unwrap()
    let klen = tbl.key_arity
    for ri = 0; ri < st.row_count; ri = ri + 1 {
      let row = st.row_view(ri)
      let rhs_v = st.get_val(ri, klen)
      let existing_tid = tbl.pk_lookup_vals(row)
      if existing_tid < 0 {
        if tbl.has_proofs {
          st.proofs[ri] = -1
          self.proofs.dead_hint += 1
        }
        continue
      }
      let old_v = tbl.cols.unsafe_get(klen).get(existing_tid)
      if old_v == rhs_v ||
        !lattice_leq_vid(lk, rhs_v, old_v, self.vt, self.custom_lattices) {
        if tbl.has_proofs {
          st.proofs[ri] = -1
          self.proofs.dead_hint += 1
        }
        continue
      }
      let narrowed_v = lattice_narrow_vid(
        lk,
        old_v,
        rhs_v,
        self.vt,
        self.custom_lattices,
      )
      if narrowed_v != old_v {
        let new_pid = if tbl.has_proofs {
          self.ensure_proof_capacity(1, Some(rhs_list))
          let prior_id = tbl.proofs.get(existing_tid)
          let rhs_id = st.proofs[ri]
          st.proofs[ri] = -1
          self.proofs.alloc_unchecked(
            Narrowed(
              rel_id=tbl.id,
              key=snap_key_slice(row, klen),
              prior_id~,
              rhs_id~,
              prior_val=old_v,
              rhs_val=rhs_v,
              narrowed_val=narrowed_v,
              step=step_no,
            ),
          )
        } else {
          -1
        }
        self.last_narrowing += 1
        tbl.overwrite_lat_val(existing_tid, narrowed_v, step_ep, 0, new_pid)
        changed = true
      } else if tbl.has_proofs {
        st.proofs[ri] = -1
        self.proofs.dead_hint += 1
      }
    }
    st.clear()
  }
  if self.config.enable_provenance &&
    self.proofs.len() >= self.proofs.next_gc_at &&
    self.proofs.dead_hint > 0 {
    self.compact_proofs(None)
  }
  changed
}
