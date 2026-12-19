// 【文件说明】扁平二级哈希索引（FlatHashIndex）。
// - 只用 buckets + next_tid 两组整数数组串成拉链，没有每桶堆对象。
// - 纯主键列索引增量补建；含格值列的索引按版本号判脏后整体重建，
//   且禁止在格值还在变化的递归层内使用。

///|
/// Flat intrusive secondary hash index (`buckets` + `next_tid: PagedI32`) over a
/// sorted subset of columns on a `Table`.
///
/// Two-state freshness protocol (`06` P0-11):
/// - Key-only (`includes_val_col == false`): incrementally appends `[indexed_rows ..< tbl.len)`.
/// - Value-column (`includes_val_col == true`, strictly cross-stratum read-only):
///   tracks `built_val_version` (init `-1`) against `Table.val_version` and rebuilds on mismatch.
/// - All `buckets` and `next_tid` allocations are charged exclusively to `IndexBudget`.
priv struct FlatHashIndex {
  cols : FixedArray[Int32]
  includes_val_col : Bool
  track_counts : Bool
  mut buckets : FixedArray[Int32]
  mut bucket_counts : FixedArray[Int32]
  mut bucket_mask : Int32
  next_tid : PagedI32
  mut next_cap : Int32
  mut indexed_rows : Int32
  mut built_val_version : Int32
}

///|
fn new_flat_hash_index(
  cols : FixedArray[Int32],
  includes_val_col : Bool,
  track_counts~ : Bool = false,
) -> FlatHashIndex {
  {
    cols,
    includes_val_col,
    track_counts,
    buckets: [],
    bucket_counts: [],
    bucket_mask: -1,
    next_tid: new_paged_i32(),
    next_cap: 0,
    indexed_rows: 0,
    built_val_version: -1,
  }
}

///|
fn FlatHashIndex::charged_entries(self : FlatHashIndex) -> Int32 {
  self.buckets.length() + self.bucket_counts.length() + self.next_cap
}

///|
fn FlatHashIndex::is_fresh_for(self : FlatHashIndex, tbl : Table) -> Bool {
  self.indexed_rows == tbl.len &&
  self.buckets.length() > 0 &&
  (!self.includes_val_col || self.built_val_version == tbl.val_version)
}

///|
fn FlatHashIndex::clone(self : FlatHashIndex) -> FlatHashIndex {
  {
    cols: self.cols.copy(),
    includes_val_col: self.includes_val_col,
    track_counts: self.track_counts,
    buckets: self.buckets.copy(),
    bucket_counts: self.bucket_counts.copy(),
    bucket_mask: self.bucket_mask,
    next_tid: self.next_tid.clone(),
    next_cap: self.next_cap,
    indexed_rows: self.indexed_rows,
    built_val_version: self.built_val_version,
  }
}

///|
fn FlatHashIndex::clear_release(
  self : FlatHashIndex,
  budget : IndexBudget,
) -> Unit {
  let freed = self.charged_entries()
  if freed > 0 {
    budget.refund(freed)
  }
  self.buckets = []
  self.bucket_counts = []
  self.bucket_mask = -1
  self.next_tid.clear()
  self.next_cap = 0
  self.indexed_rows = 0
  self.built_val_version = -1
}

///|
fn FlatHashIndex::grow_next_tid_to(
  self : FlatHashIndex,
  target_len : Int32,
  budget : IndexBudget,
) -> Unit raise DatalogError {
  let target_cap = compute_paged_cap_for(target_len)
  if target_cap <= self.next_cap {
    return
  }
  budget.charge(target_cap - self.next_cap)
  while self.next_cap < target_cap {
    let delta = next_paged_delta(self.next_cap)
    self.next_tid.grow_unchecked(self.next_cap, delta, -1)
    self.next_cap = self.next_cap + delta
  }
}

///|
/// Rehashes `buckets` to `new_cap` and re-chains `next_tid[0 ..< self.indexed_rows]`
/// cleanly (preventing bucket-chain cycles per `06` P0-11).
fn FlatHashIndex::rehash_buckets(
  self : FlatHashIndex,
  tbl : Table,
  new_cap : Int32,
  budget : IndexBudget,
) -> Unit raise DatalogError {
  let old_cap = self.buckets.length()
  if new_cap == old_cap {
    return
  }
  let mult : Int64 = if self.track_counts { 2L } else { 1L }
  if new_cap > old_cap {
    let delta64 = (new_cap - old_cap).to_int64() * mult
    if delta64 > budget.max_entries.to_int64() ||
      budget.used_entries.to_int64() + delta64 > budget.max_entries.to_int64() {
      raise DatalogError::resource_limit(
        "max_index_entries",
        budget.max_entries,
      )
    }
    budget.charge(delta64.to_int())
  }
  let mask = new_cap - 1
  let buckets = FixedArray::make(new_cap, -1)
  let counts : FixedArray[Int32] = if self.track_counts {
    FixedArray::make(new_cap, 0)
  } else {
    []
  }
  for tid = 0; tid < self.indexed_rows; tid = tid + 1 {
    let h = hash_row_cols(tbl.cols, self.cols, tid)
    let b = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    self.next_tid.set(tid, buckets.unsafe_get(b))
    buckets.unsafe_set(b, tid)
    if self.track_counts {
      counts.unsafe_set(b, counts.unsafe_get(b) + 1)
    }
  }
  self.buckets = buckets
  self.bucket_counts = counts
  self.bucket_mask = mask
  if new_cap < old_cap {
    budget.refund(((old_cap - new_cap).to_int64() * mult).to_int())
  }
}

