///|
priv enum EvalOutcome {
  Val(ValId)
  Skip
}

///|
/// Registry of user-defined custom lattices backed by `Map[String, Int32]` +
/// `Array[LatticeOps]` (avoiding `Map[String, LatticeOps]` monomorphization).
priv struct CustomLatticeRegistry {
  idx : Map[String, Int32]
  ops : Array[LatticeOps]
}

///|
fn CustomLatticeRegistry::new() -> CustomLatticeRegistry {
  { idx: Map([]), ops: [] }
}

///|
fn CustomLatticeRegistry::contains(
  self : CustomLatticeRegistry,
  name : String,
) -> Bool {
  self.idx.contains(name)
}

///|
fn CustomLatticeRegistry::get(
  self : CustomLatticeRegistry,
  name : String,
) -> LatticeOps? {
  match self.idx.get(name) {
    Some(i) => Some(self.ops[i])
    None => None
  }
}

///|
fn CustomLatticeRegistry::set(
  self : CustomLatticeRegistry,
  name : String,
  ops : LatticeOps,
) -> Unit {
  match self.idx.get(name) {
    Some(i) => self.ops[i] = ops
    None => {
      let i = self.ops.length()
      self.ops.push(ops)
      self.idx[name] = i
    }
  }
}

///|
fn CustomLatticeRegistry::clone(
  self : CustomLatticeRegistry,
) -> CustomLatticeRegistry {
  let idx : Map[String, Int32] = Map([])
  self.idx.each((k, v) => idx[k] = v)
  { idx, ops: self.ops.copy() }
}

///|
fn CustomLatticeRegistry::each_name(
  self : CustomLatticeRegistry,
  f : (String) -> Unit,
) -> Unit {
  self.idx.each((k, _) => f(k))
}

///|
priv struct CustomFnEntry {
  arity : Int32
  is_monotone : Bool
  func : (ArrayView[Value]) -> Value raise DatalogError
}

///|
/// Registry of user-defined scalar/predicate functions backed by
/// `Map[String, Int32]` + `Array[CustomFnEntry]`.
priv struct CustomFnRegistry {
  idx : Map[String, Int32]
  entries : Array[CustomFnEntry]
}

///|
fn CustomFnRegistry::new() -> CustomFnRegistry {
  { idx: Map([]), entries: [] }
}

///|
fn CustomFnRegistry::contains(self : CustomFnRegistry, name : String) -> Bool {
  self.idx.contains(name)
}

///|
fn CustomFnRegistry::get(
  self : CustomFnRegistry,
  name : String,
) -> CustomFnEntry? {
  match self.idx.get(name) {
    Some(i) => Some(self.entries[i])
    None => None
  }
}

///|
fn CustomFnRegistry::set(
  self : CustomFnRegistry,
  name : String,
  arity : Int32,
  is_monotone : Bool,
  func : (ArrayView[Value]) -> Value raise DatalogError,
) -> Unit {
  let entry : CustomFnEntry = { arity, is_monotone, func }
  match self.idx.get(name) {
    Some(i) => self.entries[i] = entry
    None => {
      let i = self.entries.length()
      self.entries.push(entry)
      self.idx[name] = i
    }
  }
}

///|
fn CustomFnRegistry::clone(self : CustomFnRegistry) -> CustomFnRegistry {
  let idx : Map[String, Int32] = Map([])
  self.idx.each((k, v) => idx[k] = v)
  { idx, entries: self.entries.copy() }
}

///|
fn CustomFnRegistry::each_meta(
  self : CustomFnRegistry,
  f : (String, Int32, Bool) -> Unit,
) -> Unit {
  self.idx.each((k, i) => {
    let e = self.entries[i]
    f(k, e.arity, e.is_monotone)
  })
}

///|
/// Per-branch soft-capped flat open-addressing deduplication set for `PlanOp::DedupCut`.
///
/// Uses generation stamping (`gens[slot] == gen`) so top-level branch resets are O(1),
/// starts empty (lazy `0 -> 64 -> ... -> max_cap`), trips an adaptive 0%-hit circuit
/// breaker at `cap >= 16_384`, and passes through cleanly on saturation (never errors).
priv struct DedupSet {
  width : Int32
  max_cap : Int32
  mut cap : Int32
  mut mask : Int32
  mut gen : Int32
  mut zero_seen_gen : Int32
  mut count : Int32
  mut hits : Int32
  mut saturated : Bool
  mut gens : FixedArray[Int32]
  mut keys : FixedArray[ValId]
  // Optional lazy 1024-slot direct-mapped semi-join probe cache for fused 1-col `ProbeIndex + DedupCut`
  mut pc_gens : FixedArray[Int32]
  mut pc_keys : FixedArray[ValId]
  mut pc_starts : FixedArray[Int32]
  mut pc_lens : FixedArray[Int32]
  pc_vals : Array[ValId]
}

///|
fn new_dedup_set(width : Int32, max_index_entries : Int32) -> DedupSet {
  let max_cap = if width <= 0 {
    0
  } else {
    let slot_cost = width + 1
    let limit = max_index_entries / slot_cost
    let mut mc = 64
    while mc < 262_144 &&
          mc * 2 <= limit &&
          (mc * 2).to_int64() * width.to_int64() <= 16_777_216L {
      mc = mc * 2
    }
    mc
  }
  {
    width,
    max_cap,
    cap: 0,
    mask: -1,
    gen: 0,
    zero_seen_gen: -1,
    count: 0,
    hits: 0,
    saturated: false,
    gens: [],
    keys: [],
    pc_gens: [],
    pc_keys: [],
    pc_starts: [],
    pc_lens: [],
    pc_vals: [],
  }
}

///|
/// Advances generation at top-level branch entry (handles `Int32` wrap safely).
fn DedupSet::reset_generation(self : DedupSet) -> Unit {
  if self.gen == 0x7FFF_FFFF {
    for i = 0; i < self.cap; i = i + 1 {
      self.gens.unsafe_set(i, 0)
    }
    for i = 0; i < self.pc_gens.length(); i = i + 1 {
      self.pc_gens.unsafe_set(i, 0)
    }
    self.gen = 1
    self.zero_seen_gen = 0
  } else {
    self.gen = self.gen + 1
  }
  self.count = 0
  self.hits = 0
  self.saturated = false
  self.pc_vals.clear()
}

///|
fn DedupSet::ensure_pc_tables(self : DedupSet) -> Unit {
  if self.pc_gens.length() == 0 {
    self.pc_gens = FixedArray::make(1024, 0)
    self.pc_keys = FixedArray::make(1024, val_bottom)
    self.pc_starts = FixedArray::make(1024, 0)
    self.pc_lens = FixedArray::make(1024, 0)
  }
}

