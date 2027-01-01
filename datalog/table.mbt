// 【文件说明】列式分页存储（SoA `Table`）与主键哈希槽。
// - 第 0 页按 16 → 64 → 256 → 1024 槽阶梯扩容，之后每页固定 1024 槽，
//   扩容不搬迁旧页；`lat` 表最后一列即格值列。
// - 删除行时主键槽按 25% 迟滞缩容，避免在临界点反复重哈希；
//   数值列按页维护 Min/Max 摘要（Zone Map）供范围过滤跳页。

///|
const PAGE_SHIFT : Int32 = 10

///|
const PAGE_SIZE : Int32 = 1024

///|
const PAGE_MASK : Int32 = 1023

///|
/// Shared index-slot budget accounting exclusively for `pk_slots`, `FlatHashIndex.buckets`,
/// and `FlatHashIndex.next_tid` pages.
priv struct IndexBudget {
  max_entries : Int32
  mut used_entries : Int32
}

///|
fn new_index_budget(max_entries : Int32) -> IndexBudget {
  { max_entries, used_entries: 0, }
}

///|
fn IndexBudget::clone(self : IndexBudget) -> IndexBudget {
  { max_entries: self.max_entries, used_entries: self.used_entries, }
}

///|
fn IndexBudget::check_delta(
  self : IndexBudget,
  delta : Int32,
) -> Unit raise DatalogError {
  if delta <= 0 {
    return
  }
  let next = self.used_entries + delta
  if next > self.max_entries || next < self.used_entries {
    raise DatalogError::resource_limit("max_index_entries", self.max_entries)
  }
}

///|
fn IndexBudget::charge(
  self : IndexBudget,
  delta : Int32,
) -> Unit raise DatalogError {
  if delta <= 0 {
    return
  }
  self.check_delta(delta)
  self.used_entries = self.used_entries + delta
}

///|
fn IndexBudget::refund(self : IndexBudget, units : Int32) -> Unit {
  if units <= 0 {
    return
  }
  let next = self.used_entries - units
  self.used_entries = if next < 0 { 0 } else { next }
}

///|
/// Smallest power-of-2 hash capacity >= 16 keeping `count < 75%` load (or 0 if `count <= 0`).
fn needed_pow2_cap(
  count : Int32,
  budget : IndexBudget,
) -> Int32 raise DatalogError {
  if count <= 0 {
    return 0
  }
  let mut cap = 16
  while count >= cap - (cap >> 2) {
    if cap >= MAX_SLOT_CAP {
      raise DatalogError::resource_limit(
        "max_index_entries",
        budget.max_entries,
      )
    }
    cap = cap * 2
  }
  cap
}

///|
/// Next tiered capacity delta for Page-0 (`0 -> 16 -> 64 -> 256 -> 1024`) then fixed `1024`.
fn next_paged_delta(cur_cap : Int32) -> Int32 {
  if cur_cap == 0 {
    16
  } else if cur_cap < PAGE_SIZE {
    cur_cap * 3
  } else {
    PAGE_SIZE
  }
}

///|
/// Computes exact canonical paged capacity for `target_len` (`0, 16, 64, 256, 1024, 2048, ...`).
fn compute_paged_cap_for(target_len : Int32) -> Int32 {
  if target_len <= 0 {
    return 0
  }
  let mut cap = 0
  while cap < target_len {
    cap = cap + next_paged_delta(cap)
  }
  cap
}

///|
/// Tiered Page-0 (`16 -> 64 -> 256 -> 1024`) + fixed 1024-slot (`4 KB`) `UInt32` column.
priv struct PagedU32 {
  pages : Array[FixedArray[UInt32]]
}

///|
fn new_paged_u32() -> PagedU32 {
  { pages: [], }
}

///|
fn PagedU32::get(self : PagedU32, tid : Int32) -> ValId {
  ValId(self.pages.unsafe_get(tid >> PAGE_SHIFT).unsafe_get(tid & PAGE_MASK))
}

///|
fn PagedU32::set(self : PagedU32, tid : Int32, v : ValId) -> Unit {
  self.pages.unsafe_get(tid >> PAGE_SHIFT).unsafe_set(tid & PAGE_MASK, v.0)
}

///|
fn PagedU32::grow_unchecked(
  self : PagedU32,
  cur_cap : Int32,
  delta : Int32,
) -> Unit {
  if cur_cap == 0 {
    self.pages.push(FixedArray::make(delta, 0U))
  } else if cur_cap < PAGE_SIZE {
    let next_p = FixedArray::make(cur_cap + delta, 0U)
    let old_p = self.pages.unsafe_get(0)
    for i = 0; i < cur_cap; i = i + 1 {
      next_p.unsafe_set(i, old_p.unsafe_get(i))
    }
    self.pages.unsafe_set(0, next_p)
  } else {
    self.pages.push(FixedArray::make(PAGE_SIZE, 0U))
  }
}

///|
fn PagedU32::clear(self : PagedU32) -> Unit {
  self.pages.clear()
}

///|
fn PagedU32::clone(self : PagedU32) -> PagedU32 {
  { pages: Array::makei(self.pages.length(), i => self.pages[i].copy()), }
}

///|
/// Shrinks pages to canonical `target_cap`, copying `0 ..< live_len` if Page-0 downshifts.
fn PagedU32::shrink_to(
  self : PagedU32,
  target_cap : Int32,
  live_len : Int32,
) -> Unit {
  if target_cap <= 0 {
    self.pages.clear()
    return
  }
  if self.pages.length() == 0 {
    return
  }
  if target_cap < PAGE_SIZE {
    while self.pages.length() > 1 {
      ignore(self.pages.pop())
    }
    let old_p = self.pages.unsafe_get(0)
    if old_p.length() != target_cap {
      let next_p = FixedArray::make(target_cap, 0U)
      for i = 0; i < live_len; i = i + 1 {
        next_p.unsafe_set(i, old_p.unsafe_get(i))
      }
      self.pages.unsafe_set(0, next_p)
    }
  } else {
    let keep_pages = target_cap >> PAGE_SHIFT
    while self.pages.length() > keep_pages {
      ignore(self.pages.pop())
    }
  }
}

///|
/// Tiered Page-0 (`16 -> 64 -> 256 -> 1024`) + fixed 1024-slot (`4 KB`) `Int32` column.
priv struct PagedI32 {
  pages : Array[FixedArray[Int32]]
}