///|
/// Ensures `self` is fresh for `tbl` with atomic net-delta `IndexBudget` pre-checks.
fn FlatHashIndex::ensure_ready(
  self : FlatHashIndex,
  tbl : Table,
  budget : IndexBudget,
) -> Unit raise DatalogError {
  if tbl.len == 0 {
    if self.buckets.length() > 0 || self.next_cap > 0 {
      self.clear_release(budget)
    }
    return
  }
  let mult : Int64 = if self.track_counts { 2L } else { 1L }
  if self.includes_val_col {
    if self.built_val_version == tbl.val_version && self.indexed_rows == tbl.len {
      return
    }
    // Full rebuild on frozen cross-stratum `LatTable`
    self.clear_release(budget)
    let target_buckets = needed_pow2_cap(tbl.len, budget)
    let target_next = compute_paged_cap_for(tbl.len)
    let b_charge64 = target_buckets.to_int64() * mult
    let total64 = b_charge64 + target_next.to_int64()
    if total64 > budget.max_entries.to_int64() ||
      budget.used_entries.to_int64() + total64 > budget.max_entries.to_int64() {
      raise DatalogError::resource_limit(
        "max_index_entries",
        budget.max_entries,
      )
    }
    self.grow_next_tid_to(tbl.len, budget)
    budget.charge(b_charge64.to_int())
    let mask = target_buckets - 1
    let buckets = FixedArray::make(target_buckets, -1)
    let counts : FixedArray[Int32] = if self.track_counts {
      FixedArray::make(target_buckets, 0)
    } else {
      []
    }
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let h = hash_row_cols(tbl.cols, self.cols, tid)
      let b = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      self.next_tid.set(tid, buckets.unsafe_get(b))
      buckets.unsafe_set(b, tid)
      if self.track_counts {
        counts.unsafe_set(b, counts.unsafe_get(b) + 1)
      }
    }
    self.buckets = buckets
    self.bucket_counts = counts
    self.bucket_mask = mask
    self.indexed_rows = tbl.len
    self.built_val_version = tbl.val_version
    return
  }
  // Key-only index: lazy incremental append `[indexed_rows ..< tbl.len)`
  if self.indexed_rows == tbl.len && self.buckets.length() > 0 {
    return
  }
  let target_buckets = needed_pow2_cap(tbl.len, budget)
  let target_next = compute_paged_cap_for(tbl.len)
  let b_delta64 = if target_buckets > self.buckets.length() {
    (target_buckets - self.buckets.length()).to_int64() * mult
  } else {
    0L
  }
  let n_delta64 = if target_next > self.next_cap {
    (target_next - self.next_cap).to_int64()
  } else {
    0L
  }
  let total64 = b_delta64 + n_delta64
  if total64 > budget.max_entries.to_int64() ||
    budget.used_entries.to_int64() + total64 > budget.max_entries.to_int64() {
    raise DatalogError::resource_limit("max_index_entries", budget.max_entries)
  }
  self.grow_next_tid_to(tbl.len, budget)
  if target_buckets > self.buckets.length() {
    self.rehash_buckets(tbl, target_buckets, budget)
  }
  let mask = self.bucket_mask
  for tid = self.indexed_rows; tid < tbl.len; tid = tid + 1 {
    let h = hash_row_cols(tbl.cols, self.cols, tid)
    let b = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    self.next_tid.set(tid, self.buckets.unsafe_get(b))
    self.buckets.unsafe_set(b, tid)
    if self.track_counts {
      self.bucket_counts.unsafe_set(b, self.bucket_counts.unsafe_get(b) + 1)
    }
  }
  self.indexed_rows = tbl.len
}

///|
/// Probes the bucket chain head `tid` (or `-1` if bucket empty) for `probe_regs`.
fn FlatHashIndex::probe_head(
  self : FlatHashIndex,
  regs : FixedArray[ValId],
  probe_regs : FixedArray[Int32],
) -> Int32 {
  if self.buckets.length() == 0 {
    return -1
  }
  let h = if probe_regs.length() == 1 {
    finalize_hash(
      mix_u32(HASH_SEED, regs.unsafe_get(probe_regs.unsafe_get(0)).0),
    )
  } else {
    hash_regs_by_idx(regs, probe_regs)
  }
  let b = (h & self.bucket_mask.reinterpret_as_uint()).reinterpret_as_int()
  self.buckets.unsafe_get(b)
}