///|
fn DedupSet::rehash_to(self : DedupSet, new_cap : Int32) -> Unit {
  let old_cap = self.cap
  let old_gens = self.gens
  let old_keys = self.keys
  let w = self.width
  let cur_gen = self.gen
  let new_gens = FixedArray::make(new_cap, 0)
  let new_keys = FixedArray::make(new_cap * w, val_bottom)
  let new_mask = new_cap - 1
  for s = 0; s < old_cap; s = s + 1 {
    if old_gens.unsafe_get(s) != cur_gen {
      continue
    }
    let base = s * w
    let mut h = HASH_SEED
    for j = 0; j < w; j = j + 1 {
      h = mix_u32(h, old_keys.unsafe_get(base + j).0)
    }
    h = finalize_hash(h)
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while new_gens.unsafe_get(pos) == cur_gen {
      pos = (pos + 1) & new_mask
    }
    new_gens.unsafe_set(pos, cur_gen)
    let nbase = pos * w
    for j = 0; j < w; j = j + 1 {
      new_keys.unsafe_set(nbase + j, old_keys.unsafe_get(base + j))
    }
  }
  self.cap = new_cap
  self.mask = new_mask
  self.gens = new_gens
  self.keys = new_keys
}

///|
/// Returns `true` if the tuple `regs[live_regs[..]]` was already seen in this
/// branch generation (caller should prune); otherwise inserts it (or passes
/// through on saturation) and returns `false`.
fn DedupSet::seen_or_insert(
  self : DedupSet,
  regs : FixedArray[ValId],
  live_regs : FixedArray[Int32],
) -> Bool {
  let w = self.width
  if w == 0 {
    if self.zero_seen_gen == self.gen {
      return true
    }
    self.zero_seen_gen = self.gen
    return false
  }
  if self.saturated {
    return false
  }
  if self.cap == 0 {
    let init_cap = 64
    self.cap = init_cap
    self.mask = init_cap - 1
    self.gens = FixedArray::make(init_cap, 0)
    self.keys = FixedArray::make(init_cap * w, val_bottom)
  }
  let h = hash_regs_by_idx(regs, live_regs)
  let cur_gen = self.gen
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while self.gens.unsafe_get(pos) == cur_gen {
    let base = pos * w
    let mut eq = true
    for j = 0; j < w; j = j + 1 {
      if self.keys.unsafe_get(base + j) !=
        regs.unsafe_get(live_regs.unsafe_get(j)) {
        eq = false
        break
      }
    }
    if eq {
      self.hits = self.hits + 1
      return true
    }
    pos = (pos + 1) & mask
  }
  let next_count = self.count + 1
  if next_count >= self.cap - (self.cap >> 2) {
    if self.cap >= 16_384 && self.hits == 0 {
      self.saturated = true
      return false
    }
    if self.cap >= self.max_cap {
      self.saturated = true
      return false
    }
    let mut next_cap = self.cap * 4
    if next_cap > self.max_cap {
      next_cap = self.max_cap
    }
    self.rehash_to(next_cap)
    let nmask = self.mask
    pos = (h & nmask.reinterpret_as_uint()).reinterpret_as_int()
    while self.gens.unsafe_get(pos) == cur_gen {
      pos = (pos + 1) & nmask
    }
  }
  self.gens.unsafe_set(pos, cur_gen)
  let base = pos * w
  for j = 0; j < w; j = j + 1 {
    self.keys.unsafe_set(base + j, regs.unsafe_get(live_regs.unsafe_get(j)))
  }
  self.count = next_count
  false
}

///|
/// Exclusive per-`AggBind` lazy group cache (`06` P0-7 + Red-Team Bug 8A/8B/8C).
///
/// Partitions matching `tid`s on first hit (zero arithmetic/type evaluation),
/// then folds each group strictly on demand and caches `(EvalOutcome, matched_count)`
/// (ready for Stage 5 `AggSummary.matched_count`).
priv struct LazyGroupCache {
  mut partitioned : Bool
  group_keys : Array[FixedArray[ValId]]
  group_tids : Array[Array[Int32]]
  group_results : Array[(EvalOutcome, Int32)?]
  mut slots : FixedArray[Int32]
  mut mask : Int32
  ungrouped_tids : Array[Int32]
  mut ungrouped_res : (EvalOutcome, Int32)?
}

///|
fn new_lazy_group_cache() -> LazyGroupCache {
  {
    partitioned: false,
    group_keys: [],
    group_tids: [],
    group_results: [],
    slots: [],
    mask: -1,
    ungrouped_tids: [],
    ungrouped_res: None,
  }
}

///|
fn LazyGroupCache::clear(self : LazyGroupCache) -> Unit {
  self.partitioned = false
  self.group_keys.clear()
  self.group_tids.clear()
  self.group_results.clear()
  self.slots = []
  self.mask = -1
  self.ungrouped_tids.clear()
  self.ungrouped_res = None
}

///|
fn LazyGroupCache::clone(self : LazyGroupCache) -> LazyGroupCache {
  {
    partitioned: self.partitioned,
    group_keys: Array::makei(self.group_keys.length(), i => {
      self.group_keys[i].copy()
    }),
    group_tids: Array::makei(self.group_tids.length(), i => {
      self.group_tids[i].copy()
    }),
    group_results: self.group_results.copy(),
    slots: self.slots.copy(),
    mask: self.mask,
    ungrouped_tids: self.ungrouped_tids.copy(),
    ungrouped_res: self.ungrouped_res,
  }
}

///|
fn LazyGroupCache::rebuild_slots(
  self : LazyGroupCache,
  cap : Int32,
  width : Int32,
) -> Unit {
  let mask = cap - 1
  let slots = FixedArray::make(cap, -1)
  for gid = 0; gid < self.group_keys.length(); gid = gid + 1 {
    let h = hash_valids_fixed(self.group_keys[gid], width)
    let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots.unsafe_get(pos) != -1 {
      pos = (pos + 1) & mask
    }
    slots.unsafe_set(pos, gid)
  }
  self.slots = slots
  self.mask = mask
}

