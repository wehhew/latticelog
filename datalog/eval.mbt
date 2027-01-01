///|
/// Registry of user-defined custom lattices backed by `Map[String, Int32]` +
/// `Array[LatticeOps]` (avoiding `Map[String, LatticeOps]` monomorphization).
priv struct CustomLatticeRegistry {
  idx : Map[String, Int32]
  ops : Array[LatticeOps]
}

///|
fn CustomLatticeRegistry::new() -> CustomLatticeRegistry {
  { idx: Map([]), ops: [], }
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
  { idx, ops: self.ops.copy(), }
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
  { idx: Map([]), entries: [], }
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
  let entry : CustomFnEntry = { arity, is_monotone, func, }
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
  { idx, entries: self.entries.copy(), }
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
  pc_tids : Array[Int32]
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
    pc_tids: [],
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
  self.pc_tids.clear()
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
/// then folds each group strictly on demand into flat unboxed `ValId` storage
/// (`val_bottom` = uncomputed, `val_skip` = empty Min/Max, other = cached result;
/// `matched_count` is read directly from `group_tids[gid].length()` / `ungrouped_tids.length()`).
priv struct LazyGroupCache {
  mut partitioned : Bool
  group_keys : Array[FixedArray[ValId]]
  group_tids : Array[Array[Int32]]
  group_res_val : Array[ValId]
  mut slots : FixedArray[Int32]
  mut mask : Int32
  ungrouped_tids : Array[Int32]
  mut ungrouped_val : ValId
}

///|
fn new_lazy_group_cache() -> LazyGroupCache {
  {
    partitioned: false,
    group_keys: [],
    group_tids: [],
    group_res_val: [],
    slots: [],
    mask: -1,
    ungrouped_tids: [],
    ungrouped_val: val_bottom,
  }
}

///|
fn LazyGroupCache::clear(self : LazyGroupCache) -> Unit {
  self.partitioned = false
  self.group_keys.clear()
  self.group_tids.clear()
  self.group_res_val.clear()
  self.slots = []
  self.mask = -1
  self.ungrouped_tids.clear()
  self.ungrouped_val = val_bottom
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
    group_res_val: self.group_res_val.copy(),
    slots: self.slots.copy(),
    mask: self.mask,
    ungrouped_tids: self.ungrouped_tids.copy(),
    ungrouped_val: self.ungrouped_val,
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
      self.group_res_val.push(val_bottom)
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
  eq_checks : FixedArray[Int32],
  intra_eq : FixedArray[Int32],
) -> Bool {
  for i = 0; i < eq_checks.length(); i = i + 2 {
    let col = eq_checks.unsafe_get(i)
    let reg = eq_checks.unsafe_get(i + 1)
    if tbl.cols.unsafe_get(col).get(tid) != regs.unsafe_get(reg) {
      return false
    }
  }
  for i = 0; i < intra_eq.length(); i = i + 2 {
    let c1 = intra_eq.unsafe_get(i)
    let c2 = intra_eq.unsafe_get(i + 1)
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
  binds : FixedArray[Int32],
) -> Unit {
  for i = 0; i < binds.length(); i = i + 2 {
    let col = binds.unsafe_get(i)
    let reg = binds.unsafe_get(i + 1)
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
) -> ValId raise DatalogError {
  let cnt = tids.length()
  match op {
    Count => vt.intern_int(cnt.to_int64())
    CountDistinct => {
      if cnt == 1 {
        return pack_inline_int(1L)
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
      vt.intern_int(distinct.to_int64())
    }
    CollectSet => {
      let col = tbl.cols.unsafe_get(col_idx)
      if cnt == 1 {
        return vt.intern_sorted_set([col.get(tids[0])])
      }
      let vals : Array[ValId] = Array(capacity=cnt)
      for i = 0; i < cnt; i = i + 1 {
        vals.push(col.get(tids[i]))
      }
      sort_dedup_valids_inplace(vals)
      vt.intern_sorted_set(vals)
    }
    Sum => {
      let col = tbl.cols.unsafe_get(col_idx)
      let mut all_int = true
      for i = 0; i < cnt; i = i + 1 {
        if !col.get(tids[i]).is_int() {
          all_int = false
          break
        }
      }
      if all_int {
        let acc = new_int128_acc()
        for i = 0; i < cnt; i = i + 1 {
          acc.add(vt.int_val_unchecked(col.get(tids[i])))
        }
        return vt.intern_int(acc.to_i64())
      }
      // Sort by canonical logical primary-key order before Float left-fold / mixed check
      let memo = SetSortMemo::new()
      tids.sort_by((a, b) => tbl.compare_keys(vt, a, b, memo))
      if col.get(tids[0]).is_float() {
        let mut acc = 0.0
        for i = 0; i < cnt; i = i + 1 {
          let v = col.get(tids[i])
          if v.is_float() {
            acc = canon_float(acc + vt.float_val_unchecked(v))
          } else {
            raise DatalogError::type_mismatch("mixed/non-Float in `agg sum`")
          }
        }
        vt.intern_float(acc)
      } else {
        raise DatalogError::type_mismatch("mixed/non-numeric in `agg sum`")
      }
    }
    Min | Max => {
      let col = tbl.cols.unsafe_get(col_idx)
      let mut all_int = true
      for i = 0; i < cnt; i = i + 1 {
        if !col.get(tids[i]).is_int() {
          all_int = false
          break
        }
      }
      if all_int {
        let mut best = vt.int_val_unchecked(col.get(tids[0]))
        for i = 1; i < cnt; i = i + 1 {
          let x = vt.int_val_unchecked(col.get(tids[i]))
          if (op == Min && x < best) || (op == Max && x > best) {
            best = x
          }
        }
        return vt.intern_int(best)
      }
      let memo = SetSortMemo::new()
      tids.sort_by((a, b) => tbl.compare_keys(vt, a, b, memo))
      let first = col.get(tids[0])
      if first.is_float() {
        let mut best = vt.float_val_unchecked(first)
        for i = 1; i < cnt; i = i + 1 {
          let v = col.get(tids[i])
          if v.is_float() {
            let x = vt.float_val_unchecked(v)
            if (op == Min && x < best) || (op == Max && x > best) {
              best = x
            }
          } else {
            raise DatalogError::type_mismatch(
              "mixed/non-Float in `agg min/max`",
            )
          }
        }
        vt.intern_float(best)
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
) -> ValId raise DatalogError {
  match op {
    Count | CountDistinct => pack_inline_int(0L)
    CollectSet => val_empty_set
    Min | Max => val_skip
    Sum => {
      let is_flt = static_ty == Float ||
        (
          static_ty == Any &&
          agg_col_outer_reg >= 0 &&
          regs.unsafe_get(agg_col_outer_reg).is_float()
        )
      if is_flt {
        vt.intern_float(0.0)
      } else {
        pack_inline_int(0L)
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
  eq_checks : FixedArray[Int32],
  intra_eq : FixedArray[Int32],
  regs : FixedArray[ValId],
  vt : ValTable,
  max_index_entries : Int32,
  agg_counts : FixedArray[Int32],
  agg_idx : Int32,
  join_budget : JoinBudget,
) -> ValId raise DatalogError {
  if !cache.partitioned {
    if group_cols.length() == 0 {
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        join_budget.charge(1L)
        if check_row_predicates(tbl, tid, regs, eq_checks, intra_eq) {
          cache.ungrouped_tids.push(tid)
        }
      }
    } else {
      for tid = 0; tid < tbl.len; tid = tid + 1 {
        join_budget.charge(1L)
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
  join_budget.charge(1L)
  if group_cols.length() == 0 {
    agg_counts.unsafe_set(agg_idx, cache.ungrouped_tids.length())
    if cache.ungrouped_val != val_bottom {
      return cache.ungrouped_val
    }
    let r = if cache.ungrouped_tids.length() == 0 {
      eval_agg_empty(op, static_ty, agg_col_outer_reg, regs, vt)
    } else {
      join_budget.charge(cache.ungrouped_tids.length().to_int64())
      eval_agg_fold_group(tbl, cache.ungrouped_tids, op, col_idx, vt)
    }
    cache.ungrouped_val = r
    return r
  }
  let gid = cache.find_group_regs(regs, group_regs)
  if gid < 0 {
    agg_counts.unsafe_set(agg_idx, 0)
    return eval_agg_empty(op, static_ty, agg_col_outer_reg, regs, vt)
  }
  let tids = cache.group_tids[gid]
  agg_counts.unsafe_set(agg_idx, tids.length())
  let cached = cache.group_res_val[gid]
  if cached != val_bottom {
    return cached
  }
  join_budget.charge(tids.length().to_int64())
  let r = eval_agg_fold_group(tbl, tids, op, col_idx, vt)
  cache.group_res_val[gid] = r
  r
}

///|
/// Evaluates a `CompiledExpr` over `regs` and `vt` with Kleene 3VL `val_skip`
/// semantics, 4-target checked arithmetic, and unboxed 0-3-arg `BuiltinOp` dispatch.
fn eval_compiled_expr(
  expr : CompiledExpr,
  regs : FixedArray[ValId],
  vt : ValTable,
  custom_fns : CustomFnRegistry,
) -> ValId raise DatalogError {
  match expr {
    Const(vid) => vid
    Reg(r) => regs.unsafe_get(r)
    SetLit(elems) => {
      let n = elems.length()
      if n == 0 {
        return val_empty_set
      }
      let ids : Array[ValId] = Array(capacity=n)
      for i = 0; i < n; i = i + 1 {
        let v = eval_compiled_expr(elems.unsafe_get(i), regs, vt, custom_fns)
        if v == val_skip {
          return val_skip
        }
        ids.push(v)
      }
      vt.intern_set(ids)
    }
    Unary(Neg, inner) => {
      let v = eval_compiled_expr(inner, regs, vt, custom_fns)
      if v == val_skip {
        val_skip
      } else if v.is_int() {
        vt.intern_int(checked_neg_i64(vt.int_val_unchecked(v)))
      } else if v.is_float() {
        vt.intern_float(canon_float(-vt.float_val_unchecked(v)))
      } else {
        raise DatalogError::type_mismatch("unary `-` expects numeric")
      }
    }
    Unary(Not, inner) => {
      let v = eval_compiled_expr(inner, regs, vt, custom_fns)
      if v == val_skip {
        val_skip
      } else if v == val_true {
        val_false
      } else if v == val_false {
        val_true
      } else {
        raise DatalogError::type_mismatch("unary `!` expects Bool")
      }
    }
    Binary(And, l, r) => {
      // Kleene 3VL with left-to-right short-circuit
      let lv = eval_compiled_expr(l, regs, vt, custom_fns)
      if lv == val_false {
        val_false
      } else if lv == val_true {
        let rv = eval_compiled_expr(r, regs, vt, custom_fns)
        if rv == val_skip || rv == val_true || rv == val_false {
          rv
        } else {
          raise DatalogError::type_mismatch("`&&` expects Bool")
        }
      } else if lv == val_skip {
        let rv = eval_compiled_expr(r, regs, vt, custom_fns)
        if rv == val_false {
          val_false
        } else if rv == val_true || rv == val_skip {
          val_skip
        } else {
          raise DatalogError::type_mismatch("`&&` expects Bool")
        }
      } else {
        raise DatalogError::type_mismatch("`&&` expects Bool")
      }
    }
    Binary(Or, l, r) => {
      // Kleene 3VL with left-to-right short-circuit
      let lv = eval_compiled_expr(l, regs, vt, custom_fns)
      if lv == val_true {
        val_true
      } else if lv == val_false {
        let rv = eval_compiled_expr(r, regs, vt, custom_fns)
        if rv == val_skip || rv == val_true || rv == val_false {
          rv
        } else {
          raise DatalogError::type_mismatch("`||` expects Bool")
        }
      } else if lv == val_skip {
        let rv = eval_compiled_expr(r, regs, vt, custom_fns)
        if rv == val_true {
          val_true
        } else if rv == val_false || rv == val_skip {
          val_skip
        } else {
          raise DatalogError::type_mismatch("`||` expects Bool")
        }
      } else {
        raise DatalogError::type_mismatch("`||` expects Bool")
      }
    }
    Binary(op, l, r) => {
      let lv = eval_compiled_expr(l, regs, vt, custom_fns)
      if lv == val_skip {
        return val_skip
      }
      let rv = eval_compiled_expr(r, regs, vt, custom_fns)
      if rv == val_skip {
        return val_skip
      }
      match op {
        Eq => ValTable::intern_bool(lv == rv)
        Ne => ValTable::intern_bool(lv != rv)
        Lt | Le | Gt | Ge => {
          let cmp = if (lv.0 | rv.0) < 0x2000_0000U {
            (lv.0 << 3)
            .reinterpret_as_int()
            .compare((rv.0 << 3).reinterpret_as_int())
          } else if lv.is_int() && rv.is_int() {
            vt.int_val_unchecked(lv).compare(vt.int_val_unchecked(rv))
          } else if lv.is_float() && rv.is_float() {
            vt.float_val_unchecked(lv).total_compare(vt.float_val_unchecked(rv))
          } else if lv.is_str() && rv.is_str() {
            vt.str_val_unchecked(lv).lexical_compare(vt.str_val_unchecked(rv))
          } else {
            raise DatalogError::type_mismatch(
              "ordered comparison expects matching Int, Float, or Str",
            )
          }
          let ok = match op {
            Lt => cmp < 0
            Le => cmp <= 0
            Gt => cmp > 0
            Ge => cmp >= 0
            _ => false
          }
          ValTable::intern_bool(ok)
        }
        In =>
          if rv.tag() == TAG_SET {
            ValTable::intern_bool(vt.set_contains(rv, lv))
          } else {
            raise DatalogError::type_mismatch("`in` expects Set")
          }
        NotIn =>
          if rv.tag() == TAG_SET {
            ValTable::intern_bool(!vt.set_contains(rv, lv))
          } else {
            raise DatalogError::type_mismatch("`not in` expects Set")
          }
        Add | Sub | Mul | Div => eval_num_binop(op, lv, rv, vt)
        Mod =>
          if lv.is_int() && rv.is_int() {
            vt.intern_int(
              checked_mod_i64(
                vt.int_val_unchecked(lv),
                vt.int_val_unchecked(rv),
              ),
            )
          } else {
            raise DatalogError::type_mismatch("`%` expects Int")
          }
        _ => abort("unreachable")
      }
    }
    Builtin0(op) => eval_builtin0(op)
    Builtin1(op, a0) => {
      let v0 = eval_compiled_expr(a0, regs, vt, custom_fns)
      if v0 == val_skip {
        val_skip
      } else {
        eval_builtin1(op, v0, vt)
      }
    }
    Builtin2(op, a0, a1) => {
      let v0 = eval_compiled_expr(a0, regs, vt, custom_fns)
      if v0 == val_skip {
        return val_skip
      }
      let v1 = eval_compiled_expr(a1, regs, vt, custom_fns)
      if v1 == val_skip {
        return val_skip
      }
      eval_builtin2(op, v0, v1, vt)
    }
    Builtin3(op, a0, a1, a2) => {
      let v0 = eval_compiled_expr(a0, regs, vt, custom_fns)
      if v0 == val_skip {
        return val_skip
      }
      let v1 = eval_compiled_expr(a1, regs, vt, custom_fns)
      if v1 == val_skip {
        return val_skip
      }
      let v2 = eval_compiled_expr(a2, regs, vt, custom_fns)
      if v2 == val_skip {
        return val_skip
      }
      eval_builtin3(op, v0, v1, v2, vt)
    }
    CallCustom(name, args) => {
      let n = args.length()
      let vals = FixedArray::make(n, val_bottom)
      for i = 0; i < n; i = i + 1 {
        let v = eval_compiled_expr(args.unsafe_get(i), regs, vt, custom_fns)
        if v == val_skip {
          return val_skip
        }
        vals.unsafe_set(i, v)
      }
      eval_custom_call(name, vals, vt, custom_fns)
    }
  }
}

///|
fn eval_num_binop(
  op : BinOp,
  lv : ValId,
  rv : ValId,
  vt : ValTable,
) -> ValId raise DatalogError {
  if lv.is_int() && rv.is_int() {
    let a = vt.int_val_unchecked(lv)
    let b = vt.int_val_unchecked(rv)
    let r = match op {
      Add => checked_add_i64(a, b)
      Sub => checked_sub_i64(a, b)
      Mul => checked_mul_i64(a, b)
      _ => checked_div_i64(a, b)
    }
    vt.intern_int(r)
  } else if lv.is_float() && rv.is_float() {
    let a = vt.float_val_unchecked(lv)
    let b = vt.float_val_unchecked(rv)
    let r = match op {
      Add => checked_add_f64(a, b)
      Sub => checked_sub_f64(a, b)
      Mul => checked_mul_f64(a, b)
      _ => checked_div_f64(a, b)
    }
    vt.intern_float(r)
  } else {
    let sym = match op {
      Add => "+"
      Sub => "-"
      Mul => "*"
      _ => "/"
    }
    raise DatalogError::type_mismatch("`\{sym}` type mismatch")
  }
}

///|
fn is_interval_vid(id : ValId) -> Bool {
  id == val_interval_empty || id.tag() == TAG_INTERVAL
}

///|
fn err_expects_op(op : BuiltinOp, expected : String) -> DatalogError {
  DatalogError::type_mismatch("`\{builtin_op_name(op)}` expects \{expected}")
}

///|
fn eval_minmax(
  a : ValId,
  b : ValId,
  vt : ValTable,
  is_max : Bool,
  op : BuiltinOp,
) -> ValId raise DatalogError {
  if a.is_int() && b.is_int() {
    let x = vt.int_val_unchecked(a)
    let y = vt.int_val_unchecked(b)
    if is_max {
      if x > y {
        a
      } else {
        b
      }
    } else if x < y {
      a
    } else {
      b
    }
  } else if a.is_float() && b.is_float() {
    let x = vt.float_val_unchecked(a)
    let y = vt.float_val_unchecked(b)
    if is_max {
      if x > y {
        a
      } else {
        b
      }
    } else if x < y {
      a
    } else {
      b
    }
  } else {
    raise err_expects_op(op, "matching numerics")
  }
}

///|
fn eval_flat_arith(
  op : BuiltinOp,
  a : ValId,
  b : ValId,
  vt : ValTable,
) -> ValId raise DatalogError {
  // Validate BOTH operands BEFORE zero absorption (`flat_mul("oops", 0)` MUST raise TypeMismatch)
  let a_ok = a == val_top || a.is_int() || a.is_float()
  let b_ok = b == val_top || b.is_int() || b.is_float()
  if !a_ok || !b_ok {
    raise err_expects_op(op, "numeric or Top")
  }
  if op == FlatMul && (a == val_top || b == val_top) {
    let other = if a == val_top { b } else { a }
    if other.is_int() && vt.int_val_unchecked(other) == 0L {
      return pack_inline_int(0L)
    }
    if other.is_float() && vt.float_val_unchecked(other) == 0.0 {
      return vt.intern_float(0.0)
    }
  }
  if a == val_top || b == val_top {
    return val_top
  }
  if a.is_int() && b.is_int() {
    let x = vt.int_val_unchecked(a)
    let y = vt.int_val_unchecked(b)
    match op {
      FlatAdd => vt.intern_int(checked_add_i64(x, y))
      FlatSub => vt.intern_int(checked_sub_i64(x, y))
      _ => vt.intern_int(checked_mul_i64(x, y))
    }
  } else if a.is_float() && b.is_float() {
    let x = vt.float_val_unchecked(a)
    let y = vt.float_val_unchecked(b)
    match op {
      FlatAdd => vt.intern_float(checked_add_f64(x, y))
      FlatSub => vt.intern_float(checked_sub_f64(x, y))
      _ => vt.intern_float(checked_mul_f64(x, y))
    }
  } else {
    raise DatalogError::type_mismatch(
      "`\{builtin_op_name(op)}` cannot mix Int and Float",
    )
  }
}

///|
fn eval_builtin0(op : BuiltinOp) -> ValId {
  match op {
    IvEmpty => val_interval_empty
    IvTop => val_interval_top
    _ => abort("unreachable 0-arg builtin")
  }
}

///|
fn eval_builtin1(
  op : BuiltinOp,
  a : ValId,
  vt : ValTable,
) -> ValId raise DatalogError {
  match op {
    IvPoint | IvLe | IvGe | IvLt | IvGt | ToFloat => {
      if !a.is_int() {
        raise err_expects_op(op, "Int")
      }
      let k = vt.int_val_unchecked(a)
      match op {
        IvPoint => vt.intern_interval_raw(b'\x00', k, k)
        IvLe => vt.intern_interval_raw(IV_FLAG_LO_NEG_INF, 0L, k)
        IvGe => vt.intern_interval_raw(IV_FLAG_HI_POS_INF, k, 0L)
        IvLt =>
          if k == @int64.MIN_VALUE {
            val_interval_empty
          } else {
            vt.intern_interval_raw(IV_FLAG_LO_NEG_INF, 0L, k - 1L)
          }
        IvGt =>
          if k == @int64.MAX_VALUE {
            val_interval_empty
          } else {
            vt.intern_interval_raw(IV_FLAG_HI_POS_INF, k + 1L, 0L)
          }
        _ => vt.intern_float(canon_float(k.to_double()))
      }
    }
    IvIsEmpty | IvNotEmpty | IvIsBounded | IvLo | IvHi => {
      if !is_interval_vid(a) {
        raise err_expects_op(op, "Interval")
      }
      match op {
        IvIsEmpty => ValTable::intern_bool(ValTable::interval_is_empty(a))
        IvNotEmpty => ValTable::intern_bool(ValTable::interval_not_empty(a))
        IvIsBounded => ValTable::intern_bool(vt.interval_is_bounded(a))
        IvLo =>
          if a == val_interval_empty || vt.iv_lo_is_neg_inf(a) {
            val_skip
          } else {
            vt.intern_int(vt.iv_lo_unchecked(a))
          }
        _ =>
          if a == val_interval_empty || vt.iv_hi_is_pos_inf(a) {
            val_skip
          } else {
            vt.intern_int(vt.iv_hi_unchecked(a))
          }
      }
    }
    Size => {
      if a.tag() != TAG_SET {
        raise err_expects_op(op, "Set")
      }
      vt.intern_int(vt.set_len(a).to_int64())
    }
    IsTop => ValTable::intern_bool(a == val_top)
    Flat => a
    FlatUnwrap => if a == val_top { val_skip } else { a }
    ToInt =>
      if a.is_float() {
        vt.intern_int(checked_double_to_int64(vt.float_val_unchecked(a)))
      } else {
        raise err_expects_op(op, "Float")
      }
    Abs =>
      if a.is_int() {
        let i = vt.int_val_unchecked(a)
        vt.intern_int(if i < 0L { checked_neg_i64(i) } else { i })
      } else if a.is_float() {
        let d = vt.float_val_unchecked(a)
        vt.intern_float(canon_float(if d < 0.0 { -d } else { d }))
      } else {
        raise err_expects_op(op, "numeric")
      }
    StrLen | ParseInt | StrLower | StrUpper | StrTrim => {
      if !a.is_str() {
        raise err_expects_op(op, "Str")
      }
      match op {
        StrLen => vt.intern_int(vt.str_val_unchecked(a).length().to_int64())
        ParseInt =>
          match parse_int64_ascii(vt.str_val_unchecked(a)) {
            Some(i) => vt.intern_int(i)
            None => val_skip
          }
        StrLower => vt.str_ascii_case(a, false)
        StrUpper => vt.str_ascii_case(a, true)
        _ => vt.str_trim_ascii(a)
      }
    }
    ToStr => vt.val_to_str(a)
    _ => abort("unreachable 1-arg builtin")
  }
}

///|
fn eval_builtin2(
  op : BuiltinOp,
  a : ValId,
  b : ValId,
  vt : ValTable,
) -> ValId raise DatalogError {
  match op {
    Iv =>
      if a.is_int() && b.is_int() {
        vt.intern_interval_raw(
          b'\x00',
          vt.int_val_unchecked(a),
          vt.int_val_unchecked(b),
        )
      } else {
        raise err_expects_op(op, "(Int, Int)")
      }
    IvMeet | IvJoin | IvAdd | IvSub | IvMul => {
      if !is_interval_vid(a) || !is_interval_vid(b) {
        raise err_expects_op(op, "(Interval, Interval)")
      }
      match op {
        IvMeet => vt.interval_meet(a, b)
        IvJoin => vt.interval_join(a, b)
        IvAdd => vt.interval_add(a, b)
        IvSub => vt.interval_sub(a, b)
        _ => vt.interval_mul(a, b)
      }
    }
    IvLoLe | IvHiGe | IvContains => {
      if !is_interval_vid(a) || !b.is_int() {
        raise err_expects_op(op, "(Interval, Int)")
      }
      let k = vt.int_val_unchecked(b)
      let ok = match op {
        IvLoLe => vt.interval_lo_le(a, k)
        IvHiGe => vt.interval_hi_ge(a, k)
        _ => vt.interval_contains(a, k)
      }
      ValTable::intern_bool(ok)
    }
    Union | Intersect | Diff | IsSubset => {
      if a.tag() != TAG_SET || b.tag() != TAG_SET {
        raise err_expects_op(op, "(Set, Set)")
      }
      match op {
        Union => vt.set_union(a, b)
        Intersect => vt.set_intersect(a, b)
        Diff => vt.set_diff(a, b)
        _ => ValTable::intern_bool(vt.set_is_subset(a, b))
      }
    }
    FlatAdd | FlatSub | FlatMul => eval_flat_arith(op, a, b, vt)
    MinVal => eval_minmax(a, b, vt, false, op)
    MaxVal => eval_minmax(a, b, vt, true, op)
    StrConcat
    | StrSplitSet
    | StrContains
    | StrStartsWith
    | StrEndsWith
    | StrIndexOf
    | StrLastIndexOf => {
      if !a.is_str() || !b.is_str() {
        raise err_expects_op(op, "(Str, Str)")
      }
      match op {
        StrConcat => vt.concat_str(a, b)
        StrSplitSet => vt.str_split_set(a, b)
        StrContains =>
          ValTable::intern_bool(
            vt.str_val_unchecked(a).contains(vt.str_val_unchecked(b)),
          )
        StrStartsWith =>
          ValTable::intern_bool(
            vt.str_val_unchecked(a).has_prefix(vt.str_val_unchecked(b)),
          )
        StrEndsWith =>
          ValTable::intern_bool(
            vt.str_val_unchecked(a).has_suffix(vt.str_val_unchecked(b)),
          )
        StrIndexOf => {
          let sa = vt.str_val_unchecked(a)
          let sb = vt.str_val_unchecked(b)
          let idx : Int64 = if sb.length() == 0 {
            0L
          } else {
            match sa.find(sb) {
              Some(p) => p.to_int64()
              None => -1L
            }
          }
          vt.intern_int(idx)
        }
        _ => {
          let sa = vt.str_val_unchecked(a)
          let sb = vt.str_val_unchecked(b)
          let idx : Int64 = if sb.length() == 0 {
            sa.length().to_int64()
          } else {
            match sa.rev_find(sb) {
              Some(p) => p.to_int64()
              None => -1L
            }
          }
          vt.intern_int(idx)
        }
      }
    }
    _ => abort("unreachable 2-arg builtin")
  }
}

///|
fn eval_builtin3(
  op : BuiltinOp,
  a : ValId,
  b : ValId,
  c : ValId,
  vt : ValTable,
) -> ValId raise DatalogError {
  match op {
    StrSlice =>
      if a.is_str() && b.is_int() && c.is_int() {
        vt.str_slice_utf16(a, vt.int_val_unchecked(b), vt.int_val_unchecked(c))
      } else {
        raise err_expects_op(op, "(Str, Int, Int)")
      }
    _ => abort("unreachable 3-arg builtin")
  }
}

///|
fn eval_custom_call(
  name : String,
  args : FixedArray[ValId],
  vt : ValTable,
  custom_fns : CustomFnRegistry,
) -> ValId raise DatalogError {
  match custom_fns.get(name) {
    Some(entry) => {
      let pub_args : Array[Value] = Array(capacity=args.length())
      for i = 0; i < args.length(); i = i + 1 {
        pub_args.push(vt.materialize_checked(args.unsafe_get(i)))
      }
      vt.intern_value((entry.func)(pub_args))
    }
    None =>
      raise DatalogError::make(UnknownFunction, "unknown function `\{name}`")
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
    Int => vid.is_int()
    Float => vid.is_float()
    Bool => vid.is_bool()
    Str => vid.is_str()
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
    MinInt | MaxInt => vid.is_int()
    MinFloat | MaxFloat => vid.is_float()
    BoolOr | BoolAnd => vid.is_bool()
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
fn get_custom_lattice(
  custom_lattices : CustomLatticeRegistry,
  name : String,
) -> LatticeOps raise DatalogError {
  match custom_lattices.get(name) {
    Some(ops) => ops
    None =>
      raise DatalogError::make(
        UnknownLattice,
        "unknown custom lattice `\{name}`",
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
      if a.is_int() && b.is_int() {
        if vt.int_val_unchecked(a) < vt.int_val_unchecked(b) {
          a
        } else {
          b
        }
      } else {
        raise DatalogError::type_mismatch("Min<Int> expects Int")
      }
    MaxInt =>
      if a.is_int() && b.is_int() {
        if vt.int_val_unchecked(a) > vt.int_val_unchecked(b) {
          a
        } else {
          b
        }
      } else {
        raise DatalogError::type_mismatch("Max<Int> expects Int")
      }
    MinFloat =>
      if a.is_float() && b.is_float() {
        if vt.float_val_unchecked(a) < vt.float_val_unchecked(b) {
          a
        } else {
          b
        }
      } else {
        raise DatalogError::type_mismatch("Min<Float> expects Float")
      }
    MaxFloat =>
      if a.is_float() && b.is_float() {
        if vt.float_val_unchecked(a) > vt.float_val_unchecked(b) {
          a
        } else {
          b
        }
      } else {
        raise DatalogError::type_mismatch("Max<Float> expects Float")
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
    Custom(name) => {
      let ops = get_custom_lattice(custom_lattices, name)
      let va = vt.materialize_checked(a)
      let vb = vt.materialize_checked(b)
      vt.intern_value((ops.join)(va, vb))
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
    Custom(name) => {
      let ops = get_custom_lattice(custom_lattices, name)
      match ops.leq {
        Some(f) => f(vt.materialize_checked(a), vt.materialize_checked(b))
        None => lattice_join_vid(kind, a, b, vt, custom_lattices) == b
      }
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
    Custom(name) => {
      let ops = get_custom_lattice(custom_lattices, name)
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
    Custom(name) => {
      let ops = get_custom_lattice(custom_lattices, name)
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
    }
    _ => old
  }
}