///|
fn new_paged_i32() -> PagedI32 {
  { pages: [], }
}

///|
fn PagedI32::get(self : PagedI32, tid : Int32) -> Int32 {
  self.pages.unsafe_get(tid >> PAGE_SHIFT).unsafe_get(tid & PAGE_MASK)
}

///|
fn PagedI32::set(self : PagedI32, tid : Int32, v : Int32) -> Unit {
  self.pages.unsafe_get(tid >> PAGE_SHIFT).unsafe_set(tid & PAGE_MASK, v)
}

///|
fn PagedI32::grow_unchecked(
  self : PagedI32,
  cur_cap : Int32,
  delta : Int32,
  fill : Int32,
) -> Unit {
  if cur_cap == 0 {
    self.pages.push(FixedArray::make(delta, fill))
  } else if cur_cap < PAGE_SIZE {
    let next_p = FixedArray::make(cur_cap + delta, fill)
    let old_p = self.pages.unsafe_get(0)
    for i = 0; i < cur_cap; i = i + 1 {
      next_p.unsafe_set(i, old_p.unsafe_get(i))
    }
    self.pages.unsafe_set(0, next_p)
  } else {
    self.pages.push(FixedArray::make(PAGE_SIZE, fill))
  }
}

///|
fn PagedI32::clear(self : PagedI32) -> Unit {
  self.pages.clear()
}

///|
fn PagedI32::clone(self : PagedI32) -> PagedI32 {
  { pages: Array::makei(self.pages.length(), i => self.pages[i].copy()), }
}

///|
/// Shrinks pages to canonical `target_cap`, copying `0 ..< live_len` if Page-0 downshifts.
fn PagedI32::shrink_to(
  self : PagedI32,
  target_cap : Int32,
  live_len : Int32,
  fill : Int32,
) -> Unit {
  if target_cap <= 0 {
    self.pages.clear()
    return
  }
  if self.pages.length() == 0 {
    return
  }
  if target_cap < PAGE_SIZE {
    while self.pages.length() > 1 {
      ignore(self.pages.pop())
    }
    let old_p = self.pages.unsafe_get(0)
    if old_p.length() != target_cap {
      let next_p = FixedArray::make(target_cap, fill)
      for i = 0; i < live_len; i = i + 1 {
        next_p.unsafe_set(i, old_p.unsafe_get(i))
      }
      self.pages.unsafe_set(0, next_p)
    }
  } else {
    let keep_pages = target_cap >> PAGE_SHIFT
    while self.pages.length() > keep_pages {
      ignore(self.pages.pop())
    }
  }
}

///|
/// Exact hash helpers reusing `arith.mbt`'s `HASH_SEED` / `mix_u32` / `finalize_hash`.
fn hash_valids(xs : ArrayView[ValId], len : Int32) -> UInt32 {
  if len == 2 {
    return finalize_hash(mix_u32(mix_u32(HASH_SEED, xs[0].0), xs[1].0))
  }
  if len == 1 {
    return finalize_hash(mix_u32(HASH_SEED, xs[0].0))
  }
  let mut h = HASH_SEED
  for i = 0; i < len; i = i + 1 {
    h = mix_u32(h, xs[i].0)
  }
  finalize_hash(h)
}

///|
fn hash_valids_fixed(xs : FixedArray[ValId], len : Int32) -> UInt32 {
  if len == 2 {
    return finalize_hash(
      mix_u32(mix_u32(HASH_SEED, xs.unsafe_get(0).0), xs.unsafe_get(1).0),
    )
  }
  if len == 1 {
    return finalize_hash(mix_u32(HASH_SEED, xs.unsafe_get(0).0))
  }
  let mut h = HASH_SEED
  for i = 0; i < len; i = i + 1 {
    h = mix_u32(h, xs.unsafe_get(i).0)
  }
  finalize_hash(h)
}

///|
fn hash_regs_by_idx(
  regs : FixedArray[ValId],
  reg_idxs : FixedArray[Int32],
) -> UInt32 {
  let mut h = HASH_SEED
  for i = 0; i < reg_idxs.length(); i = i + 1 {
    h = mix_u32(h, regs.unsafe_get(reg_idxs.unsafe_get(i)).0)
  }
  finalize_hash(h)
}

///|
fn hash_row_pk(
  cols : Array[PagedU32],
  key_arity : Int32,
  tid : Int32,
) -> UInt32 {
  let mut h = HASH_SEED
  for c = 0; c < key_arity; c = c + 1 {
    h = mix_u32(h, cols.unsafe_get(c).get(tid).0)
  }
  finalize_hash(h)
}

///|
fn hash_row_cols(
  cols : Array[PagedU32],
  col_idxs : FixedArray[Int32],
  tid : Int32,
) -> UInt32 {
  let mut h = HASH_SEED
  for i = 0; i < col_idxs.length(); i = i + 1 {
    h = mix_u32(h, cols.unsafe_get(col_idxs.unsafe_get(i)).get(tid).0)
  }
  finalize_hash(h)
}

///|
/// Deduplicated EDB fact store for `lat` relations (`Set[(key, val)]`) and
/// mixed EDB+IDB `rel` relations (`Set[key]`). Charged to `ValTable.ext_arena_cells`.
priv struct EdbStore {
  row_width : Int32
  entries : Array[FixedArray[ValId]]
  mut slots : FixedArray[Int32]
  mut mask : Int32
}

///|
fn new_edb_store(row_width : Int32) -> EdbStore {
  { row_width, entries: [], slots: [], mask: -1, }
}

///|
fn EdbStore::clone(self : EdbStore) -> EdbStore {
  {
    row_width: self.row_width,
    entries: Array::makei(self.entries.length(), i => self.entries[i].copy()),
    slots: self.slots.copy(),
    mask: self.mask,
  }
}

///|
fn EdbStore::entry_cells(self : EdbStore) -> Int32 {
  if self.row_width > 0 {
    self.row_width
  } else {
    1
  }
}

///|
fn edb_row_equals(
  a : FixedArray[ValId],
  b : ArrayView[ValId],
  width : Int32,
) -> Bool {
  for i = 0; i < width; i = i + 1 {
    if a.unsafe_get(i) != b[i] {
      return false
    }
  }
  true
}