///|
fn LazyGroupCache::find_group_regs(
  self : LazyGroupCache,
  regs : FixedArray[ValId],
  group_regs : FixedArray[Int32],
) -> Int32 {
  if self.group_keys.length() == 0 {
    return -1
  }
  let width = group_regs.length()
  let h = hash_regs_by_idx(regs, group_regs)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let gid = self.slots.unsafe_get(pos)
    if gid == -1 {
      return -1
    }
    let gk = self.group_keys[gid]
    let mut eq = true
    for i = 0; i < width; i = i + 1 {
      if gk.unsafe_get(i) != regs.unsafe_get(group_regs.unsafe_get(i)) {
        eq = false
        break
      }
    }
    if eq {
      return gid
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
fn LazyGroupCache::get_or_add_group(
  self : LazyGroupCache,
  tbl : Table,
  group_cols : FixedArray[Int32],
  tid : Int32,
  max_index_entries : Int32,
) -> Int32 raise DatalogError {
  let width = group_cols.length()
  if self.slots.length() == 0 {
    self.slots = FixedArray::make(16, -1)
    self.mask = 15
  }
  let h = hash_row_cols(tbl.cols, group_cols, tid)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let gid = self.slots.unsafe_get(pos)
    if gid == -1 {
      let new_gid = self.group_keys.length()
      let cap = self.slots.length()
      if new_gid + 1 >= cap - (cap >> 2) && cap >= MAX_SLOT_CAP {
        raise DatalogError::resource_limit(
          "max_index_entries", max_index_entries,
        )
      }
      let gk = FixedArray::make(width, val_bottom)
      for i = 0; i < width; i = i + 1 {
        gk.unsafe_set(i, tbl.cols.unsafe_get(group_cols.unsafe_get(i)).get(tid))
      }
      self.group_keys.push(gk)
      self.group_tids.push([])
      self.group_results.push(None)
      self.slots.unsafe_set(pos, new_gid)
      if new_gid + 1 >= cap - (cap >> 2) {
        self.rebuild_slots(cap * 2, width)
      }
      return new_gid
    }
    let gk = self.group_keys[gid]
    let mut eq = true
    for i = 0; i < width; i = i + 1 {
      if gk.unsafe_get(i) !=
        tbl.cols.unsafe_get(group_cols.unsafe_get(i)).get(tid) {
        eq = false
        break
      }
    }
    if eq {
      return gid
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
/// Checks `eq_checks` and `intra_eq` for a candidate row `tid` on `tbl`.
fn check_row_predicates(
  tbl : Table,
  tid : Int32,
  regs : FixedArray[ValId],
  eq_checks : FixedArray[(Int32, Int32)],
  intra_eq : FixedArray[(Int32, Int32)],
) -> Bool {
  for i = 0; i < eq_checks.length(); i = i + 1 {
    let (col, reg) = eq_checks.unsafe_get(i)
    if tbl.cols.unsafe_get(col).get(tid) != regs.unsafe_get(reg) {
      return false
    }
  }
  for i = 0; i < intra_eq.length(); i = i + 1 {
    let (c1, c2) = intra_eq.unsafe_get(i)
    if tbl.cols.unsafe_get(c1).get(tid) != tbl.cols.unsafe_get(c2).get(tid) {
      return false
    }
  }
  true
}

///|
fn bind_row_cols(
  tbl : Table,
  tid : Int32,
  regs : FixedArray[ValId],
  binds : FixedArray[(Int32, Int32)],
) -> Unit {
  for i = 0; i < binds.length(); i = i + 1 {
    let (col, reg) = binds.unsafe_get(i)
    regs.unsafe_set(reg, tbl.cols.unsafe_get(col).get(tid))
  }
}

///|
fn eval_agg_fold_group(
  tbl : Table,
  tids : Array[Int32],
  op : AggOp,
  col_idx : Int32,
  vt : ValTable,
) -> (EvalOutcome, Int32) raise DatalogError {
  let cnt = tids.length()
  match op {
    Count => (Val(vt.intern_int(cnt.to_int64())), cnt)
    CountDistinct => {
      if cnt == 1 {
        return (Val(pack_inline_int(1L)), 1)
      }
      let col = tbl.cols.unsafe_get(col_idx)
      let vals : Array[ValId] = Array(capacity=cnt)
      for i = 0; i < cnt; i = i + 1 {
        vals.push(col.get(tids[i]))
      }
      sort_valids_u32(vals)
      let mut distinct = 1
      let mut prev = vals[0]
      for i = 1; i < cnt; i = i + 1 {
        let cur = vals[i]
        if cur != prev {
          distinct += 1
          prev = cur
        }
      }
      (Val(vt.intern_int(distinct.to_int64())), cnt)
    }
    CollectSet => {
      let col = tbl.cols.unsafe_get(col_idx)
      if cnt == 1 {
        return (Val(vt.intern_sorted_set([col.get(tids[0])])), 1)
      }
      let vals : Array[ValId] = Array(capacity=cnt)
      for i = 0; i < cnt; i = i + 1 {
        vals.push(col.get(tids[i]))
      }
      sort_dedup_valids_inplace(vals)
      (Val(vt.intern_sorted_set(vals)), cnt)
    }
    Sum => {
      let col = tbl.cols.unsafe_get(col_idx)
      let mut all_int = true
      for i = 0; i < cnt; i = i + 1 {
        let t = col.get(tids[i]).tag()
        if t != TAG_INLINE_INT && t != TAG_BIG_INT {
          all_int = false
          break
        }
      }
      if all_int {
        let acc = new_int128_acc()
        for i = 0; i < cnt; i = i + 1 {
          acc.add(vt.as_int(col.get(tids[i])).unwrap())
        }
        return (Val(vt.intern_int(acc.to_i64())), cnt)
      }
      // Sort by canonical logical primary-key order before Float left-fold / mixed check
      let memo = SetSortMemo::new()
      tids.sort_by((a, b) => tbl.compare_keys(vt, a, b, memo))
      let ft = col.get(tids[0]).tag()
      if ft == TAG_FLOAT {
        let mut acc = 0.0
        for i = 0; i < cnt; i = i + 1 {
          match vt.as_float(col.get(tids[i])) {
            Some(d) => acc = canon_float(acc + d)
            None =>
              raise DatalogError::type_mismatch("mixed/non-Float in `agg sum`")
          }
        }
        (Val(vt.intern_float(acc)), cnt)
      } else {
        raise DatalogError::type_mismatch("mixed/non-numeric in `agg sum`")
      }
    }
    Min | Max => {
      let col = tbl.cols.unsafe_get(col_idx)
      let mut all_int = true
      for i = 0; i < cnt; i = i + 1 {
        let t = col.get(tids[i]).tag()
        if t != TAG_INLINE_INT && t != TAG_BIG_INT {
          all_int = false
          break
        }
      }
      if all_int {
        let mut best = vt.as_int(col.get(tids[0])).unwrap()
        for i = 1; i < cnt; i = i + 1 {
          let x = vt.as_int(col.get(tids[i])).unwrap()
          if (op == Min && x < best) || (op == Max && x > best) {
            best = x
          }
        }
        return (Val(vt.intern_int(best)), cnt)
      }
      let memo = SetSortMemo::new()
      tids.sort_by((a, b) => tbl.compare_keys(vt, a, b, memo))
      let first = col.get(tids[0])
      if first.tag() == TAG_FLOAT {
        let mut best = vt.as_float(first).unwrap()
        for i = 1; i < cnt; i = i + 1 {
          match vt.as_float(col.get(tids[i])) {
            Some(x) =>
              if (op == Min && x < best) || (op == Max && x > best) {
                best = x
              }
            None =>
              raise DatalogError::type_mismatch(
                "mixed/non-Float in `agg min/max`",
              )
          }
        }
        (Val(vt.intern_float(best)), cnt)
      } else {
        raise DatalogError::type_mismatch("mixed/non-numeric in `agg min/max`")
      }
    }
  }
}

///|
fn eval_agg_empty(
  op : AggOp,
  static_ty : ColType,
  agg_col_outer_reg : Int32,
  regs : FixedArray[ValId],
  vt : ValTable,
) -> (EvalOutcome, Int32) raise DatalogError {
  match op {
    Count | CountDistinct => (Val(pack_inline_int(0L)), 0)
    CollectSet => (Val(val_empty_set), 0)
    Min | Max => (Skip, 0)
    Sum => {
      let is_flt = static_ty == Float ||
        (
          static_ty == Any &&
          agg_col_outer_reg >= 0 &&
          regs.unsafe_get(agg_col_outer_reg).tag() == TAG_FLOAT
        )
      if is_flt {
        (Val(vt.intern_float(0.0)), 0)
      } else {
        (Val(pack_inline_int(0L)), 0)
      }
    }
  }
}

///|
fn eval_agg_step(
  cache : LazyGroupCache,
  tbl : Table,
  op : AggOp,
  col_idx : Int32,
  static_ty : ColType,
  agg_col_outer_reg : Int32,
  group_cols : FixedArray[Int32],
  group_regs : FixedArray[Int32],
  eq_checks : FixedArray[(Int32, Int32)],
  intra_eq : FixedArray[(Int32, Int32)],
  regs : FixedArray[ValId],
  vt : ValTable,
  max_index_entries : Int32,
) -> (EvalOutcome, Int32) raise DatalogError {
  if !cache.partitioned {
    if group_cols.length() == 0 {
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        if check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
          cache.ungrouped_tids.push(tid)
        }
      }
    } else {
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        if check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
          let gid = cache.get_or_add_group(
            tbl, group_cols, tid, max_index_entries,
          )
          cache.group_tids[gid].push(tid)
        }
      }
    }
    cache.partitioned = true
  }
  if group_cols.length() == 0 {
    match cache.ungrouped_res {
      Some(r) => return r
      None => {
        let r = if cache.ungrouped_tids.length() == 0 {
          eval_agg_empty(op, static_ty, agg_col_outer_reg, regs, vt)
        } else {
          eval_agg_fold_group(tbl, cache.ungrouped_tids, op, col_idx, vt)
        }
        cache.ungrouped_res = Some(r)
        return r
      }
    }
  }
  let gid = cache.find_group_regs(regs, group_regs)
  if gid < 0 {
    return eval_agg_empty(op, static_ty, agg_col_outer_reg, regs, vt)
  }
  match cache.group_results[gid] {
    Some(r) => r
    None => {
      let r = eval_agg_fold_group(tbl, cache.group_tids[gid], op, col_idx, vt)
      cache.group_results[gid] = Some(r)
      r
    }
  }
}