///|
/// Single-column specialization of `probe_head` avoiding register-index indirection.
fn FlatHashIndex::probe_head_1(self : FlatHashIndex, v : ValId) -> Int32 {
  if self.buckets.length() == 0 {
    return -1
  }
  let h = finalize_hash(mix_u32(HASH_SEED, v.0))
  let b = (h & self.bucket_mask.reinterpret_as_uint()).reinterpret_as_int()
  self.buckets.unsafe_get(b)
}

///|
/// Probes both bucket chain head `tid` and O(1) bucket length in a single hash.
fn FlatHashIndex::probe_bucket(
  self : FlatHashIndex,
  regs : FixedArray[ValId],
  probe_regs : FixedArray[Int32],
) -> (Int32, Int32) {
  if self.buckets.length() == 0 {
    return (-1, 0)
  }
  let h = hash_regs_by_idx(regs, probe_regs)
  let b = (h & self.bucket_mask.reinterpret_as_uint()).reinterpret_as_int()
  let head = self.buckets.unsafe_get(b)
  let cnt = if self.track_counts {
    self.bucket_counts.unsafe_get(b)
  } else if head == -1 {
    0
  } else {
    1
  }
  (head, cnt)
}

///|
/// Signature descriptor deduplicated per relation for `Engine::explain_plan()`.
priv struct IndexSpec {
  cols : FixedArray[Int32]
  includes_val_col : Bool
  mut track_counts : Bool
}

///|
/// Registry that deduplicates secondary index signatures per relation while
/// excluding empty signatures, `key_arity == 0` relations, and full-PK /
/// `LatTable` full-key+val signatures subsumed by `pk_slots`.
priv struct IndexRegistry {
  per_rel : Array[Array[IndexSpec]]
  sig_map : Map[(Int32, String), Int32]
}

///|
fn new_index_registry(n_rels : Int32) -> IndexRegistry {
  { per_rel: Array::makei(n_rels, _ => []), sig_map: Map([]), }
}

///|
fn format_col_sig(cols : Array[Int32]) -> String {
  let buf = StringBuilder()
  for i = 0; i < cols.length(); i = i + 1 {
    if i > 0 {
      buf.write_char(',')
    }
    buf.write_string(cols[i].to_string())
  }
  buf.to_string()
}

///|
/// Registers a sorted bound-column subset for `schema` (if non-empty, non-PK,
/// and legal wrt `allow_val_col`). Returns the per-table `idx_id` or `-1` if none.
fn IndexRegistry::register(
  self : IndexRegistry,
  schema : RelSchema,
  raw_cols : Array[Int32],
  allow_val_col : Bool,
  track_counts~ : Bool = false,
) -> Int32 {
  let key_arity = schema.key_cols.length()
  if key_arity == 0 || raw_cols.length() == 0 {
    return -1
  }
  let sorted : Array[Int32] = []
  for c in raw_cols {
    if c == key_arity && !allow_val_col {
      continue
    }
    sorted.push(c)
  }
  if sorted.length() == 0 {
    return -1
  }
  sorted.sort()
  let dedup : Array[Int32] = []
  for c in sorted {
    if dedup.length() == 0 || dedup[dedup.length() - 1] != c {
      dedup.push(c)
    }
  }
  // Subsumed by `pk_slots`: every key col `0 ..< key_arity` is bound!
  let mut keys_bound = 0
  let mut includes_val = false
  for c in dedup {
    if c < key_arity {
      keys_bound += 1
    } else if c == key_arity {
      includes_val = true
    }
  }
  if keys_bound == key_arity {
    return -1
  }
  let sig = format_col_sig(dedup)
  match self.sig_map.get((schema.id, sig)) {
    Some(existing) => {
      if track_counts {
        self.per_rel[schema.id][existing].track_counts = true
      }
      existing
    }
    None => {
      let cols_arr = FixedArray::make(dedup.length(), 0)
      for i = 0; i < dedup.length(); i = i + 1 {
        cols_arr.unsafe_set(i, dedup[i])
      }
      let idx_id = self.per_rel[schema.id].length()
      self.per_rel[schema.id].push({
        cols: cols_arr,
        includes_val_col: includes_val,
        track_counts,
      })
      self.sig_map[(schema.id, sig)] = idx_id
      idx_id
    }
  }
}

///|
/// Formats deduplicated secondary index names for `PlanSummary::indexes`.
fn IndexRegistry::format_summary(
  self : IndexRegistry,
  schemas : Array[RelSchema],
) -> Array[String] {
  let out : Array[String] = []
  for rid = 0; rid < schemas.length(); rid = rid + 1 {
    let sch = schemas[rid]
    let klen = sch.key_cols.length()
    for spec in self.per_rel[rid] {
      let buf = StringBuilder()
      buf.write_string(sch.name)
      buf.write_char('[')
      for i = 0; i < spec.cols.length(); i = i + 1 {
        if i > 0 {
          buf.write_string(", ")
        }
        let ci = spec.cols.unsafe_get(i)
        if ci < klen {
          buf.write_string(sch.key_cols[ci].0)
        } else {
          match sch.lattice {
            Some((vname, _)) => buf.write_string(vname)
            None => buf.write_string("_val")
          }
        }
      }
      buf.write_char(']')
      out.push(buf.to_string())
    }
  }
  out
}