///|
fn EdbStore::rebuild_slots(self : EdbStore, cap : Int32) -> Unit {
  if cap <= 0 {
    self.slots = []
    self.mask = -1
    return
  }
  let mask = cap - 1
  let slots = FixedArray::make(cap, -1)
  for i = 0; i < self.entries.length(); i = i + 1 {
    let h = hash_valids_fixed(self.entries[i], self.row_width)
    let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots.unsafe_get(pos) != -1 {
      pos = (pos + 1) & mask
    }
    slots.unsafe_set(pos, i)
  }
  self.slots = slots
  self.mask = mask
}

///|
fn EdbStore::find_slot(self : EdbStore, row : ArrayView[ValId]) -> Int32 {
  if self.entries.length() == 0 {
    return -1
  }
  if self.row_width == 0 {
    return 0
  }
  let h = hash_valids(row, self.row_width)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let idx = self.slots.unsafe_get(pos)
    if idx == -1 {
      return -1
    }
    if edb_row_equals(self.entries[idx], row, self.row_width) {
      return pos
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
fn EdbStore::contains(self : EdbStore, row : ArrayView[ValId]) -> Bool {
  self.find_slot(row) >= 0
}

///|
fn EdbStore::check_can_insert(
  self : EdbStore,
  add_count : Int32,
  vt : ValTable,
) -> Unit raise DatalogError {
  if add_count <= 0 || self.row_width <= 0 {
    return
  }
  let target_len = self.entries.length() + add_count
  let max_fit = MAX_SLOT_CAP - (MAX_SLOT_CAP >> 2) - 1
  if target_len < self.entries.length() || target_len > max_fit {
    raise DatalogError::resource_limit("max_arena_cells", vt.max_arena_cells)
  }
}

///|
/// Inserts `row` into `EdbStore`, returning `true` iff it was not already present.
fn EdbStore::insert(
  self : EdbStore,
  row : ArrayView[ValId],
  vt : ValTable,
) -> Bool raise DatalogError {
  if self.find_slot(row) >= 0 {
    return false
  }
  let next_len = self.entries.length() + 1
  if self.row_width > 0 && self.slots.length() > 0 {
    let cap = self.slots.length()
    if next_len >= cap - (cap >> 2) && cap >= MAX_SLOT_CAP {
      raise DatalogError::resource_limit("max_arena_cells", vt.max_arena_cells)
    }
  }
  vt.charge_ext(self.entry_cells())
  let cp = FixedArray::make(self.row_width, val_bottom)
  for i = 0; i < self.row_width; i = i + 1 {
    cp.unsafe_set(i, row[i])
  }
  let idx = self.entries.length()
  self.entries.push(cp)
  if self.row_width == 0 {
    return true
  }
  if self.slots.length() == 0 {
    self.rebuild_slots(16)
    return true
  }
  let cap = self.slots.length()
  if next_len >= cap - (cap >> 2) {
    self.rebuild_slots(cap * 2)
    return true
  }
  let h = hash_valids_fixed(cp, self.row_width)
  let mask = self.mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while self.slots.unsafe_get(pos) != -1 {
    pos = (pos + 1) & mask
  }
  self.slots.unsafe_set(pos, idx)
  true
}

///|
fn EdbStore::fit_slots(self : EdbStore) -> Unit {
  if self.row_width <= 0 {
    return
  }
  let mut cap = 0
  if self.entries.length() > 0 {
    cap = 16
    while self.entries.length() >= cap - (cap >> 2) && cap < MAX_SLOT_CAP {
      cap = cap * 2
    }
  }
  self.rebuild_slots(cap)
}

///|
/// Removes exact `row` from `EdbStore` via Knuth Algorithm R backward-shift + 25% shrink
/// hysteresis, returning `true` iff it existed.
fn EdbStore::remove_exact(
  self : EdbStore,
  row : ArrayView[ValId],
  vt : ValTable,
) -> Bool {
  let pos_idx = self.find_slot(row)
  if pos_idx < 0 {
    return false
  }
  if self.row_width == 0 {
    ignore(self.entries.pop())
    vt.refund_ext(self.entry_cells())
    return true
  }
  let idx = self.slots.unsafe_get(pos_idx)
  let mask = self.mask
  // Step 1: Knuth Algorithm R backward-shift BEFORE mutating `entries`
  let mut hole = pos_idx
  let mut cur = (hole + 1) & mask
  while true {
    let next_idx = self.slots.unsafe_get(cur)
    if next_idx == -1 {
      break
    }
    let nat = (hash_valids_fixed(self.entries[next_idx], self.row_width) &
    mask.reinterpret_as_uint()).reinterpret_as_int()
    if ((hole - nat) & mask) < ((cur - nat) & mask) {
      self.slots.unsafe_set(hole, next_idx)
      hole = cur
    }
    cur = (cur + 1) & mask
  }
  self.slots.unsafe_set(hole, -1)
  // Step 2: Swap-move `last -> idx` and rewrite `last`'s slot pointer
  let last = self.entries.length() - 1
  if idx != last {
    let last_row = self.entries[last]
    let h_last = hash_valids_fixed(last_row, self.row_width)
    let mut pos_last = (h_last & mask.reinterpret_as_uint()).reinterpret_as_int()
    while self.slots.unsafe_get(pos_last) != last {
      pos_last = (pos_last + 1) & mask
    }
    self.slots.unsafe_set(pos_last, idx)
    self.entries[idx] = last_row
  }
  ignore(self.entries.pop())
  vt.refund_ext(self.entry_cells())
  // Step 3: Shrink `slots` with 25% hysteresis (`len <= cap / 4`, or 0 when empty)
  let new_len = self.entries.length()
  let old_cap = self.slots.length()
  let mut target_cap = old_cap
  if new_len == 0 {
    target_cap = 0
  } else {
    while target_cap > 16 && new_len <= target_cap >> 2 {
      target_cap = target_cap >> 1
    }
  }
  if target_cap < old_cap {
    self.rebuild_slots(target_cap)
  }
  true
}

///|
/// Removes all entries matching `key[0 ..< key_arity]`, returning `true` iff >= 1 removed.
fn EdbStore::remove_key(
  self : EdbStore,
  key : ArrayView[ValId],
  key_arity : Int32,
  vt : ValTable,
) -> Bool {
  if key_arity == self.row_width {
    return self.remove_exact(key, vt)
  }
  if key_arity == 0 {
    let n = self.entries.length()
    if n == 0 {
      return false
    }
    vt.refund_ext(n * self.entry_cells())
    self.entries.clear()
    self.slots = []
    self.mask = -1
    return true
  }
  let mut removed = 0
  let mut i = 0
  while i < self.entries.length() {
    let ent = self.entries[i]
    let mut eq = true
    for c = 0; c < key_arity; c = c + 1 {
      if ent.unsafe_get(c) != key[c] {
        eq = false
        break
      }
    }
    if eq {
      let last = self.entries.length() - 1
      if i != last {
        self.entries[i] = self.entries[last]
      }
      ignore(self.entries.pop())
      removed += 1
    } else {
      i += 1
    }
  }
  if removed == 0 {
    return false
  }
  vt.refund_ext(removed * self.entry_cells())
  self.fit_slots()
  true
}

///|
/// Comparison operator for page-level Min/Max Zone Map pruning on `ScanFull`.
priv enum ZoneOp {
  ZLt
  ZLe
  ZGt
  ZGe
}

///|
/// Page-level Min/Max predicate `(col <op> regs[bound_reg])` attached to `ScanFull`.
priv struct ZonePred {
  col : Int32
  op : ZoneOp
  bound_reg : Int32
}

///|
/// Per-column page-level Min/Max summary aligned with `Table`'s 1024-slot pages.
priv enum PageZoneMap {
  IntZone(Array[Int64], Array[Int64], Array[Bool])
  FloatZone(Array[Double], Array[Double], Array[Bool])
}

///|
/// Returns `1` for concrete `Int`, `2` for concrete `Float`, `0` otherwise.
/// Strictly excludes `Any`, `Flat(_)`, `Custom(_)`, `Str`, `Bool`, `Set`, `Interval`.
fn schema_col_zone_kind(sch : RelSchema, col : Int32) -> Int32 {
  let klen = sch.key_cols.length()
  if col < klen {
    match sch.key_cols[col].1 {
      Int => 1
      Float => 2
      _ => 0
    }
  } else {
    match sch.lattice {
      Some((_, MinInt | MaxInt)) => 1
      Some((_, MinFloat | MaxFloat)) => 2
      _ => 0
    }
  }
}

///|
fn PageZoneMap::clone(self : PageZoneMap) -> PageZoneMap {
  match self {
    IntZone(mins, maxs, valid) =>
      IntZone(mins.copy(), maxs.copy(), valid.copy())
    FloatZone(mins, maxs, valid) =>
      FloatZone(mins.copy(), maxs.copy(), valid.copy())
  }
}

///|
/// Unified columnar SoA relation/lattice table (`Cut 2`).
///
/// - For `rel`: `cols.length() == key_arity`, `lat_kind == None`.
/// - For `lat`: `cols.length() == key_arity + 1`, `cols[key_arity]` IS the lattice value column.
/// - `pk_slots` ALWAYS hashes strictly `0 ..< key_arity`; `key_arity == 0` allocates 0 `pk_slots`.
/// - `upgrades` is ONLY grown/used when `has_widen == true`.
/// - `zone_maps[c]` is `Some(...)` ONLY for concrete `Int`/`Float` columns (`None` otherwise).
priv struct Table {
  id : Int32
  name : String
  key_arity : Int32
  lat_kind : LatticeKind?
  has_widen : Bool
  has_proofs : Bool
  mut is_pure_edb : Bool
  cols : Array[PagedU32]
  zone_maps : Array[PageZoneMap?]
  epochs : PagedI32
  upgrades : PagedI32
  proofs : PagedI32
  mut len : Int32
  mut row_cap : Int32
  mut max_epoch : Int32
  mut val_version : Int32
  mut pk_slots : FixedArray[Int32]
  mut pk_mask : Int32
  delta_tids : Array[Int32]
  mut delta_epoch : Int32
  mut edb : EdbStore?
  indexes : Array[FlatHashIndex]
}

///|
fn new_table(
  id : Int32,
  name : String,
  key_arity : Int32,
  lat_kind : LatticeKind?,
  has_widen : Bool,
  has_proofs : Bool,
  is_pure_edb : Bool,
  key_cols~ : ArrayView[(String, ColType)] = [],
) -> Table {
  let total_cols = match lat_kind {
    None => key_arity
    Some(_) => key_arity + 1
  }
  let cols = Array::makei(total_cols, _ => new_paged_u32())
  let zone_maps : Array[PageZoneMap?] = Array::makei(total_cols, c => {
    if c < key_arity {
      if c < key_cols.length() {
        match key_cols[c].1 {
          Int => Some(IntZone([], [], []))
          Float => Some(FloatZone([], [], []))
          _ => None
        }
      } else {
        None
      }
    } else {
      match lat_kind {
        Some(MinInt | MaxInt) => Some(IntZone([], [], []))
        Some(MinFloat | MaxFloat) => Some(FloatZone([], [], []))
        _ => None
      }
    }
  })
  let edb : EdbStore? = if is_pure_edb && lat_kind is None {
    None
  } else {
    Some(new_edb_store(total_cols))
  }
  {
    id,
    name,
    key_arity,
    lat_kind,
    has_widen,
    has_proofs,
    is_pure_edb,
    cols,
    zone_maps,
    epochs: new_paged_i32(),
    upgrades: new_paged_i32(),
    proofs: new_paged_i32(),
    len: 0,
    row_cap: 0,
    max_epoch: 0,
    val_version: 0,
    pk_slots: [],
    pk_mask: -1,
    delta_tids: [],
    delta_epoch: -1,
    edb,
    indexes: [],
  }
}

///|
fn Table::zone_update_row(
  self : Table,
  tid : Int32,
  row : ArrayView[ValId],
  vt : ValTable,
) -> Unit {
  let p = tid >> PAGE_SHIFT
  let is_first = (tid & PAGE_MASK) == 0
  for c = 0; c < self.zone_maps.length(); c = c + 1 {
    match self.zone_maps.unsafe_get(c) {
      None => ()
      Some(IntZone(mins, maxs, valid)) => {
        let vid = row[c]
        if vid.is_int() {
          let v = vt.int_val_unchecked(vid)
          if is_first {
            if p == valid.length() {
              mins.push(v)
              maxs.push(v)
              valid.push(true)
            } else {
              mins[p] = v
              maxs[p] = v
              valid[p] = true
            }
          } else if valid[p] {
            if v < mins[p] {
              mins[p] = v
            }
            if v > maxs[p] {
              maxs[p] = v
            }
          }
        } else if is_first {
          if p == valid.length() {
            mins.push(0L)
            maxs.push(0L)
            valid.push(false)
          } else {
            valid[p] = false
          }
        } else {
          valid[p] = false
        }
      }
      Some(FloatZone(mins, maxs, valid)) => {
        let vid = row[c]
        if vid.is_float() {
          let v = vt.float_val_unchecked(vid)
          if is_first {
            if p == valid.length() {
              mins.push(v)
              maxs.push(v)
              valid.push(true)
            } else {
              mins[p] = v
              maxs[p] = v
              valid[p] = true
            }
          } else if valid[p] {
            if v < mins[p] {
              mins[p] = v
            }
            if v > maxs[p] {
              maxs[p] = v
            }
          }
        } else if is_first {
          if p == valid.length() {
            mins.push(0.0)
            maxs.push(0.0)
            valid.push(false)
          } else {
            valid[p] = false
          }
        } else {
          valid[p] = false
        }
      }
    }
  }
}

///|
fn Table::zone_invalidate_page(self : Table, col : Int32, page : Int32) -> Unit {
  if col < 0 || col >= self.zone_maps.length() {
    return
  }
  match self.zone_maps.unsafe_get(col) {
    Some(IntZone(_, _, valid)) | Some(FloatZone(_, _, valid)) =>
      if page >= 0 && page < valid.length() {
        valid[page] = false
      }
    None => ()
  }
}

///|
fn Table::zone_on_remove(self : Table, tid : Int32, last : Int32) -> Unit {
  let p_tid = tid >> PAGE_SHIFT
  let p_last = last >> PAGE_SHIFT
  let live_pages = if self.len == 0 {
    0
  } else {
    ((self.len - 1) >> PAGE_SHIFT) + 1
  }
  for c = 0; c < self.zone_maps.length(); c = c + 1 {
    match self.zone_maps.unsafe_get(c) {
      None => ()
      Some(IntZone(mins, maxs, valid)) => {
        if p_tid < valid.length() {
          valid[p_tid] = false
        }
        if p_last < valid.length() {
          valid[p_last] = false
        }
        while valid.length() > live_pages {
          ignore(mins.pop())
          ignore(maxs.pop())
          ignore(valid.pop())
        }
      }
      Some(FloatZone(mins, maxs, valid)) => {
        if p_tid < valid.length() {
          valid[p_tid] = false
        }
        if p_last < valid.length() {
          valid[p_last] = false
        }
        while valid.length() > live_pages {
          ignore(mins.pop())
          ignore(maxs.pop())
          ignore(valid.pop())
        }
      }
    }
  }
}

///|
fn Table::zone_clear_all(self : Table) -> Unit {
  for c = 0; c < self.zone_maps.length(); c = c + 1 {
    match self.zone_maps.unsafe_get(c) {
      None => ()
      Some(IntZone(mins, maxs, valid)) => {
        mins.clear()
        maxs.clear()
        valid.clear()
      }
      Some(FloatZone(mins, maxs, valid)) => {
        mins.clear()
        maxs.clear()
        valid.clear()
      }
    }
  }
}

///|
/// Marks every existing Zone Map page invalid so summaries lazily recompute on demand.
fn Table::zone_invalidate_all(self : Table) -> Unit {
  for c = 0; c < self.zone_maps.length(); c = c + 1 {
    match self.zone_maps.unsafe_get(c) {
      None => ()
      Some(IntZone(_, _, valid)) | Some(FloatZone(_, _, valid)) =>
        for p = 0; p < valid.length(); p = p + 1 {
          valid[p] = false
        }
    }
  }
}

///|
/// Returns `true` iff every row on `page` is guaranteed to violate at least one
/// `ZonePred` in `preds`. Lazily recomputes dirty pages on demand.
fn Table::zone_page_excluded(
  self : Table,
  page : Int32,
  preds : FixedArray[ZonePred],
  regs : FixedArray[ValId],
  vt : ValTable,
) -> Bool {
  let start = page << PAGE_SHIFT
  let end_raw = start + PAGE_SIZE
  let end = if end_raw < self.len { end_raw } else { self.len }
  if start >= end {
    return true
  }
  for i = 0; i < preds.length(); i = i + 1 {
    let pred = preds.unsafe_get(i)
    match self.zone_maps.unsafe_get(pred.col) {
      None => ()
      Some(IntZone(mins, maxs, valid)) =>
        if page < valid.length() {
          if !valid[page] {
            let col_data = self.cols.unsafe_get(pred.col)
            let vid0 = col_data.get(start)
            if !vid0.is_int() {
              continue
            }
            let v0 = vt.int_val_unchecked(vid0)
            let mut lo = v0
            let mut hi = v0
            let mut all_ok = true
            for t = start + 1; t < end; t = t + 1 {
              let vid = col_data.get(t)
              if vid.is_int() {
                let v = vt.int_val_unchecked(vid)
                if v < lo {
                  lo = v
                }
                if v > hi {
                  hi = v
                }
              } else {
                all_ok = false
                break
              }
            }
            if !all_ok {
              continue
            }
            mins[page] = lo
            maxs[page] = hi
            valid[page] = true
          }
          let bvid = regs.unsafe_get(pred.bound_reg)
          if bvid.is_int() {
            let b = vt.int_val_unchecked(bvid)
            let excl = match pred.op {
              ZLt => mins[page] >= b
              ZLe => mins[page] > b
              ZGt => maxs[page] <= b
              ZGe => maxs[page] < b
            }
            if excl {
              return true
            }
          }
        }
      Some(FloatZone(mins, maxs, valid)) =>
        if page < valid.length() {
          if !valid[page] {
            let col_data = self.cols.unsafe_get(pred.col)
            let vid0 = col_data.get(start)
            if !vid0.is_float() {
              continue
            }
            let v0 = vt.float_val_unchecked(vid0)
            let mut lo = v0
            let mut hi = v0
            let mut all_ok = true
            for t = start + 1; t < end; t = t + 1 {
              let vid = col_data.get(t)
              if vid.is_float() {
                let v = vt.float_val_unchecked(vid)
                if v < lo {
                  lo = v
                }
                if v > hi {
                  hi = v
                }
              } else {
                all_ok = false
                break
              }
            }
            if !all_ok {
              continue
            }
            mins[page] = lo
            maxs[page] = hi
            valid[page] = true
          }
          let bvid = regs.unsafe_get(pred.bound_reg)
          if bvid.is_float() {
            let b = vt.float_val_unchecked(bvid)
            let excl = match pred.op {
              ZLt => mins[page] >= b
              ZLe => mins[page] > b
              ZGt => maxs[page] <= b
              ZGe => maxs[page] < b
            }
            if excl {
              return true
            }
          }
        }
    }
  }
  false
}

///|
fn Table::col_count_for_arena(self : Table) -> Int32 {
  self.cols.length() +
  1 +
  (if self.has_widen { 1 } else { 0 }) +
  (if self.has_proofs { 1 } else { 0 })
}

///|
fn Table::row_matches_key_vals(
  self : Table,
  tid : Int32,
  key : ArrayView[ValId],
) -> Bool {
  for c = 0; c < self.key_arity; c = c + 1 {
    if self.cols.unsafe_get(c).get(tid) != key[c] {
      return false
    }
  }
  true
}

///|
fn Table::row_matches_key_regs(
  self : Table,
  tid : Int32,
  regs : FixedArray[ValId],
  key_regs : FixedArray[Int32],
) -> Bool {
  for c = 0; c < self.key_arity; c = c + 1 {
    if self.cols.unsafe_get(c).get(tid) !=
      regs.unsafe_get(key_regs.unsafe_get(c)) {
      return false
    }
  }
  true
}

///|
/// Primary-key lookup by value slice; returns `tid >= 0` or `-1` if absent.
fn Table::pk_lookup_vals(self : Table, key : ArrayView[ValId]) -> Int32 {
  if self.len == 0 {
    return -1
  }
  if self.key_arity == 0 {
    return 0
  }
  let h = hash_valids(key, self.key_arity)
  let mask = self.pk_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let tid = self.pk_slots.unsafe_get(pos)
    if tid == -1 {
      return -1
    }
    if self.row_matches_key_vals(tid, key) {
      return tid
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
/// Primary-key lookup directly from register frame; returns `tid >= 0` or `-1`.
fn Table::pk_lookup_regs(
  self : Table,
  regs : FixedArray[ValId],
  key_regs : FixedArray[Int32],
) -> Int32 {
  if self.len == 0 {
    return -1
  }
  if self.key_arity == 0 {
    return 0
  }
  let h = hash_regs_by_idx(regs, key_regs)
  let mask = self.pk_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let tid = self.pk_slots.unsafe_get(pos)
    if tid == -1 {
      return -1
    }
    if self.row_matches_key_regs(tid, regs, key_regs) {
      return tid
    }
    pos = (pos + 1) & mask
  }
  -1
}

///|
fn Table::rebuild_pk_slots(
  self : Table,
  new_cap : Int32,
  budget : IndexBudget,
) -> Unit raise DatalogError {
  let old_cap = self.pk_slots.length()
  if new_cap == old_cap {
    return
  }
  if new_cap > old_cap {
    budget.charge(new_cap - old_cap)
  }
  if new_cap == 0 {
    self.pk_slots = []
    self.pk_mask = -1
    if old_cap > 0 {
      budget.refund(old_cap)
    }
    return
  }
  let mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for tid = 0; tid < self.len; tid = tid + 1 {
    let h = hash_row_pk(self.cols, self.key_arity, tid)
    let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots.unsafe_get(pos) != -1 {
      pos = (pos + 1) & mask
    }
    slots.unsafe_set(pos, tid)
  }
  self.pk_slots = slots
  self.pk_mask = mask
  if new_cap < old_cap {
    budget.refund(old_cap - new_cap)
  }
}

///|
/// Unconditionally clears and reinserts all `0 ..< self.len` rows into `pk_slots`
/// in place (unlike `rebuild_pk_slots`, never no-ops when `new_cap == old_cap`).
fn Table::rehash_pk_slots_in_place(self : Table) -> Unit {
  let cap = self.pk_slots.length()
  if self.key_arity == 0 || cap == 0 {
    return
  }
  self.pk_slots.fill(-1)
  let mask = self.pk_mask
  for tid = 0; tid < self.len; tid = tid + 1 {
    let h = hash_row_pk(self.cols, self.key_arity, tid)
    let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
    while self.pk_slots.unsafe_get(pos) != -1 {
      pos = (pos + 1) & mask
    }
    self.pk_slots.unsafe_set(pos, tid)
  }
}

///|
/// Atomically grows all SoA columns, `epochs`, and (when `has_widen`) `upgrades`
/// in lockstep after a single `max_arena_cells` pre-check (zero partial-push desync).
fn Table::ensure_row_cap(
  self : Table,
  vt : ValTable,
) -> Unit raise DatalogError {
  if self.len < self.row_cap {
    return
  }
  let delta = next_paged_delta(self.row_cap)
  let n_cols = self.col_count_for_arena()
  vt.charge_ext(delta * n_cols)
  for c = 0; c < self.cols.length(); c = c + 1 {
    self.cols.unsafe_get(c).grow_unchecked(self.row_cap, delta)
  }
  self.epochs.grow_unchecked(self.row_cap, delta, 0)
  if self.has_widen {
    self.upgrades.grow_unchecked(self.row_cap, delta, 0)
  }
  if self.has_proofs {
    self.proofs.grow_unchecked(self.row_cap, delta, -1)
  }
  self.row_cap = self.row_cap + delta
}

///|
/// Pre-sizes `pk_slots` once before a batch commit of distinct new rows (avoids cascading rehashes).
fn Table::reserve_pk_for(
  self : Table,
  target_len : Int32,
  budget : IndexBudget,
) -> Unit raise DatalogError {
  if self.key_arity == 0 || target_len <= 0 {
    return
  }
  let cur_cap = self.pk_slots.length()
  if cur_cap > 0 && target_len < cur_cap - (cur_cap >> 2) {
    return
  }
  let req_cap = needed_pow2_cap(target_len, budget)
  if req_cap > cur_cap {
    self.rebuild_pk_slots(req_cap, budget)
  }
}

///|
/// Appends a brand-new primary key row (`row.length() == cols.length()`) with
/// `ep >= 1`, `upgrades = 0` (when `has_widen`), and `proof_id` (when `has_proofs`).
fn Table::insert_new_row(
  self : Table,
  row : ArrayView[ValId],
  ep : Int32,
  proof_id : Int32,
  vt : ValTable,
  budget : IndexBudget,
) -> Int32 raise DatalogError {
  // Pre-check pk_slots growth BEFORE growing row pages so failures stay atomic!
  let next_len = self.len + 1
  let cur_pk_cap = self.pk_slots.length()
  let need_pk_grow = self.key_arity > 0 &&
    (cur_pk_cap == 0 || next_len >= cur_pk_cap - (cur_pk_cap >> 2))
  let mut req_pk_cap = cur_pk_cap
  if need_pk_grow {
    req_pk_cap = needed_pow2_cap(next_len, budget)
    if req_pk_cap > cur_pk_cap {
      budget.check_delta(req_pk_cap - cur_pk_cap)
    }
  }
  self.ensure_row_cap(vt)
  let tid = self.len
  for c = 0; c < self.cols.length(); c = c + 1 {
    self.cols.unsafe_get(c).set(tid, row[c])
  }
  self.epochs.set(tid, ep)
  if self.has_widen {
    self.upgrades.set(tid, 0)
  }
  if self.has_proofs {
    self.proofs.set(tid, proof_id)
  }
  self.len = next_len
  self.zone_update_row(tid, row, vt)
  if ep > self.max_epoch {
    self.max_epoch = ep
  }
  self.val_version += 1
  if self.key_arity > 0 {
    if req_pk_cap > cur_pk_cap {
      self.rebuild_pk_slots(req_pk_cap, budget)
    } else {
      let h = hash_valids(row, self.key_arity)
      let mask = self.pk_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while self.pk_slots.unsafe_get(pos) != -1 {
        pos = (pos + 1) & mask
      }
      self.pk_slots.unsafe_set(pos, tid)
    }
  }
  tid
}

///|
/// Overwrites lattice value column `cols[key_arity]` in place, bumping `val_version`.
fn Table::overwrite_lat_val(
  self : Table,
  tid : Int32,
  new_val : ValId,
  ep : Int32,
  next_up : Int32,
  proof_id : Int32,
) -> Unit {
  self.cols.unsafe_get(self.key_arity).set(tid, new_val)
  self.zone_invalidate_page(self.key_arity, tid >> PAGE_SHIFT)
  self.epochs.set(tid, ep)
  if self.has_widen {
    self.upgrades.set(tid, next_up)
  }
  if self.has_proofs {
    self.proofs.set(tid, proof_id)
  }
  if ep > self.max_epoch {
    self.max_epoch = ep
  }
  self.val_version += 1
}

///|
/// Deletes `tid` from a pure-EDB `rel` table using Knuth Algorithm R backward-shift
/// + swap-remove, shrinking `pk_slots` and releasing all secondary `FlatHashIndex`es.
fn Table::remove_tid(
  self : Table,
  tid : Int32,
  vt : ValTable,
  budget : IndexBudget,
) -> Unit {
  for idx in self.indexes {
    idx.clear_release(budget)
  }
  self.delta_tids.clear()
  self.delta_epoch = -1
  self.val_version += 1
  if self.key_arity == 0 {
    ignore(self.clear_release(vt, budget))
    return
  }
  // Step 1: Locate `tid` in `pk_slots`
  let mask = self.pk_mask
  let h_tid = hash_row_pk(self.cols, self.key_arity, tid)
  let mut pos_tid = (h_tid & mask.reinterpret_as_uint()).reinterpret_as_int()
  while self.pk_slots.unsafe_get(pos_tid) != tid {
    pos_tid = (pos_tid + 1) & mask
  }
  // Step 2: Knuth Algorithm R backward-shift BEFORE modifying row data
  let mut hole = pos_tid
  let mut cur = (hole + 1) & mask
  while true {
    let next_tid = self.pk_slots.unsafe_get(cur)
    if next_tid == -1 {
      break
    }
    let nat = (hash_row_pk(self.cols, self.key_arity, next_tid) &
    mask.reinterpret_as_uint()).reinterpret_as_int()
    if ((hole - nat) & mask) < ((cur - nat) & mask) {
      self.pk_slots.unsafe_set(hole, next_tid)
      hole = cur
    }
    cur = (cur + 1) & mask
  }
  self.pk_slots.unsafe_set(hole, -1)
  // Step 3: Swap-move `last -> tid` and update `pk_slots` for `last`
  let last = self.len - 1
  if tid != last {
    let h_last = hash_row_pk(self.cols, self.key_arity, last)
    let mut pos_last = (h_last & mask.reinterpret_as_uint()).reinterpret_as_int()
    while self.pk_slots.unsafe_get(pos_last) != last {
      pos_last = (pos_last + 1) & mask
    }
    self.pk_slots.unsafe_set(pos_last, tid)
    for c = 0; c < self.cols.length(); c = c + 1 {
      let col = self.cols.unsafe_get(c)
      col.set(tid, col.get(last))
    }
    self.epochs.set(tid, self.epochs.get(last))
    if self.has_widen {
      self.upgrades.set(tid, self.upgrades.get(last))
    }
    if self.has_proofs {
      self.proofs.set(tid, self.proofs.get(last))
    }
  }
  self.len = last
  // Invalidate affected Zone Map pages BEFORE truncating to exact `live_pages`
  self.zone_on_remove(tid, last)
  // Step 4: Shrink `pk_slots` with 25% hysteresis (`len <= cap / 4`, or 0 when empty)
  let old_cap = self.pk_slots.length()
  let mut target_cap = old_cap
  if self.len == 0 {
    target_cap = 0
  } else {
    while target_cap > 16 && self.len <= target_cap >> 2 {
      target_cap = target_cap >> 1
    }
  }
  if target_cap < old_cap {
    if target_cap == 0 {
      self.pk_slots = []
      self.pk_mask = -1
    } else {
      let nmask = target_cap - 1
      let nslots = FixedArray::make(target_cap, -1)
      for t = 0; t < self.len; t = t + 1 {
        let h = hash_row_pk(self.cols, self.key_arity, t)
        let mut p = (h & nmask.reinterpret_as_uint()).reinterpret_as_int()
        while nslots.unsafe_get(p) != -1 {
          p = (p + 1) & nmask
        }
        nslots.unsafe_set(p, t)
      }
      self.pk_slots = nslots
      self.pk_mask = nmask
    }
    budget.refund(old_cap - target_cap)
  }
  // Step 5: Shrink SoA pages to exact canonical paged capacity (prevents arena_cells drift)
  let target_row_cap = compute_paged_cap_for(self.len)
  if target_row_cap < self.row_cap {
    let freed_rows = self.row_cap - target_row_cap
    for c = 0; c < self.cols.length(); c = c + 1 {
      self.cols.unsafe_get(c).shrink_to(target_row_cap, self.len)
    }
    self.epochs.shrink_to(target_row_cap, self.len, 0)
    if self.has_widen {
      self.upgrades.shrink_to(target_row_cap, self.len, 0)
    }
    if self.has_proofs {
      self.proofs.shrink_to(target_row_cap, self.len, -1)
    }
    vt.refund_ext(freed_rows * self.col_count_for_arena())
    self.row_cap = target_row_cap
  }
  if self.len == 0 {
    self.max_epoch = 0
  }
}

///|
/// Releases all SoA pages, `pk_slots`, and secondary `FlatHashIndex`es for `self`,
/// refunding exact freed counts to `vt.ext_arena_cells` and `budget`.
/// Does NOT touch `self.edb` (EDB truth is preserved across `clear_derived`/recompute).
fn Table::clear_release(
  self : Table,
  vt : ValTable,
  budget : IndexBudget,
) -> Int32 {
  let old_len = self.len
  for idx in self.indexes {
    idx.clear_release(budget)
  }
  if self.row_cap > 0 {
    vt.refund_ext(self.row_cap * self.col_count_for_arena())
    for c = 0; c < self.cols.length(); c = c + 1 {
      self.cols.unsafe_get(c).clear()
    }
    self.epochs.clear()
    if self.has_widen {
      self.upgrades.clear()
    }
    if self.has_proofs {
      self.proofs.clear()
    }
    self.row_cap = 0
  }
  if self.pk_slots.length() > 0 {
    budget.refund(self.pk_slots.length())
    self.pk_slots = []
    self.pk_mask = -1
  }
  self.len = 0
  self.zone_clear_all()
  self.max_epoch = 0
  self.delta_tids.clear()
  self.delta_epoch = -1
  self.val_version += 1
  old_len
}

///|
/// Compares two rows strictly by canonical logical primary-key order (`0 ..< key_arity`).
fn Table::compare_keys(
  self : Table,
  vt : ValTable,
  tid_a : Int32,
  tid_b : Int32,
  memo : SetSortMemo,
) -> Int32 {
  for c = 0; c < self.key_arity; c = c + 1 {
    let col = self.cols.unsafe_get(c)
    let cmp = vt.semantic_compare_memo(col.get(tid_a), col.get(tid_b), memo)
    if cmp != 0 {
      return cmp
    }
  }
  0
}

///|
/// Extracts an immutable row snapshot `FixedArray[ValId]` for `RowView`.
fn Table::snapshot_row(self : Table, tid : Int32) -> FixedArray[ValId] {
  let n = self.cols.length()
  let out = FixedArray::make(n, val_bottom)
  for c = 0; c < n; c = c + 1 {
    out.unsafe_set(c, self.cols.unsafe_get(c).get(tid))
  }
  out
}

///|
/// Deep-clones all columnar pages, `pk_slots`, `delta_tids`, `EdbStore`, and
/// secondary `FlatHashIndex`es so forked engines share zero mutable storage.
fn Table::clone(self : Table) -> Table {
  let edb_cp : EdbStore? = match self.edb {
    None => None
    Some(e) => Some(e.clone())
  }
  {
    id: self.id,
    name: self.name,
    key_arity: self.key_arity,
    lat_kind: self.lat_kind,
    has_widen: self.has_widen,
    has_proofs: self.has_proofs,
    is_pure_edb: self.is_pure_edb,
    cols: Array::makei(self.cols.length(), i => self.cols[i].clone()),
    zone_maps: Array::makei(self.zone_maps.length(), i => {
      match self.zone_maps[i] {
        Some(zm) => Some(zm.clone())
        None => None
      }
    }),
    epochs: self.epochs.clone(),
    upgrades: self.upgrades.clone(),
    proofs: self.proofs.clone(),
    len: self.len,
    row_cap: self.row_cap,
    max_epoch: self.max_epoch,
    val_version: self.val_version,
    pk_slots: self.pk_slots.copy(),
    pk_mask: self.pk_mask,
    delta_tids: self.delta_tids.copy(),
    delta_epoch: self.delta_epoch,
    edb: edb_cp,
    indexes: Array::makei(self.indexes.length(), i => self.indexes[i].clone()),
  }
}

///|
/// Zero-`BigInt` 128-bit two's-complement accumulator for exact `Int` `agg sum`.
/// Order-independent across all permutations (e.g. `[MIN, MIN, MAX, MAX] -> -2L`).
priv struct Int128Acc {
  mut hi : Int64
  mut lo : UInt64
}

///|
fn new_int128_acc() -> Int128Acc {
  { hi: 0L, lo: 0UL, }
}

///|
fn Int128Acc::add(self : Int128Acc, x : Int64) -> Unit {
  let x_lo = x.reinterpret_as_uint64()
  let x_hi = if x < 0L { -1L } else { 0L }
  let next_lo = self.lo + x_lo
  let carry = if next_lo < self.lo { 1L } else { 0L }
  self.lo = next_lo
  self.hi = self.hi + x_hi + carry
}

///|
fn Int128Acc::to_i64(self : Int128Acc) -> Int64 raise DatalogError {
  let res = self.lo.reinterpret_as_int64()
  let expected_hi = if res < 0L { -1L } else { 0L }
  if self.hi != expected_hi {
    raise DatalogError::integer_overflow("Int64 overflow in `agg sum`")
  }
  res
}