///|
/// Evaluates a `CompiledExpr` over `regs` and `vt` with Kleene 3VL `Skip` semantics,
/// 4-target checked arithmetic, and all 51 built-in + custom functions.
fn eval_compiled_expr(
  expr : CompiledExpr,
  regs : FixedArray[ValId],
  vt : ValTable,
  custom_fns : CustomFnRegistry,
) -> EvalOutcome raise DatalogError {
  match expr {
    Const(vid) => Val(vid)
    Reg(r) => Val(regs.unsafe_get(r))
    SetLit(elems) => {
      let n = elems.length()
      if n == 0 {
        return Val(val_empty_set)
      }
      let ids : Array[ValId] = Array(capacity=n)
      for i = 0; i < n; i = i + 1 {
        match eval_compiled_expr(elems.unsafe_get(i), regs, vt, custom_fns) {
          Skip => return Skip
          Val(v) => ids.push(v)
        }
      }
      Val(vt.intern_set(ids))
    }
    Unary(Neg, inner) =>
      match eval_compiled_expr(inner, regs, vt, custom_fns) {
        Skip => Skip
        Val(v) =>
          match vt.as_int(v) {
            Some(i) => Val(vt.intern_int(checked_neg_i64(i)))
            None =>
              match vt.as_float(v) {
                Some(d) => Val(vt.intern_float(canon_float(-d)))
                None =>
                  raise DatalogError::type_mismatch("unary `-` expects numeric")
              }
          }
      }
    Unary(Not, inner) =>
      match eval_compiled_expr(inner, regs, vt, custom_fns) {
        Skip => Skip
        Val(v) =>
          if v == val_true {
            Val(val_false)
          } else if v == val_false {
            Val(val_true)
          } else {
            raise DatalogError::type_mismatch("unary `!` expects Bool")
          }
      }
    Binary(And, l, r) =>
      // Kleene 3VL with left-to-right short-circuit
      match eval_compiled_expr(l, regs, vt, custom_fns) {
        Val(v) if v == val_false => Val(val_false)
        Val(v) if v == val_true =>
          match eval_compiled_expr(r, regs, vt, custom_fns) {
            Skip => Skip
            Val(rv) if rv == val_true || rv == val_false => Val(rv)
            _ => raise DatalogError::type_mismatch("`&&` expects Bool")
          }
        Skip =>
          match eval_compiled_expr(r, regs, vt, custom_fns) {
            Val(rv) if rv == val_false => Val(val_false)
            Val(rv) if rv == val_true => Skip
            Skip => Skip
            _ => raise DatalogError::type_mismatch("`&&` expects Bool")
          }
        _ => raise DatalogError::type_mismatch("`&&` expects Bool")
      }
    Binary(Or, l, r) =>
      // Kleene 3VL with left-to-right short-circuit
      match eval_compiled_expr(l, regs, vt, custom_fns) {
        Val(v) if v == val_true => Val(val_true)
        Val(v) if v == val_false =>
          match eval_compiled_expr(r, regs, vt, custom_fns) {
            Skip => Skip
            Val(rv) if rv == val_true || rv == val_false => Val(rv)
            _ => raise DatalogError::type_mismatch("`||` expects Bool")
          }
        Skip =>
          match eval_compiled_expr(r, regs, vt, custom_fns) {
            Val(rv) if rv == val_true => Val(val_true)
            Val(rv) if rv == val_false => Skip
            Skip => Skip
            _ => raise DatalogError::type_mismatch("`||` expects Bool")
          }
        _ => raise DatalogError::type_mismatch("`||` expects Bool")
      }
    Binary(op, l, r) => {
      let lv = match eval_compiled_expr(l, regs, vt, custom_fns) {
        Skip => return Skip
        Val(v) => v
      }
      let rv = match eval_compiled_expr(r, regs, vt, custom_fns) {
        Skip => return Skip
        Val(v) => v
      }
      match op {
        Eq => Val(ValTable::intern_bool(lv == rv))
        Ne => Val(ValTable::intern_bool(lv != rv))
        Lt | Le | Gt | Ge => {
          let cmp = match (vt.as_int(lv), vt.as_int(rv)) {
            (Some(a), Some(b)) => a.compare(b)
            _ =>
              match (vt.as_float(lv), vt.as_float(rv)) {
                (Some(a), Some(b)) => a.total_compare(b)
                _ =>
                  match (vt.as_str(lv), vt.as_str(rv)) {
                    (Some(a), Some(b)) => a.lexical_compare(b)
                    _ =>
                      raise DatalogError::type_mismatch(
                        "ordered comparison expects matching Int, Float, or Str",
                      )
                  }
              }
          }
          let ok = match op {
            Lt => cmp < 0
            Le => cmp <= 0
            Gt => cmp > 0
            Ge => cmp >= 0
            _ => false
          }
          Val(ValTable::intern_bool(ok))
        }
        In =>
          if rv.tag() == TAG_SET {
            Val(ValTable::intern_bool(vt.set_contains(rv, lv)))
          } else {
            raise DatalogError::type_mismatch("`in` expects Set")
          }
        NotIn =>
          if rv.tag() == TAG_SET {
            Val(ValTable::intern_bool(!vt.set_contains(rv, lv)))
          } else {
            raise DatalogError::type_mismatch("`not in` expects Set")
          }
        Add =>
          match (vt.as_int(lv), vt.as_int(rv)) {
            (Some(a), Some(b)) => Val(vt.intern_int(checked_add_i64(a, b)))
            _ =>
              match (vt.as_float(lv), vt.as_float(rv)) {
                (Some(a), Some(b)) =>
                  Val(vt.intern_float(checked_add_f64(a, b)))
                _ => raise DatalogError::type_mismatch("`+` type mismatch")
              }
          }
        Sub =>
          match (vt.as_int(lv), vt.as_int(rv)) {
            (Some(a), Some(b)) => Val(vt.intern_int(checked_sub_i64(a, b)))
            _ =>
              match (vt.as_float(lv), vt.as_float(rv)) {
                (Some(a), Some(b)) =>
                  Val(vt.intern_float(checked_sub_f64(a, b)))
                _ => raise DatalogError::type_mismatch("`-` type mismatch")
              }
          }
        Mul =>
          match (vt.as_int(lv), vt.as_int(rv)) {
            (Some(a), Some(b)) => Val(vt.intern_int(checked_mul_i64(a, b)))
            _ =>
              match (vt.as_float(lv), vt.as_float(rv)) {
                (Some(a), Some(b)) =>
                  Val(vt.intern_float(checked_mul_f64(a, b)))
                _ => raise DatalogError::type_mismatch("`*` type mismatch")
              }
          }
        Div =>
          match (vt.as_int(lv), vt.as_int(rv)) {
            (Some(a), Some(b)) => Val(vt.intern_int(checked_div_i64(a, b)))
            _ =>
              match (vt.as_float(lv), vt.as_float(rv)) {
                (Some(a), Some(b)) =>
                  Val(vt.intern_float(checked_div_f64(a, b)))
                _ => raise DatalogError::type_mismatch("`/` type mismatch")
              }
          }
        Mod =>
          match (vt.as_int(lv), vt.as_int(rv)) {
            (Some(a), Some(b)) => Val(vt.intern_int(checked_mod_i64(a, b)))
            _ => raise DatalogError::type_mismatch("`%` expects Int")
          }
        _ => abort("unreachable")
      }
    }
    Call(name, args) => {
      let n = args.length()
      let vals = FixedArray::make(n, val_bottom)
      for i = 0; i < n; i = i + 1 {
        match eval_compiled_expr(args.unsafe_get(i), regs, vt, custom_fns) {
          Skip => return Skip
          Val(v) => vals.unsafe_set(i, v)
        }
      }
      eval_builtin_or_custom_call(name, vals, vt, custom_fns)
    }
  }
}

