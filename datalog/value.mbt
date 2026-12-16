///|
/// Public runtime value exchanged at the `latticelog` API boundary.
///
/// Note: `Bottom` (key absence) is strictly internal and never represented in
/// active tuples or user callbacks.
#derive(Eq, @debug.Debug)
pub(all) enum Value {
  /// 64-bit signed integer.
  Int(Int64)
  /// Canonical finite IEEE-754 double (`-0.0` normalized to `+0.0`).
  Float(Double)
  /// Boolean value.
  Bool(Bool)
  /// UTF-16 string.
  Str(String)
  /// Canonical sorted set of values (for `SetUnion` lattices and `set[...]` literals).
  Set(Array[Value])
  /// Explicitly stored empty interval (`Bottom < IntervalEmpty < Interval(lo, hi)`).
  IntervalEmpty
  /// Closed integer interval (`None` denotes `-infinity` for `lo`, `+infinity` for `hi`).
  Interval(lo~ : Int64?, hi~ : Int64?)
  /// Top element of a `Flat` lattice.
  Top
  /// User-defined structured custom value for custom lattices.
  Custom(tag~ : Int32, payload~ : Bytes)
}

///|
/// Canonical 32-bit tagged value handle (`[31:29]` tag, `[28:0]` payload).
///
/// Inside a single `ValTable`, two values are equal iff their `ValId`s are
/// bit-identical (`a == b` is a single 32-bit comparison).
#derive(Eq)
priv struct ValId(UInt32)

///|
const TAG_SHIFT : Int32 = 29

///|
const PAYLOAD_MASK : UInt32 = 0x1FFF_FFFFU

///|
const TAG_INLINE_INT : UInt32 = 0U

///|
const TAG_SPECIAL : UInt32 = 1U

///|
const TAG_STR : UInt32 = 2U

///|
const TAG_BIG_INT : UInt32 = 3U

///|
const TAG_FLOAT : UInt32 = 4U

///|
const TAG_SET : UInt32 = 5U

///|
const TAG_INTERVAL : UInt32 = 6U

///|
const TAG_EXT : UInt32 = 7U

///|
const INLINE_INT_MIN : Int64 = -268_435_456L // -2^28

///|
const INLINE_INT_MAX : Int64 = 268_435_455L // 2^28 - 1

///|
let val_false : ValId = ValId((TAG_SPECIAL << TAG_SHIFT) | 0U)

///|
let val_true : ValId = ValId((TAG_SPECIAL << TAG_SHIFT) | 1U)

///|
/// Strictly internal key-absence sentinel; never stored in active rows.
let val_bottom : ValId = ValId((TAG_SPECIAL << TAG_SHIFT) | 2U)

///|
/// Top element for `Flat` lattices.
let val_top : ValId = ValId((TAG_SPECIAL << TAG_SHIFT) | 3U)

///|
/// Immediate sentinel for `Interval::Empty` (`val_bottom < val_interval_empty < [a, b]`).
let val_interval_empty : ValId = ValId((TAG_SPECIAL << TAG_SHIFT) | 4U)

///|
/// Pre-populated slot 0 in `set_pool` representing `set[]`.
let val_empty_set : ValId = ValId(TAG_SET << TAG_SHIFT)

///|
/// Pre-populated slot 0 in `interval_pool` representing `[-infinity, +infinity]`.
let val_interval_top : ValId = ValId(TAG_INTERVAL << TAG_SHIFT)

///|
const MAX_POOL_IDX : Int32 = 536_870_911

///|
const MAX_SLOT_CAP : Int32 = 0x4000_0000

///|
const IV_FLAG_LO_NEG_INF : Byte = b'\x01'

///|
const IV_FLAG_HI_POS_INF : Byte = b'\x02'

///|
fn ValId::tag(self : ValId) -> UInt32 {
  self.0 >> TAG_SHIFT
}

///|
fn ValId::payload(self : ValId) -> Int32 {
  (self.0 & PAYLOAD_MASK).reinterpret_as_int()
}

///|
fn make_valid(tag : UInt32, idx : Int32) -> ValId {
  ValId((tag << TAG_SHIFT) | (idx.reinterpret_as_uint() & PAYLOAD_MASK))
}

///|
fn pack_inline_int(v : Int64) -> ValId {
  ValId(v.to_uint() & PAYLOAD_MASK)
}

///|
fn unpack_inline_int(id : ValId) -> Int64 {
  ((id.0 << 3).reinterpret_as_int() >> 3).to_int64()
}

///|
priv struct CustomEntry {
  tag : Int32
  payload : Bytes
}

///|
/// Centralized hash-consed arena storing all non-inline values for an `Engine`.
///
/// Guarantees canonical unique encoding across all 4 MoonBit backends using
/// fixed-seed open-addressed `Int32` slot tables (zero cyclic RC references).
priv struct ValTable {
  // Budgets (ValTable pools + external SoA/edb_raw share one `max_arena_cells` ceiling)
  max_arena_cells : Int32
  max_string_bytes : Int32
  mut arena_cells : Int32
  mut ext_arena_cells : Int32
  mut string_bytes : Int32
  // String interning pool (UTF-16 deterministic)
  strings : Array[String]
  mut str_slots : FixedArray[Int32]
  mut str_mask : Int32
  // Overflow Int64 pool (strictly outside [-2^28, 2^28 - 1])
  int64s : Array[Int64]
  mut i64_slots : FixedArray[Int32]
  mut i64_mask : Int32
  // Canonical finite Double pool (keyed by reinterpret_as_uint64)
  floats : Array[Double]
  float_bits : Array[UInt64]
  mut f64_slots : FixedArray[Int32]
  mut f64_mask : Int32
  // CSR flat Set pool: set i is set_elems[set_offsets[i] ..< set_offsets[i+1]]
  set_elems : Array[ValId]
  set_offsets : Array[Int32]
  mut set_slots : FixedArray[Int32]
  mut set_mask : Int32
  // Parallel flat Interval pool
  iv_lo : Array[Int64]
  iv_hi : Array[Int64]
  iv_flags : Array[Byte]
  mut iv_slots : FixedArray[Int32]
  mut iv_mask : Int32
  // Custom value pool
  exts : Array[CustomEntry]
  mut ext_slots : FixedArray[Int32]
  mut ext_mask : Int32
}