///|
fn is_interval_vid(id : ValId) -> Bool {
  id == val_interval_empty || id.tag() == TAG_INTERVAL
}

///|
fn eval_builtin_or_custom_call(
  name : String,
  args : FixedArray[ValId],
  vt : ValTable,
  custom_fns : CustomFnRegistry,
) -> EvalOutcome raise DatalogError {
  match name {
    "iv" =>
      match (vt.as_int(args.unsafe_get(0)), vt.as_int(args.unsafe_get(1))) {
        (Some(lo), Some(hi)) => Val(vt.intern_interval(Some(lo), Some(hi)))
        _ => raise DatalogError::type_mismatch("`iv` expects (Int, Int)")
      }
    "iv_point" =>
      match vt.as_int(args.unsafe_get(0)) {
        Some(x) => Val(vt.intern_interval(Some(x), Some(x)))
        None => raise DatalogError::type_mismatch("`iv_point` expects Int")
      }
    "iv_empty" => Val(val_interval_empty)
    "iv_top" => Val(val_interval_top)
    "iv_le" =>
      match vt.as_int(args.unsafe_get(0)) {
        Some(k) => Val(vt.intern_interval(None, Some(k)))
        None => raise DatalogError::type_mismatch("`iv_le` expects Int")
      }
    "iv_ge" =>
      match vt.as_int(args.unsafe_get(0)) {
        Some(k) => Val(vt.intern_interval(Some(k), None))
        None => raise DatalogError::type_mismatch("`iv_ge` expects Int")
      }
    "iv_lt" =>
      match vt.as_int(args.unsafe_get(0)) {
        Some(k) =>
          if k == @int64.MIN_VALUE {
            Val(val_interval_empty)
          } else {
            Val(vt.intern_interval(None, Some(k - 1L)))
          }
        None => raise DatalogError::type_mismatch("`iv_lt` expects Int")
      }
    "iv_gt" =>
      match vt.as_int(args.unsafe_get(0)) {
        Some(k) =>
          if k == @int64.MAX_VALUE {
            Val(val_interval_empty)
          } else {
            Val(vt.intern_interval(Some(k + 1L), None))
          }
        None => raise DatalogError::type_mismatch("`iv_gt` expects Int")
      }
    "iv_meet" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if !is_interval_vid(a) || !is_interval_vid(b) {
        raise DatalogError::type_mismatch(
          "`iv_meet` expects (Interval, Interval)",
        )
      }
      Val(vt.interval_meet(a, b))
    }
    "iv_join" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if !is_interval_vid(a) || !is_interval_vid(b) {
        raise DatalogError::type_mismatch(
          "`iv_join` expects (Interval, Interval)",
        )
      }
      Val(vt.interval_join(a, b))
    }
    "iv_is_empty" => {
      let a = args.unsafe_get(0)
      if !is_interval_vid(a) {
        raise DatalogError::type_mismatch("`iv_is_empty` expects Interval")
      }
      Val(ValTable::intern_bool(ValTable::interval_is_empty(a)))
    }
    "iv_not_empty" => {
      let a = args.unsafe_get(0)
      if !is_interval_vid(a) {
        raise DatalogError::type_mismatch("`iv_not_empty` expects Interval")
      }
      Val(ValTable::intern_bool(ValTable::interval_not_empty(a)))
    }
    "iv_is_bounded" => {
      let a = args.unsafe_get(0)
      if !is_interval_vid(a) {
        raise DatalogError::type_mismatch("`iv_is_bounded` expects Interval")
      }
      Val(ValTable::intern_bool(vt.interval_is_bounded(a)))
    }
    "iv_lo" => {
      let a = args.unsafe_get(0)
      if !is_interval_vid(a) {
        raise DatalogError::type_mismatch("`iv_lo` expects Interval")
      }
      if a == val_interval_empty {
        Skip
      } else {
        match vt.interval_bounds(a).0 {
          Some(lo) => Val(vt.intern_int(lo))
          None => Skip
        }
      }
    }
    "iv_hi" => {
      let a = args.unsafe_get(0)
      if !is_interval_vid(a) {
        raise DatalogError::type_mismatch("`iv_hi` expects Interval")
      }
      if a == val_interval_empty {
        Skip
      } else {
        match vt.interval_bounds(a).1 {
          Some(hi) => Val(vt.intern_int(hi))
          None => Skip
        }
      }
    }
    "iv_lo_le" => {
      let a = args.unsafe_get(0)
      match (is_interval_vid(a), vt.as_int(args.unsafe_get(1))) {
        (true, Some(k)) => Val(ValTable::intern_bool(vt.interval_lo_le(a, k)))
        _ =>
          raise DatalogError::type_mismatch(
            "`iv_lo_le` expects (Interval, Int)",
          )
      }
    }
    "iv_hi_ge" => {
      let a = args.unsafe_get(0)
      match (is_interval_vid(a), vt.as_int(args.unsafe_get(1))) {
        (true, Some(k)) => Val(ValTable::intern_bool(vt.interval_hi_ge(a, k)))
        _ =>
          raise DatalogError::type_mismatch(
            "`iv_hi_ge` expects (Interval, Int)",
          )
      }
    }
    "iv_contains" => {
      let a = args.unsafe_get(0)
      match (is_interval_vid(a), vt.as_int(args.unsafe_get(1))) {
        (true, Some(x)) =>
          Val(ValTable::intern_bool(vt.interval_contains(a, x)))
        _ =>
          raise DatalogError::type_mismatch(
            "`iv_contains` expects (Interval, Int)",
          )
      }
    }
    "iv_add" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if !is_interval_vid(a) || !is_interval_vid(b) {
        raise DatalogError::type_mismatch(
          "`iv_add` expects (Interval, Interval)",
        )
      }
      Val(vt.interval_add(a, b))
    }
    "iv_sub" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if !is_interval_vid(a) || !is_interval_vid(b) {
        raise DatalogError::type_mismatch(
          "`iv_sub` expects (Interval, Interval)",
        )
      }
      Val(vt.interval_sub(a, b))
    }
    "iv_mul" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if !is_interval_vid(a) || !is_interval_vid(b) {
        raise DatalogError::type_mismatch(
          "`iv_mul` expects (Interval, Interval)",
        )
      }
      Val(vt.interval_mul(a, b))
    }
    "union" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if a.tag() != TAG_SET || b.tag() != TAG_SET {
        raise DatalogError::type_mismatch("`union` expects (Set, Set)")
      }
      Val(vt.set_union(a, b))
    }
    "intersect" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if a.tag() != TAG_SET || b.tag() != TAG_SET {
        raise DatalogError::type_mismatch("`intersect` expects (Set, Set)")
      }
      Val(vt.set_intersect(a, b))
    }
    "diff" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if a.tag() != TAG_SET || b.tag() != TAG_SET {
        raise DatalogError::type_mismatch("`diff` expects (Set, Set)")
      }
      Val(vt.set_diff(a, b))
    }
    "is_subset" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if a.tag() != TAG_SET || b.tag() != TAG_SET {
        raise DatalogError::type_mismatch("`is_subset` expects (Set, Set)")
      }
      Val(ValTable::intern_bool(vt.set_is_subset(a, b)))
    }
    "size" => {
      let a = args.unsafe_get(0)
      if a.tag() != TAG_SET {
        raise DatalogError::type_mismatch("`size` expects Set")
      }
      Val(vt.intern_int(vt.set_len(a).to_int64()))
    }
    "is_top" => Val(ValTable::intern_bool(args.unsafe_get(0) == val_top))
    "flat" => Val(args.unsafe_get(0))
    "flat_unwrap" => {
      let a = args.unsafe_get(0)
      if a == val_top {
        Skip
      } else {
        Val(a)
      }
    }
    "flat_add" | "flat_sub" | "flat_mul" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      let ta = a.tag()
      let tb = b.tag()
      // Validate BOTH operands BEFORE zero absorption (`flat_mul("oops", 0)` MUST raise TypeMismatch)
      let a_ok = a == val_top ||
        ta == TAG_INLINE_INT ||
        ta == TAG_BIG_INT ||
        ta == TAG_FLOAT
      let b_ok = b == val_top ||
        tb == TAG_INLINE_INT ||
        tb == TAG_BIG_INT ||
        tb == TAG_FLOAT
      if !a_ok || !b_ok {
        raise DatalogError::type_mismatch("`\{name}` expects numeric or Top")
      }
      if name == "flat_mul" {
        if a == val_top {
          match vt.as_int(b) {
            Some(0L) => return Val(pack_inline_int(0L))
            _ =>
              match vt.as_float(b) {
                Some(d) if d == 0.0 => return Val(vt.intern_float(0.0))
                _ => ()
              }
          }
        } else if b == val_top {
          match vt.as_int(a) {
            Some(0L) => return Val(pack_inline_int(0L))
            _ =>
              match vt.as_float(a) {
                Some(d) if d == 0.0 => return Val(vt.intern_float(0.0))
                _ => ()
              }
          }
        }
      }
      if a == val_top || b == val_top {
        return Val(val_top)
      }
      match (vt.as_int(a), vt.as_int(b)) {
        (Some(x), Some(y)) =>
          match name {
            "flat_add" => Val(vt.intern_int(checked_add_i64(x, y)))
            "flat_sub" => Val(vt.intern_int(checked_sub_i64(x, y)))
            _ => Val(vt.intern_int(checked_mul_i64(x, y)))
          }
        _ =>
          match (vt.as_float(a), vt.as_float(b)) {
            (Some(x), Some(y)) =>
              match name {
                "flat_add" => Val(vt.intern_float(checked_add_f64(x, y)))
                "flat_sub" => Val(vt.intern_float(checked_sub_f64(x, y)))
                _ => Val(vt.intern_float(checked_mul_f64(x, y)))
              }
            _ =>
              raise DatalogError::type_mismatch(
                "`\{name}` cannot mix Int and Float",
              )
          }
      }
    }
    "to_float" =>
      match vt.as_int(args.unsafe_get(0)) {
        Some(i) => Val(vt.intern_float(canon_float(i.to_double())))
        None => raise DatalogError::type_mismatch("`to_float` expects Int")
      }
    "to_int" =>
      match vt.as_float(args.unsafe_get(0)) {
        Some(d) => Val(vt.intern_int(checked_double_to_int64(d)))
        None => raise DatalogError::type_mismatch("`to_int` expects Float")
      }
    "abs" => {
      let a = args.unsafe_get(0)
      match vt.as_int(a) {
        Some(i) =>
          Val(vt.intern_int(if i < 0L { checked_neg_i64(i) } else { i }))
        None =>
          match vt.as_float(a) {
            Some(d) =>
              Val(vt.intern_float(canon_float(if d < 0.0 { -d } else { d })))
            None => raise DatalogError::type_mismatch("`abs` expects numeric")
          }
      }
    }
    "min_val" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      match (vt.as_int(a), vt.as_int(b)) {
        (Some(x), Some(y)) => Val(if x < y { a } else { b })
        _ =>
          match (vt.as_float(a), vt.as_float(b)) {
            (Some(x), Some(y)) => Val(if x < y { a } else { b })
            _ =>
              raise DatalogError::type_mismatch(
                "`min_val` expects matching numerics",
              )
          }
      }
    }
    "max_val" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      match (vt.as_int(a), vt.as_int(b)) {
        (Some(x), Some(y)) => Val(if x > y { a } else { b })
        _ =>
          match (vt.as_float(a), vt.as_float(b)) {
            (Some(x), Some(y)) => Val(if x > y { a } else { b })
            _ =>
              raise DatalogError::type_mismatch(
                "`max_val` expects matching numerics",
              )
          }
      }
    }
    "str_len" =>
      match vt.as_str(args.unsafe_get(0)) {
        Some(s) => Val(vt.intern_int(s.length().to_int64()))
        None => raise DatalogError::type_mismatch("`str_len` expects Str")
      }
    "str_concat" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if a.tag() != TAG_STR || b.tag() != TAG_STR {
        raise DatalogError::type_mismatch("`str_concat` expects (Str, Str)")
      }
      Val(vt.concat_str(a, b))
    }
    "str_contains" =>
      match (vt.as_str(args.unsafe_get(0)), vt.as_str(args.unsafe_get(1))) {
        (Some(a), Some(b)) => Val(ValTable::intern_bool(a.contains(b)))
        _ =>
          raise DatalogError::type_mismatch("`str_contains` expects (Str, Str)")
      }
    "str_starts_with" =>
      match (vt.as_str(args.unsafe_get(0)), vt.as_str(args.unsafe_get(1))) {
        (Some(a), Some(b)) => Val(ValTable::intern_bool(a.has_prefix(b)))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_starts_with` expects (Str, Str)",
          )
      }
    "str_ends_with" =>
      match (vt.as_str(args.unsafe_get(0)), vt.as_str(args.unsafe_get(1))) {
        (Some(a), Some(b)) => Val(ValTable::intern_bool(a.has_suffix(b)))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_ends_with` expects (Str, Str)",
          )
      }
    "str_lower" => {
      let a = args.unsafe_get(0)
      if a.tag() != TAG_STR {
        raise DatalogError::type_mismatch("`str_lower` expects Str")
      }
      Val(vt.str_ascii_case(a, false))
    }
    "str_upper" => {
      let a = args.unsafe_get(0)
      if a.tag() != TAG_STR {
        raise DatalogError::type_mismatch("`str_upper` expects Str")
      }
      Val(vt.str_ascii_case(a, true))
    }
    "str_trim" => {
      let a = args.unsafe_get(0)
      if a.tag() != TAG_STR {
        raise DatalogError::type_mismatch("`str_trim` expects Str")
      }
      Val(vt.str_trim_ascii(a))
    }
    "str_index_of" =>
      match (vt.as_str(args.unsafe_get(0)), vt.as_str(args.unsafe_get(1))) {
        (Some(a), Some(b)) => {
          let idx : Int64 = if b.length() == 0 {
            0L
          } else {
            match a.find(b) {
              Some(p) => p.to_int64()
              None => -1L
            }
          }
          Val(vt.intern_int(idx))
        }
        _ =>
          raise DatalogError::type_mismatch(
            "`str_index_of` expects (Str, Str)",
          )
      }
    "str_last_index_of" =>
      match (vt.as_str(args.unsafe_get(0)), vt.as_str(args.unsafe_get(1))) {
        (Some(a), Some(b)) => {
          let idx : Int64 = if b.length() == 0 {
            a.length().to_int64()
          } else {
            match a.rev_find(b) {
              Some(p) => p.to_int64()
              None => -1L
            }
          }
          Val(vt.intern_int(idx))
        }
        _ =>
          raise DatalogError::type_mismatch(
            "`str_last_index_of` expects (Str, Str)",
          )
      }
    "str_slice" => {
      let a = args.unsafe_get(0)
      match
        (
          a.tag() == TAG_STR,
          vt.as_int(args.unsafe_get(1)),
          vt.as_int(args.unsafe_get(2)),
        ) {
        (true, Some(st), Some(en)) => Val(vt.str_slice_utf16(a, st, en))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_slice` expects (Str, Int, Int)",
          )
      }
    }
    "str_split_set" => {
      let a = args.unsafe_get(0)
      let b = args.unsafe_get(1)
      if a.tag() != TAG_STR || b.tag() != TAG_STR {
        raise DatalogError::type_mismatch("`str_split_set` expects (Str, Str)")
      }
      Val(vt.str_split_set(a, b))
    }
    "to_str" => Val(vt.val_to_str(args.unsafe_get(0)))
    "parse_int" =>
      match vt.as_str(args.unsafe_get(0)) {
        Some(s) =>
          match parse_int64_ascii(s) {
            Some(i) => Val(vt.intern_int(i))
            None => Skip
          }
        None => raise DatalogError::type_mismatch("`parse_int` expects Str")
      }
    _ =>
      match custom_fns.get(name) {
        Some(entry) => {
          let pub_args : Array[Value] = Array(capacity=args.length())
          for i = 0; i < args.length(); i = i + 1 {
            pub_args.push(vt.materialize_checked(args.unsafe_get(i)))
          }
          Val(vt.intern_value((entry.func)(pub_args)))
        }
        None =>
          raise DatalogError::make(
            UnknownFunction,
            "unknown function `\{name}`",
          )
      }
  }
}

///|
/// Validates that runtime `ValId` matches a declared column type.
fn check_valid_col_type(
  ty : ColType,
  vid : ValId,
  rel_name : String,
) -> Unit raise DatalogError {
  let ok = match ty {
    Any => true
    Int => {
      let t = vid.tag()
      t == TAG_INLINE_INT || t == TAG_BIG_INT
    }
    Float => vid.tag() == TAG_FLOAT
    Bool => vid == val_true || vid == val_false
    Str => vid.tag() == TAG_STR
    Set => vid.tag() == TAG_SET
    Interval => is_interval_vid(vid)
  }
  if !ok {
    raise DatalogError::type_mismatch(
      "runtime column type mismatch in `\{rel_name}`",
    )
  }
}

///|
fn check_valid_lattice_type(
  kind : LatticeKind,
  vid : ValId,
  rel_name : String,
) -> Unit raise DatalogError {
  let ok = match kind {
    MinInt | MaxInt => {
      let t = vid.tag()
      t == TAG_INLINE_INT || t == TAG_BIG_INT
    }
    MinFloat | MaxFloat => vid.tag() == TAG_FLOAT
    BoolOr | BoolAnd => vid == val_true || vid == val_false
    SetUnion => vid.tag() == TAG_SET
    Interval => is_interval_vid(vid)
    Flat(inner) =>
      if vid == val_top {
        true
      } else {
        check_valid_col_type(inner, vid, rel_name)
        true
      }
    Custom(_) => true
  }
  if !ok {
    raise DatalogError::type_mismatch(
      "runtime lattice value type mismatch in `\{rel_name}`",
    )
  }
}

///|
/// Joins two non-bottom `ValId`s under `kind` (zero boxing for all 9 built-in lattices).
fn lattice_join_vid(
  kind : LatticeKind,
  a : ValId,
  b : ValId,
  vt : ValTable,
  custom_lattices : CustomLatticeRegistry,
) -> ValId raise DatalogError {
  if a == b {
    return a
  }
  match kind {
    MinInt =>
      match (vt.as_int(a), vt.as_int(b)) {
        (Some(x), Some(y)) => if x < y { a } else { b }
        _ => raise DatalogError::type_mismatch("Min<Int> expects Int")
      }
    MaxInt =>
      match (vt.as_int(a), vt.as_int(b)) {
        (Some(x), Some(y)) => if x > y { a } else { b }
        _ => raise DatalogError::type_mismatch("Max<Int> expects Int")
      }
    MinFloat =>
      match (vt.as_float(a), vt.as_float(b)) {
        (Some(x), Some(y)) => if x < y { a } else { b }
        _ => raise DatalogError::type_mismatch("Min<Float> expects Float")
      }
    MaxFloat =>
      match (vt.as_float(a), vt.as_float(b)) {
        (Some(x), Some(y)) => if x > y { a } else { b }
        _ => raise DatalogError::type_mismatch("Max<Float> expects Float")
      }
    BoolOr => if a == val_true || b == val_true { val_true } else { val_false }
    BoolAnd =>
      if a == val_false || b == val_false {
        val_false
      } else {
        val_true
      }
    SetUnion => vt.set_union(a, b)
    Flat(_) => val_top // since a != b!
    Interval => vt.interval_join(a, b)
    Custom(name) =>
      match custom_lattices.get(name) {
        Some(ops) => {
          let va = vt.materialize_checked(a)
          let vb = vt.materialize_checked(b)
          vt.intern_value((ops.join)(va, vb))
        }
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
  }
}

///|
fn lattice_leq_vid(
  kind : LatticeKind,
  a : ValId,
  b : ValId,
  vt : ValTable,
  custom_lattices : CustomLatticeRegistry,
) -> Bool raise DatalogError {
  if a == b {
    return true
  }
  match kind {
    SetUnion => vt.set_is_subset(a, b)
    Interval => vt.interval_is_subset(a, b)
    Custom(name) =>
      match custom_lattices.get(name) {
        Some(ops) =>
          match ops.leq {
            Some(f) => f(vt.materialize_checked(a), vt.materialize_checked(b))
            None => lattice_join_vid(kind, a, b, vt, custom_lattices) == b
          }
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
    _ => lattice_join_vid(kind, a, b, vt, custom_lattices) == b
  }
}

///|
/// Widens `(old, joined)` (ALWAYS passing `joined = join(old, pending)`!) and
/// checks extensiveness (`old <= w && joined <= w`) on custom `widen`.
fn lattice_widen_vid(
  kind : LatticeKind,
  old : ValId,
  joined : ValId,
  vt : ValTable,
  custom_lattices : CustomLatticeRegistry,
  widen_thresholds : FixedArray[Int64],
) -> ValId raise DatalogError {
  match kind {
    Interval => vt.interval_widen_thresholds(old, joined, widen_thresholds)
    Custom(name) =>
      match custom_lattices.get(name) {
        Some(ops) =>
          match ops.widen {
            Some(wf) => {
              let w = vt.intern_value(
                wf(vt.materialize_checked(old), vt.materialize_checked(joined)),
              )
              if !lattice_leq_vid(kind, old, w, vt, custom_lattices) ||
                !lattice_leq_vid(kind, joined, w, vt, custom_lattices) {
                raise DatalogError::make(
                  InvalidLatticeResult,
                  "custom widen for `\{name}` is not extensive",
                )
              }
              w
            }
            None => joined
          }
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
    _ => joined
  }
}

///|
/// Narrows `(old, rhs)` (with `rhs <= old`) for built-in `Interval` (bounded
/// descending `old.meet(rhs)`) or custom `narrow`, validating the sandwich law
/// `rhs <= n && n <= old` at runtime on custom callbacks.
fn lattice_narrow_vid(
  kind : LatticeKind,
  old : ValId,
  rhs : ValId,
  vt : ValTable,
  custom_lattices : CustomLatticeRegistry,
) -> ValId raise DatalogError {
  match kind {
    Interval => vt.interval_narrow(old, rhs)
    Custom(name) =>
      match custom_lattices.get(name) {
        Some(ops) =>
          match ops.narrow {
            Some(nf) => {
              let n = vt.intern_value(
                nf(vt.materialize_checked(old), vt.materialize_checked(rhs)),
              )
              if !lattice_leq_vid(kind, rhs, n, vt, custom_lattices) ||
                !lattice_leq_vid(kind, n, old, vt, custom_lattices) {
                raise DatalogError::make(
                  InvalidLatticeResult,
                  "custom narrow for `\{name}` violates sandwich law `rhs <= narrow(old, rhs) <= old`",
                )
              }
              n
            }
            None => old
          }
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
    _ => old
  }
}