///|
fn new_val_table(
  max_arena_cells~ : Int32 = 4_000_000,
  max_string_bytes~ : Int32 = 32_000_000,
) -> ValTable {
  let init_cap = 64
  let init_mask = init_cap - 1
  let set_offsets : Array[Int32] = [0, 0] // slot 0 = empty set []
  let set_slots = FixedArray::make(init_cap, -1)
  let empty_h = finalize_hash(mix_u32(HASH_SEED, 0U))
  set_slots[(empty_h & init_mask.reinterpret_as_uint()).reinterpret_as_int()] = 0
  // Pre-populate slot 0 in interval_pool as [-infinity, +infinity] (`val_interval_top`)
  let top_flags = IV_FLAG_LO_NEG_INF | IV_FLAG_HI_POS_INF
  let iv_lo : Array[Int64] = [0L]
  let iv_hi : Array[Int64] = [0L]
  let iv_flags : Array[Byte] = [top_flags]
  let iv_slots = FixedArray::make(init_cap, -1)
  let mut top_h = mix_u32(HASH_SEED, top_flags.to_uint())
  top_h = mix_u64(top_h, 0UL)
  top_h = mix_u64(top_h, 0UL)
  top_h = finalize_hash(top_h)
  iv_slots[(top_h & init_mask.reinterpret_as_uint()).reinterpret_as_int()] = 0
  {
    max_arena_cells,
    max_string_bytes,
    arena_cells: 4,
    ext_arena_cells: 0,
    string_bytes: 0,
    strings: [],
    str_slots: FixedArray::make(init_cap, -1),
    str_mask: init_mask,
    int64s: [],
    i64_slots: FixedArray::make(init_cap, -1),
    i64_mask: init_mask,
    floats: [],
    float_bits: [],
    f64_slots: FixedArray::make(init_cap, -1),
    f64_mask: init_mask,
    set_elems: [],
    set_offsets,
    set_slots,
    set_mask: init_mask,
    iv_lo,
    iv_hi,
    iv_flags,
    iv_slots,
    iv_mask: init_mask,
    exts: [],
    ext_slots: FixedArray::make(init_cap, -1),
    ext_mask: init_mask,
  }
}

///|
fn need_rehash(count : Int32, mask : Int32) -> Bool {
  let cap = mask + 1
  count >= cap - (cap >> 2)
}

///|
fn ValTable::next_rehash_cap(
  self : ValTable,
  mask : Int32,
) -> Int32 raise DatalogError {
  let old_cap = mask + 1
  if old_cap >= MAX_SLOT_CAP {
    raise DatalogError::resource_limit("max_arena_cells", self.max_arena_cells)
  }
  old_cap * 2
}

///|
fn ValTable::check_pool_idx(
  self : ValTable,
  idx : Int32,
) -> Unit raise DatalogError {
  if idx >= MAX_POOL_IDX {
    raise DatalogError::resource_limit("max_arena_cells", self.max_arena_cells)
  }
}

///|
/// Atomically validates BOTH shared `max_arena_cells` (`arena_cells + ext_arena_cells`)
/// and `max_string_bytes` budgets before mutating either counter.
fn ValTable::check_and_charge(
  self : ValTable,
  arena_units : Int32,
  utf16_len : Int32,
) -> Unit raise DatalogError {
  if utf16_len < 0 || utf16_len > 0x3FFF_FFFF {
    raise DatalogError::resource_limit(
      "max_string_bytes",
      self.max_string_bytes,
    )
  }
  let bytes = utf16_len * 2
  let next_str = self.string_bytes + bytes
  if next_str > self.max_string_bytes || next_str < self.string_bytes {
    raise DatalogError::resource_limit(
      "max_string_bytes",
      self.max_string_bytes,
    )
  }
  let cur_total = self.arena_cells + self.ext_arena_cells
  let next_total = cur_total + arena_units
  if arena_units < 0 ||
    next_total > self.max_arena_cells ||
    next_total < cur_total {
    raise DatalogError::resource_limit("max_arena_cells", self.max_arena_cells)
  }
  self.string_bytes = next_str
  self.arena_cells = self.arena_cells + arena_units
}

///|
fn ValTable::charge_arena(
  self : ValTable,
  units : Int32,
) -> Unit raise DatalogError {
  self.check_and_charge(units, 0)
}

///|
/// Pre-checks whether `units` external SoA / `edb_raw` cells fit under `max_arena_cells`.
fn ValTable::check_ext_budget(
  self : ValTable,
  units : Int32,
) -> Unit raise DatalogError {
  if units <= 0 {
    return
  }
  let cur_total = self.arena_cells + self.ext_arena_cells
  let next_total = cur_total + units
  if next_total > self.max_arena_cells || next_total < cur_total {
    raise DatalogError::resource_limit("max_arena_cells", self.max_arena_cells)
  }
}

///|
/// Charges external SoA / `edb_raw` cells against the shared `max_arena_cells` ceiling.
/// Kept separate from `arena_cells` so `ValTable::rollback_to` never clobbers live SoA counts.
fn ValTable::charge_ext(
  self : ValTable,
  units : Int32,
) -> Unit raise DatalogError {
  if units <= 0 {
    return
  }
  self.check_ext_budget(units)
  self.ext_arena_cells = self.ext_arena_cells + units
}

///|
/// Refunds freed external SoA / `edb_raw` cells.
fn ValTable::refund_ext(self : ValTable, units : Int32) -> Unit {
  if units <= 0 {
    return
  }
  let next = self.ext_arena_cells - units
  self.ext_arena_cells = if next < 0 { 0 } else { next }
}

///|
fn ValTable::total_arena_cells(self : ValTable) -> Int32 {
  self.arena_cells + self.ext_arena_cells
}

///|
fn ValTable::intern_bool(b : Bool) -> ValId {
  if b {
    val_true
  } else {
    val_false
  }
}

///|
fn ValTable::rehash_str(self : ValTable) -> Unit raise DatalogError {
  let new_cap = self.next_rehash_cap(self.str_mask)
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for id = 0; id < self.strings.length(); id = id + 1 {
    let h = hash_str_utf16(self.strings[id])
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots[pos] != -1 {
      pos = (pos + 1) & new_mask
    }
    slots[pos] = id
  }
  self.str_slots = slots
  self.str_mask = new_mask
}

///|
/// Interns a `StringView` with zero allocation on cache hit and atomic budget charge.
fn ValTable::intern_str_view(
  self : ValTable,
  sv : StringView,
) -> ValId raise DatalogError {
  let h = hash_str_view_utf16(sv)
  let mask = self.str_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.str_slots[pos]
    if id == -1 {
      let idx = self.strings.length()
      self.check_pool_idx(idx)
      self.check_and_charge(1, sv.length())
      self.strings.push(sv.to_owned())
      self.str_slots[pos] = idx
      if need_rehash(idx + 1, self.str_mask) {
        self.rehash_str()
      }
      return make_valid(TAG_STR, idx)
    }
    if sv.equal_to_string(self.strings[id]) {
      return make_valid(TAG_STR, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
fn ValTable::intern_str(
  self : ValTable,
  s : String,
) -> ValId raise DatalogError {
  self.intern_str_view(s)
}

///|
fn str_equals_concat(cand : String, a : String, b : String) -> Bool {
  let la = a.length()
  let lb = b.length()
  if cand.length() != la + lb {
    return false
  }
  for i = 0; i < la; i = i + 1 {
    if cand.unsafe_get(i) != a.unsafe_get(i) {
      return false
    }
  }
  for j = 0; j < lb; j = j + 1 {
    if cand.unsafe_get(la + j) != b.unsafe_get(j) {
      return false
    }
  }
  true
}

///|
/// Concatenates two interned strings with zero-allocation cache-hit lookup and
/// atomic `max_arena_cells`/`max_string_bytes` checks BEFORE allocating `sa + sb`.
fn ValTable::concat_str(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  if a.tag() != TAG_STR || b.tag() != TAG_STR {
    abort("internal invariant violated: concat_str requires TAG_STR operands")
  }
  let sa = self.strings[a.payload()]
  let sb = self.strings[b.payload()]
  if sa.length() == 0 {
    return b
  }
  if sb.length() == 0 {
    return a
  }
  let total_len = sa.length() + sb.length()
  if total_len < sa.length() || total_len > 0x3FFF_FFFF {
    raise DatalogError::resource_limit(
      "max_string_bytes",
      self.max_string_bytes,
    )
  }
  let mut h = mix_u32(HASH_SEED, total_len.reinterpret_as_uint())
  for i = 0; i < sa.length(); i = i + 1 {
    h = mix_u32(h, sa.unsafe_get(i).to_uint())
  }
  for j = 0; j < sb.length(); j = j + 1 {
    h = mix_u32(h, sb.unsafe_get(j).to_uint())
  }
  h = finalize_hash(h)
  let mask = self.str_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.str_slots[pos]
    if id == -1 {
      let idx = self.strings.length()
      self.check_pool_idx(idx)
      self.check_and_charge(1, total_len)
      self.strings.push(sa + sb)
      self.str_slots[pos] = idx
      if need_rehash(idx + 1, self.str_mask) {
        self.rehash_str()
      }
      return make_valid(TAG_STR, idx)
    }
    if str_equals_concat(self.strings[id], sa, sb) {
      return make_valid(TAG_STR, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
fn ValTable::rehash_i64(self : ValTable) -> Unit raise DatalogError {
  let new_cap = self.next_rehash_cap(self.i64_mask)
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for id = 0; id < self.int64s.length(); id = id + 1 {
    let h = finalize_hash(
      mix_u64(HASH_SEED, self.int64s[id].reinterpret_as_uint64()),
    )
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots[pos] != -1 {
      pos = (pos + 1) & new_mask
    }
    slots[pos] = id
  }
  self.i64_slots = slots
  self.i64_mask = new_mask
}

///|
/// Canonical integer interning: prefers inline 29-bit signed encoding,
/// overflowing strictly outside `[-2^28, 2^28 - 1]` into the hash-consed arena.
fn ValTable::intern_int(self : ValTable, v : Int64) -> ValId raise DatalogError {
  if v >= INLINE_INT_MIN && v <= INLINE_INT_MAX {
    return pack_inline_int(v)
  }
  let h = finalize_hash(mix_u64(HASH_SEED, v.reinterpret_as_uint64()))
  let mask = self.i64_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.i64_slots[pos]
    if id == -1 {
      let idx = self.int64s.length()
      self.check_pool_idx(idx)
      self.charge_arena(2)
      self.int64s.push(v)
      self.i64_slots[pos] = idx
      if need_rehash(idx + 1, self.i64_mask) {
        self.rehash_i64()
      }
      return make_valid(TAG_BIG_INT, idx)
    }
    if self.int64s[id] == v {
      return make_valid(TAG_BIG_INT, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
fn ValTable::rehash_f64(self : ValTable) -> Unit raise DatalogError {
  let new_cap = self.next_rehash_cap(self.f64_mask)
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for id = 0; id < self.float_bits.length(); id = id + 1 {
    let h = finalize_hash(mix_u64(HASH_SEED, self.float_bits[id]))
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots[pos] != -1 {
      pos = (pos + 1) & new_mask
    }
    slots[pos] = id
  }
  self.f64_slots = slots
  self.f64_mask = new_mask
}

///|
/// Canonical finite float interning (`-0.0 -> +0.0`, rejects `NaN`/`±Infinity`).
fn ValTable::intern_float(
  self : ValTable,
  d : Double,
) -> ValId raise DatalogError {
  let c = canon_float(d)
  let bits = c.reinterpret_as_uint64()
  let h = finalize_hash(mix_u64(HASH_SEED, bits))
  let mask = self.f64_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.f64_slots[pos]
    if id == -1 {
      let idx = self.floats.length()
      self.check_pool_idx(idx)
      self.charge_arena(2)
      self.floats.push(c)
      self.float_bits.push(bits)
      self.f64_slots[pos] = idx
      if need_rehash(idx + 1, self.f64_mask) {
        self.rehash_f64()
      }
      return make_valid(TAG_FLOAT, idx)
    }
    if self.float_bits[id] == bits {
      return make_valid(TAG_FLOAT, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
fn hash_valid_slice(xs : ArrayView[ValId]) -> UInt32 {
  let mut h = mix_u32(HASH_SEED, xs.length().reinterpret_as_uint())
  for x in xs {
    h = mix_u32(h, x.0)
  }
  finalize_hash(h)
}

///|
fn ValTable::set_equals_slice(
  self : ValTable,
  set_id : Int32,
  xs : ArrayView[ValId],
) -> Bool {
  let start = self.set_offsets[set_id]
  let end = self.set_offsets[set_id + 1]
  if end - start != xs.length() {
    return false
  }
  for i = 0; i < xs.length(); i = i + 1 {
    if self.set_elems[start + i] != xs[i] {
      return false
    }
  }
  true
}

///|
fn ValTable::rehash_set(self : ValTable) -> Unit raise DatalogError {
  let count = self.set_offsets.length() - 1
  let new_cap = self.next_rehash_cap(self.set_mask)
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for id = 0; id < count; id = id + 1 {
    let start = self.set_offsets[id]
    let end = self.set_offsets[id + 1]
    let mut h = mix_u32(HASH_SEED, (end - start).reinterpret_as_uint())
    for i = start; i < end; i = i + 1 {
      h = mix_u32(h, self.set_elems[i].0)
    }
    h = finalize_hash(h)
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots[pos] != -1 {
      pos = (pos + 1) & new_mask
    }
    slots[pos] = id
  }
  self.set_slots = slots
  self.set_mask = new_mask
}

///|
/// Interns a strictly sorted, deduplicated slice of `ValId`s into the CSR pool.
fn ValTable::intern_sorted_set(
  self : ValTable,
  xs : ArrayView[ValId],
) -> ValId raise DatalogError {
  if xs.length() == 0 {
    return val_empty_set
  }
  let h = hash_valid_slice(xs)
  let mask = self.set_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.set_slots[pos]
    if id == -1 {
      let idx = self.set_offsets.length() - 1
      self.check_pool_idx(idx)
      self.charge_arena(xs.length() + 1)
      for x in xs {
        self.set_elems.push(x)
      }
      self.set_offsets.push(self.set_elems.length())
      self.set_slots[pos] = idx
      if need_rehash(idx + 1, self.set_mask) {
        self.rehash_set()
      }
      return make_valid(TAG_SET, idx)
    }
    if self.set_equals_slice(id, xs) {
      return make_valid(TAG_SET, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
/// Interns an arbitrary `ArrayView[ValId]` as a canonical deduplicated set.
fn ValTable::intern_set(
  self : ValTable,
  raw : ArrayView[ValId],
) -> ValId raise DatalogError {
  if raw.length() == 0 {
    return val_empty_set
  }
  let buf : Array[ValId] = Array(capacity=raw.length())
  for x in raw {
    buf.push(x)
  }
  buf.sort_by(fn(a, b) { a.0.compare(b.0) })
  let dedup : Array[ValId] = Array(capacity=buf.length())
  for x in buf {
    if dedup.length() == 0 || dedup[dedup.length() - 1] != x {
      dedup.push(x)
    }
  }
  self.intern_sorted_set(dedup)
}

///|
fn ValTable::rehash_iv(self : ValTable) -> Unit raise DatalogError {
  let new_cap = self.next_rehash_cap(self.iv_mask)
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for id = 0; id < self.iv_flags.length(); id = id + 1 {
    let mut h = mix_u32(HASH_SEED, self.iv_flags[id].to_uint())
    h = mix_u64(h, self.iv_lo[id].reinterpret_as_uint64())
    h = mix_u64(h, self.iv_hi[id].reinterpret_as_uint64())
    h = finalize_hash(h)
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots[pos] != -1 {
      pos = (pos + 1) & new_mask
    }
    slots[pos] = id
  }
  self.iv_slots = slots
  self.iv_mask = new_mask
}

///|
/// Interns a closed interval; normalizes finite `lo > hi` to `val_interval_empty`
/// and hits pre-interned `val_interval_top` for `[-infinity, +infinity]`.
fn ValTable::intern_interval(
  self : ValTable,
  lo : Int64?,
  hi : Int64?,
) -> ValId raise DatalogError {
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  let mut hi_v = 0L
  match lo {
    None => flags = flags | IV_FLAG_LO_NEG_INF
    Some(a) => lo_v = a
  }
  match hi {
    None => flags = flags | IV_FLAG_HI_POS_INF
    Some(b) => hi_v = b
  }
  if flags == (IV_FLAG_LO_NEG_INF | IV_FLAG_HI_POS_INF) {
    return val_interval_top
  }
  if flags == b'\x00' && lo_v > hi_v {
    return val_interval_empty
  }
  let mut h = mix_u32(HASH_SEED, flags.to_uint())
  h = mix_u64(h, lo_v.reinterpret_as_uint64())
  h = mix_u64(h, hi_v.reinterpret_as_uint64())
  h = finalize_hash(h)
  let mask = self.iv_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.iv_slots[pos]
    if id == -1 {
      let idx = self.iv_flags.length()
      self.check_pool_idx(idx)
      self.charge_arena(3)
      self.iv_lo.push(lo_v)
      self.iv_hi.push(hi_v)
      self.iv_flags.push(flags)
      self.iv_slots[pos] = idx
      if need_rehash(idx + 1, self.iv_mask) {
        self.rehash_iv()
      }
      return make_valid(TAG_INTERVAL, idx)
    }
    if self.iv_flags[id] == flags &&
      self.iv_lo[id] == lo_v &&
      self.iv_hi[id] == hi_v {
      return make_valid(TAG_INTERVAL, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
fn ValTable::rehash_ext(self : ValTable) -> Unit raise DatalogError {
  let new_cap = self.next_rehash_cap(self.ext_mask)
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for id = 0; id < self.exts.length(); id = id + 1 {
    let e = self.exts[id]
    let h = hash_bytes(e.tag, e.payload)
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots[pos] != -1 {
      pos = (pos + 1) & new_mask
    }
    slots[pos] = id
  }
  self.ext_slots = slots
  self.ext_mask = new_mask
}

///|
fn ValTable::intern_custom(
  self : ValTable,
  tag : Int32,
  payload : Bytes,
) -> ValId raise DatalogError {
  let h = hash_bytes(tag, payload)
  let mask = self.ext_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let id = self.ext_slots[pos]
    if id == -1 {
      let idx = self.exts.length()
      self.check_pool_idx(idx)
      self.charge_arena(payload.length() / 4 + 2)
      self.exts.push({ tag, payload, })
      self.ext_slots[pos] = idx
      if need_rehash(idx + 1, self.ext_mask) {
        self.rehash_ext()
      }
      return make_valid(TAG_EXT, idx)
    }
    let existing = self.exts[id]
    if existing.tag == tag && existing.payload == payload {
      return make_valid(TAG_EXT, id)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
/// Interns a public `Value` into its canonical 32-bit `ValId`.
fn ValTable::intern_value(
  self : ValTable,
  v : Value,
) -> ValId raise DatalogError {
  match v {
    Int(i) => self.intern_int(i)
    Float(d) => self.intern_float(d)
    Bool(b) => ValTable::intern_bool(b)
    Str(s) => self.intern_str(s)
    Set(xs) => {
      let ids : Array[ValId] = Array(capacity=xs.length())
      for x in xs {
        ids.push(self.intern_value(x))
      }
      self.intern_set(ids)
    }
    IntervalEmpty => val_interval_empty
    Interval(lo~, hi~) => self.intern_interval(lo, hi)
    Top => val_top
    Custom(tag~, payload~) => self.intern_custom(tag, payload)
  }
}

///|
/// Pure read-only lookup of a public `Value` (zero pool mutation, zero budget charge).
/// Validates and canonicalizes ALL nested values (e.g. rejects `NaN`/`±Inf` even when
/// an earlier sibling element is absent from the pool).
fn ValTable::lookup_value(
  self : ValTable,
  v : Value,
) -> ValId? raise DatalogError {
  match v {
    Int(i) => {
      if i >= INLINE_INT_MIN && i <= INLINE_INT_MAX {
        return Some(pack_inline_int(i))
      }
      let h = finalize_hash(mix_u64(HASH_SEED, i.reinterpret_as_uint64()))
      let mask = self.i64_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.i64_slots[pos]
        if id == -1 {
          return None
        }
        if self.int64s[id] == i {
          return Some(make_valid(TAG_BIG_INT, id))
        }
        pos = (pos + 1) & mask
      }
      None
    }
    Float(d) => {
      let c = canon_float(d)
      let bits = c.reinterpret_as_uint64()
      let h = finalize_hash(mix_u64(HASH_SEED, bits))
      let mask = self.f64_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.f64_slots[pos]
        if id == -1 {
          return None
        }
        if self.float_bits[id] == bits {
          return Some(make_valid(TAG_FLOAT, id))
        }
        pos = (pos + 1) & mask
      }
      None
    }
    Bool(b) => Some(ValTable::intern_bool(b))
    Str(s) => {
      let h = hash_str_utf16(s)
      let mask = self.str_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.str_slots[pos]
        if id == -1 {
          return None
        }
        if self.strings[id] == s {
          return Some(make_valid(TAG_STR, id))
        }
        pos = (pos + 1) & mask
      }
      None
    }
    Set(xs) => {
      if xs.length() == 0 {
        return Some(val_empty_set)
      }
      let ids : Array[ValId] = Array(capacity=xs.length())
      let mut all_found = true
      for x in xs {
        match self.lookup_value(x) {
          Some(id) => ids.push(id)
          None => all_found = false
        }
      }
      if !all_found {
        return None
      }
      ids.sort_by((a, b) => a.0.compare(b.0))
      let dedup : Array[ValId] = Array(capacity=ids.length())
      for x in ids {
        if dedup.length() == 0 || dedup[dedup.length() - 1] != x {
          dedup.push(x)
        }
      }
      let h = hash_valid_slice(dedup)
      let mask = self.set_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.set_slots[pos]
        if id == -1 {
          return None
        }
        if self.set_equals_slice(id, dedup) {
          return Some(make_valid(TAG_SET, id))
        }
        pos = (pos + 1) & mask
      }
      None
    }
    IntervalEmpty => Some(val_interval_empty)
    Interval(lo~, hi~) => {
      let mut flags : Byte = b'\x00'
      let mut lo_v = 0L
      let mut hi_v = 0L
      match lo {
        None => flags = flags | IV_FLAG_LO_NEG_INF
        Some(a) => lo_v = a
      }
      match hi {
        None => flags = flags | IV_FLAG_HI_POS_INF
        Some(b) => hi_v = b
      }
      if flags == (IV_FLAG_LO_NEG_INF | IV_FLAG_HI_POS_INF) {
        return Some(val_interval_top)
      }
      if flags == b'\x00' && lo_v > hi_v {
        return Some(val_interval_empty)
      }
      let mut h = mix_u32(HASH_SEED, flags.to_uint())
      h = mix_u64(h, lo_v.reinterpret_as_uint64())
      h = mix_u64(h, hi_v.reinterpret_as_uint64())
      h = finalize_hash(h)
      let mask = self.iv_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.iv_slots[pos]
        if id == -1 {
          return None
        }
        if self.iv_flags[id] == flags &&
          self.iv_lo[id] == lo_v &&
          self.iv_hi[id] == hi_v {
          return Some(make_valid(TAG_INTERVAL, id))
        }
        pos = (pos + 1) & mask
      }
      None
    }
    Top => Some(val_top)
    Custom(tag~, payload~) => {
      let h = hash_bytes(tag, payload)
      let mask = self.ext_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.ext_slots[pos]
        if id == -1 {
          return None
        }
        let existing = self.exts[id]
        if existing.tag == tag && existing.payload == payload {
          return Some(make_valid(TAG_EXT, id))
        }
        pos = (pos + 1) & mask
      }
      None
    }
  }
}

///|
/// High-water-mark snapshot of `ValTable`'s 6 interning pools for infallible
/// transactional rollback (does NOT capture or overwrite `ext_arena_cells`).
priv struct ValTableSnapshot {
  arena_cells : Int32
  string_bytes : Int32
  strings_len : Int32
  int64s_len : Int32
  floats_len : Int32
  sets_len : Int32
  set_elems_len : Int32
  ivs_len : Int32
  exts_len : Int32
}

///|
fn vt_slot_cap_for(count : Int32) -> Int32 {
  let mut cap = 64
  while count >= cap - (cap >> 2) && cap < MAX_SLOT_CAP {
    cap = cap * 2
  }
  cap
}

///|
fn ValTable::snapshot(self : ValTable) -> ValTableSnapshot {
  {
    arena_cells: self.arena_cells,
    string_bytes: self.string_bytes,
    strings_len: self.strings.length(),
    int64s_len: self.int64s.length(),
    floats_len: self.floats.length(),
    sets_len: self.set_offsets.length() - 1,
    set_elems_len: self.set_elems.length(),
    ivs_len: self.iv_flags.length(),
    exts_len: self.exts.length(),
  }
}

///|
/// Truncates all 6 interning pools back to `snap`, rebuilds & shrinks every
/// modified open-addressed slot table, and restores `arena_cells`/`string_bytes`
/// without touching `ext_arena_cells`.
fn ValTable::rollback_to(self : ValTable, snap : ValTableSnapshot) -> Unit {
  if self.strings.length() > snap.strings_len {
    while self.strings.length() > snap.strings_len {
      ignore(self.strings.pop())
    }
    let cap = vt_slot_cap_for(snap.strings_len)
    let mask = cap - 1
    let slots = FixedArray::make(cap, -1)
    for id = 0; id < snap.strings_len; id = id + 1 {
      let h = hash_str_utf16(self.strings[id])
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while slots[pos] != -1 {
        pos = (pos + 1) & mask
      }
      slots[pos] = id
    }
    self.str_slots = slots
    self.str_mask = mask
  }
  if self.int64s.length() > snap.int64s_len {
    while self.int64s.length() > snap.int64s_len {
      ignore(self.int64s.pop())
    }
    let cap = vt_slot_cap_for(snap.int64s_len)
    let mask = cap - 1
    let slots = FixedArray::make(cap, -1)
    for id = 0; id < snap.int64s_len; id = id + 1 {
      let h = finalize_hash(
        mix_u64(HASH_SEED, self.int64s[id].reinterpret_as_uint64()),
      )
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while slots[pos] != -1 {
        pos = (pos + 1) & mask
      }
      slots[pos] = id
    }
    self.i64_slots = slots
    self.i64_mask = mask
  }
  if self.floats.length() > snap.floats_len {
    while self.floats.length() > snap.floats_len {
      ignore(self.floats.pop())
      ignore(self.float_bits.pop())
    }
    let cap = vt_slot_cap_for(snap.floats_len)
    let mask = cap - 1
    let slots = FixedArray::make(cap, -1)
    for id = 0; id < snap.floats_len; id = id + 1 {
      let h = finalize_hash(mix_u64(HASH_SEED, self.float_bits[id]))
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while slots[pos] != -1 {
        pos = (pos + 1) & mask
      }
      slots[pos] = id
    }
    self.f64_slots = slots
    self.f64_mask = mask
  }
  if self.set_offsets.length() - 1 > snap.sets_len {
    while self.set_offsets.length() - 1 > snap.sets_len {
      ignore(self.set_offsets.pop())
    }
    while self.set_elems.length() > snap.set_elems_len {
      ignore(self.set_elems.pop())
    }
    let cap = vt_slot_cap_for(snap.sets_len)
    let mask = cap - 1
    let slots = FixedArray::make(cap, -1)
    for id = 0; id < snap.sets_len; id = id + 1 {
      let start = self.set_offsets[id]
      let end = self.set_offsets[id + 1]
      let mut h = mix_u32(HASH_SEED, (end - start).reinterpret_as_uint())
      for i = start; i < end; i = i + 1 {
        h = mix_u32(h, self.set_elems[i].0)
      }
      h = finalize_hash(h)
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while slots[pos] != -1 {
        pos = (pos + 1) & mask
      }
      slots[pos] = id
    }
    self.set_slots = slots
    self.set_mask = mask
  }
  if self.iv_flags.length() > snap.ivs_len {
    while self.iv_flags.length() > snap.ivs_len {
      ignore(self.iv_flags.pop())
      ignore(self.iv_lo.pop())
      ignore(self.iv_hi.pop())
    }
    let cap = vt_slot_cap_for(snap.ivs_len)
    let mask = cap - 1
    let slots = FixedArray::make(cap, -1)
    for id = 0; id < snap.ivs_len; id = id + 1 {
      let mut h = mix_u32(HASH_SEED, self.iv_flags[id].to_uint())
      h = mix_u64(h, self.iv_lo[id].reinterpret_as_uint64())
      h = mix_u64(h, self.iv_hi[id].reinterpret_as_uint64())
      h = finalize_hash(h)
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while slots[pos] != -1 {
        pos = (pos + 1) & mask
      }
      slots[pos] = id
    }
    self.iv_slots = slots
    self.iv_mask = mask
  }
  if self.exts.length() > snap.exts_len {
    while self.exts.length() > snap.exts_len {
      ignore(self.exts.pop())
    }
    let cap = vt_slot_cap_for(snap.exts_len)
    let mask = cap - 1
    let slots = FixedArray::make(cap, -1)
    for id = 0; id < snap.exts_len; id = id + 1 {
      let e = self.exts[id]
      let h = hash_bytes(e.tag, e.payload)
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while slots[pos] != -1 {
        pos = (pos + 1) & mask
      }
      slots[pos] = id
    }
    self.ext_slots = slots
    self.ext_mask = mask
  }
  self.arena_cells = snap.arena_cells
  self.string_bytes = snap.string_bytes
}

///|
fn ValTable::as_int(self : ValTable, id : ValId) -> Int64? {
  let t = id.tag()
  if t == TAG_INLINE_INT {
    Some(unpack_inline_int(id))
  } else if t == TAG_BIG_INT {
    Some(self.int64s[id.payload()])
  } else {
    None
  }
}

///|
fn ValTable::as_float(self : ValTable, id : ValId) -> Double? {
  if id.tag() == TAG_FLOAT {
    Some(self.floats[id.payload()])
  } else {
    None
  }
}

///|
fn ValTable::as_bool(id : ValId) -> Bool? {
  if id == val_true {
    Some(true)
  } else if id == val_false {
    Some(false)
  } else {
    None
  }
}

///|
fn ValTable::as_str(self : ValTable, id : ValId) -> String? {
  if id.tag() == TAG_STR {
    Some(self.strings[id.payload()])
  } else {
    None
  }
}

///|
fn assert_set_tag(id : ValId) -> Unit {
  if id.tag() != TAG_SET {
    abort("internal invariant violated: expected TAG_SET ValId")
  }
}

///|
fn assert_interval_tag(id : ValId) -> Unit {
  if id != val_interval_empty && id.tag() != TAG_INTERVAL {
    abort("internal invariant violated: expected Interval ValId")
  }
}

///|
fn ValTable::set_len(self : ValTable, id : ValId) -> Int32 {
  assert_set_tag(id)
  let idx = id.payload()
  self.set_offsets[idx + 1] - self.set_offsets[idx]
}

///|
fn ValTable::set_contains(
  self : ValTable,
  set_id : ValId,
  elem : ValId,
) -> Bool {
  assert_set_tag(set_id)
  let idx = set_id.payload()
  let mut lo = self.set_offsets[idx]
  let mut hi = self.set_offsets[idx + 1]
  while lo < hi {
    let mid = lo + (hi - lo) / 2
    let cur = self.set_elems[mid]
    if cur == elem {
      return true
    } else if cur.0 < elem.0 {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  false
}

///|
/// Fast-path subset test `a <= b` in O(|a| + |b|) with zero allocation.
fn ValTable::set_is_subset(self : ValTable, a : ValId, b : ValId) -> Bool {
  assert_set_tag(a)
  assert_set_tag(b)
  if a == b || a == val_empty_set {
    return true
  }
  let ia = a.payload()
  let ib = b.payload()
  let mut i = self.set_offsets[ia]
  let end_a = self.set_offsets[ia + 1]
  let mut j = self.set_offsets[ib]
  let end_b = self.set_offsets[ib + 1]
  if end_a - i > end_b - j {
    return false
  }
  while i < end_a && j < end_b {
    let va = self.set_elems[i].0
    let vb = self.set_elems[j].0
    if va == vb {
      i += 1
      j += 1
    } else if va > vb {
      j += 1
    } else {
      return false
    }
  }
  i == end_a
}

///|
/// Single-pass O(m + n) CSR two-pointer set union; returns `a` or `b` directly
/// without interning when one set already subsumes the other.
fn ValTable::set_union(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_set_tag(a)
  assert_set_tag(b)
  if a == b || b == val_empty_set {
    return a
  }
  if a == val_empty_set {
    return b
  }
  let ia = a.payload()
  let ib = b.payload()
  let mut i = self.set_offsets[ia]
  let end_a = self.set_offsets[ia + 1]
  let mut j = self.set_offsets[ib]
  let end_b = self.set_offsets[ib + 1]
  let len_a = end_a - i
  let len_b = end_b - j
  let out : Array[ValId] = Array(capacity=len_a + len_b)
  while i < end_a && j < end_b {
    let va = self.set_elems[i]
    let vb = self.set_elems[j]
    if va == vb {
      out.push(va)
      i += 1
      j += 1
    } else if va.0 < vb.0 {
      out.push(va)
      i += 1
    } else {
      out.push(vb)
      j += 1
    }
  }
  while i < end_a {
    out.push(self.set_elems[i])
    i += 1
  }
  while j < end_b {
    out.push(self.set_elems[j])
    j += 1
  }
  if out.length() == len_a {
    a
  } else if out.length() == len_b {
    b
  } else {
    self.intern_sorted_set(out)
  }
}

///|
fn ValTable::set_intersect(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_set_tag(a)
  assert_set_tag(b)
  if a == b {
    return a
  }
  if a == val_empty_set || b == val_empty_set {
    return val_empty_set
  }
  let ia = a.payload()
  let ib = b.payload()
  let mut i = self.set_offsets[ia]
  let end_a = self.set_offsets[ia + 1]
  let mut j = self.set_offsets[ib]
  let end_b = self.set_offsets[ib + 1]
  let out : Array[ValId] = []
  while i < end_a && j < end_b {
    let va = self.set_elems[i]
    let vb = self.set_elems[j]
    if va == vb {
      out.push(va)
      i += 1
      j += 1
    } else if va.0 < vb.0 {
      i += 1
    } else {
      j += 1
    }
  }
  self.intern_sorted_set(out)
}

///|
fn ValTable::set_diff(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_set_tag(a)
  assert_set_tag(b)
  if a == val_empty_set || b == val_empty_set {
    return a
  }
  if a == b {
    return val_empty_set
  }
  let ia = a.payload()
  let ib = b.payload()
  let mut i = self.set_offsets[ia]
  let end_a = self.set_offsets[ia + 1]
  let mut j = self.set_offsets[ib]
  let end_b = self.set_offsets[ib + 1]
  let out : Array[ValId] = []
  while i < end_a && j < end_b {
    let va = self.set_elems[i]
    let vb = self.set_elems[j]
    if va == vb {
      i += 1
      j += 1
    } else if va.0 < vb.0 {
      out.push(va)
      i += 1
    } else {
      j += 1
    }
  }
  while i < end_a {
    out.push(self.set_elems[i])
    i += 1
  }
  self.intern_sorted_set(out)
}

///|
fn ValTable::interval_bounds(self : ValTable, id : ValId) -> (Int64?, Int64?) {
  if id.tag() != TAG_INTERVAL {
    abort("internal invariant violated: interval_bounds requires TAG_INTERVAL")
  }
  let idx = id.payload()
  let flags = self.iv_flags[idx]
  let lo = if (flags & IV_FLAG_LO_NEG_INF) != b'\x00' {
    None
  } else {
    Some(self.iv_lo[idx])
  }
  let hi = if (flags & IV_FLAG_HI_POS_INF) != b'\x00' {
    None
  } else {
    Some(self.iv_hi[idx])
  }
  (lo, hi)
}

///|
fn ValTable::interval_is_empty(id : ValId) -> Bool {
  assert_interval_tag(id)
  id == val_interval_empty
}

///|
fn ValTable::interval_not_empty(id : ValId) -> Bool {
  assert_interval_tag(id)
  id != val_interval_empty
}

///|
fn ValTable::interval_is_bounded(self : ValTable, id : ValId) -> Bool {
  assert_interval_tag(id)
  id != val_interval_empty && self.iv_flags[id.payload()] == b'\x00'
}

///|
/// O(1) zero-allocation lattice partial order `a <= b` (`a` is a subset of `b`) for `Interval`.
fn ValTable::interval_is_subset(self : ValTable, a : ValId, b : ValId) -> Bool {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == b || a == val_interval_empty || b == val_interval_top {
    return true
  }
  if b == val_interval_empty {
    return false
  }
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  if (fb & IV_FLAG_LO_NEG_INF) == b'\x00' {
    if (fa & IV_FLAG_LO_NEG_INF) != b'\x00' || self.iv_lo[ia] < self.iv_lo[ib] {
      return false
    }
  }
  if (fb & IV_FLAG_HI_POS_INF) == b'\x00' {
    if (fa & IV_FLAG_HI_POS_INF) != b'\x00' || self.iv_hi[ia] > self.iv_hi[ib] {
      return false
    }
  }
  true
}

///|
fn ValTable::interval_join(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == b || b == val_interval_empty {
    return a
  }
  if a == val_interval_empty {
    return b
  }
  let (l1, h1) = self.interval_bounds(a)
  let (l2, h2) = self.interval_bounds(b)
  let lo = match (l1, l2) {
    (None, _) | (_, None) => None
    (Some(x), Some(y)) => Some(if x < y { x } else { y })
  }
  let hi = match (h1, h2) {
    (None, _) | (_, None) => None
    (Some(x), Some(y)) => Some(if x > y { x } else { y })
  }
  self.intern_interval(lo, hi)
}

///|
fn ValTable::interval_widen(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == b || b == val_interval_empty {
    return a
  }
  if a == val_interval_empty {
    return b
  }
  let (l1, h1) = self.interval_bounds(a)
  let (l2, h2) = self.interval_bounds(b)
  let lo = match (l1, l2) {
    (None, _) | (_, None) => None
    (Some(x), Some(y)) => if y < x { None } else { Some(x) }
  }
  let hi = match (h1, h2) {
    (None, _) | (_, None) => None
    (Some(x), Some(y)) => if y > x { None } else { Some(x) }
  }
  self.intern_interval(lo, hi)
}

///|
fn ValTable::interval_add(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == val_interval_empty || b == val_interval_empty {
    return val_interval_empty
  }
  let (l1, h1) = self.interval_bounds(a)
  let (l2, h2) = self.interval_bounds(b)
  let (lo, hi) = interval_add_bounds(l1, h1, l2, h2)
  self.intern_interval(lo, hi)
}

///|
fn ValTable::interval_sub(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == val_interval_empty || b == val_interval_empty {
    return val_interval_empty
  }
  let (l1, h1) = self.interval_bounds(a)
  let (l2, h2) = self.interval_bounds(b)
  let (lo, hi) = interval_sub_bounds(l1, h1, l2, h2)
  self.intern_interval(lo, hi)
}

///|
fn ValTable::interval_mul(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == val_interval_empty || b == val_interval_empty {
    return val_interval_empty
  }
  let (l1, h1) = self.interval_bounds(a)
  let (l2, h2) = self.interval_bounds(b)
  let (lo, hi) = interval_mul_bounds(l1, h1, l2, h2)
  self.intern_interval(lo, hi)
}

///|
fn ValTable::interval_lo_le(
  self : ValTable,
  iv_id : ValId,
  bound : Int64,
) -> Bool {
  assert_interval_tag(iv_id)
  if iv_id == val_interval_empty {
    return false
  }
  match self.interval_bounds(iv_id).0 {
    None => true
    Some(lo) => lo <= bound
  }
}

///|
fn ValTable::interval_hi_ge(
  self : ValTable,
  iv_id : ValId,
  bound : Int64,
) -> Bool {
  assert_interval_tag(iv_id)
  if iv_id == val_interval_empty {
    return false
  }
  match self.interval_bounds(iv_id).1 {
    None => true
    Some(hi) => hi >= bound
  }
}

///|
fn ValTable::interval_contains(
  self : ValTable,
  iv_id : ValId,
  x : Int64,
) -> Bool {
  assert_interval_tag(iv_id)
  if iv_id == val_interval_empty {
    return false
  }
  let (lo, hi) = self.interval_bounds(iv_id)
  let ge_lo = match lo {
    None => true
    Some(a) => x >= a
  }
  let le_hi = match hi {
    None => true
    Some(b) => x <= b
  }
  ge_lo && le_hi
}

///|
fn semantic_rank(id : ValId) -> Int32 {
  let t = id.tag()
  if t == TAG_INLINE_INT || t == TAG_BIG_INT {
    1
  } else if t == TAG_FLOAT {
    2
  } else if id == val_false || id == val_true {
    3
  } else if t == TAG_STR {
    4
  } else if t == TAG_SET {
    5
  } else if id == val_interval_empty {
    6
  } else if t == TAG_INTERVAL {
    7
  } else if id == val_top {
    8
  } else if t == TAG_EXT {
    9
  } else {
    0
  }
}

///|
fn compare_opt_bound(a : Int64?, b : Int64?, none_is_low : Bool) -> Int32 {
  match (a, b) {
    (None, None) => 0
    (None, Some(_)) => if none_is_low { -1 } else { 1 }
    (Some(_), None) => if none_is_low { 1 } else { -1 }
    (Some(x), Some(y)) => x.compare(y)
  }
}

///|
fn ValTable::semantic_compare_scalar(
  self : ValTable,
  rank : Int32,
  a : ValId,
  b : ValId,
) -> Int32 {
  match rank {
    1 => self.as_int(a).unwrap().compare(self.as_int(b).unwrap())
    2 => self.as_float(a).unwrap().total_compare(self.as_float(b).unwrap())
    3 => (a == val_true).compare(b == val_true)
    4 => self.as_str(a).unwrap().lexical_compare(self.as_str(b).unwrap())
    7 => {
      let (l1, h1) = self.interval_bounds(a)
      let (l2, h2) = self.interval_bounds(b)
      let c = compare_opt_bound(l1, l2, true)
      if c != 0 {
        c
      } else {
        compare_opt_bound(h1, h2, false)
      }
    }
    9 => {
      let ea = self.exts[a.payload()]
      let eb = self.exts[b.payload()]
      let ct = ea.tag.compare(eb.tag)
      if ct != 0 {
        return ct
      }
      let min_len = if ea.payload.length() < eb.payload.length() {
        ea.payload.length()
      } else {
        eb.payload.length()
      }
      for i = 0; i < min_len; i = i + 1 {
        let cb = ea.payload[i].compare(eb.payload[i])
        if cb != 0 {
          return cb
        }
      }
      ea.payload.length().compare(eb.payload.length())
    }
    _ => 0
  }
}

///|
fn ValTable::semantic_compare_memo(
  self : ValTable,
  a : ValId,
  b : ValId,
  memo : Map[Int32, Array[ValId]],
) -> Int32 {
  if a == b {
    return 0
  }
  let ra = semantic_rank(a)
  let rb = semantic_rank(b)
  if ra != rb {
    return ra.compare(rb)
  }
  if ra != 5 {
    return self.semantic_compare_scalar(ra, a, b)
  }
  let sa = self.sorted_set_semantic_memo(a, memo)
  let sb = self.sorted_set_semantic_memo(b, memo)
  let min_len = if sa.length() < sb.length() {
    sa.length()
  } else {
    sb.length()
  }
  for i = 0; i < min_len; i = i + 1 {
    let c = self.semantic_compare_memo(sa[i], sb[i], memo)
    if c != 0 {
      return c
    }
  }
  sa.length().compare(sb.length())
}

///|
fn ValTable::sorted_set_semantic_memo(
  self : ValTable,
  set_id : ValId,
  memo : Map[Int32, Array[ValId]],
) -> Array[ValId] {
  assert_set_tag(set_id)
  let idx = set_id.payload()
  match memo.get(idx) {
    Some(cached) => return cached
    None => ()
  }
  let start = self.set_offsets[idx]
  let end = self.set_offsets[idx + 1]
  let out : Array[ValId] = Array(capacity=end - start)
  for i = start; i < end; i = i + 1 {
    out.push(self.set_elems[i])
  }
  out.sort_by(fn(x, y) { self.semantic_compare_memo(x, y, memo) })
  memo[idx] = out
  out
}

///|
fn ValTable::sorted_set_semantic(
  self : ValTable,
  set_id : ValId,
) -> Array[ValId] {
  let memo : Map[Int32, Array[ValId]] = Map([])
  self.sorted_set_semantic_memo(set_id, memo)
}

///|
/// Materializes a canonical `ValId` back into a public `Value` with
/// deterministic cross-run set ordering.
fn ValTable::materialize(self : ValTable, id : ValId) -> Value {
  let t = id.tag()
  if t == TAG_INLINE_INT {
    Int(unpack_inline_int(id))
  } else if t == TAG_BIG_INT {
    Int(self.int64s[id.payload()])
  } else if t == TAG_FLOAT {
    Float(self.floats[id.payload()])
  } else if t == TAG_STR {
    Str(self.strings[id.payload()])
  } else if t == TAG_SET {
    let sorted = self.sorted_set_semantic(id)
    let out : Array[Value] = Array(capacity=sorted.length())
    for x in sorted {
      out.push(self.materialize(x))
    }
    Set(out)
  } else if t == TAG_INTERVAL {
    let (lo, hi) = self.interval_bounds(id)
    Interval(lo~, hi~)
  } else if t == TAG_EXT {
    let e = self.exts[id.payload()]
    Custom(tag=e.tag, payload=e.payload)
  } else if id == val_true {
    Bool(true)
  } else if id == val_false {
    Bool(false)
  } else if id == val_interval_empty {
    IntervalEmpty
  } else if id == val_top {
    Top
  } else {
    abort("internal invariant violated: attempted to materialize VAL_BOTTOM")
  }
}

///|
/// Formats a `ValId` concisely for diagnostics and provenance trees.
fn ValTable::format_val(self : ValTable, id : ValId) -> String {
  format_public_value(self.materialize(id))
}

///|
fn format_public_value(v : Value) -> String {
  match v {
    Int(i) => i.to_string()
    Float(d) => d.to_string()
    Bool(b) => b.to_string()
    Str(s) => Json::string(s).stringify()
    Set(xs) => {
      let buf = StringBuilder()
      buf.write_string("set[")
      for i = 0; i < xs.length(); i = i + 1 {
        if i > 0 {
          buf.write_string(", ")
        }
        buf.write_string(format_public_value(xs[i]))
      }
      buf.write_char(']')
      buf.to_string()
    }
    IntervalEmpty => "IntervalEmpty"
    Interval(lo~, hi~) => {
      let lo_s = match lo {
        None => "-inf"
        Some(a) => a.to_string()
      }
      let hi_s = match hi {
        None => "+inf"
        Some(b) => b.to_string()
      }
      "[\{lo_s}, \{hi_s}]"
    }
    Top => "Top"
    Custom(tag~, payload~) => "Custom(\{tag}, len=\{payload.length()})"
  }
}
