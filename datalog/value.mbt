// 【文件说明】值的统一编码：对外的 `Value` 与内部 32 位 `ValId` 驻留池（ValTable）。
// - 小整数直接内联进 ValId（零堆分配），字符串/大整数/浮点/集合/区间去重后放进扁平池，
//   因此判等只需一次 32 位整数比较。
// - 所有构池操作都受 `max_arena_cells` / `max_string_bytes` 预算保护。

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
/// Maximum nesting depth permitted for `Value::Set` values across all engine
/// ingestion, literal, aggregation, and lookup entry points.
const MAX_SET_DEPTH : Int32 = 64

///|
/// Maximum expanded tree node count permitted for any single interned or decoded
/// `Value::Set`, preventing exponentially shared DAGs from bypassing budgets.
const MAX_SET_TREE_NODES : Int32 = 262_144

///|
/// Maximum total expanded nodes materialized or JSON-encoded in a single query/export call.
const MAX_MATERIALIZE_NODES : Int32 = 4_000_000

///|
priv struct NodeBudget {
  mut rem : Int32
  limit : Int32
}

///|
fn new_node_budget(limit : Int32) -> NodeBudget {
  let clamped = if limit < 0 { 0 } else { limit }
  { rem: clamped, limit: clamped, }
}

///|
fn NodeBudget::charge(
  self : NodeBudget,
  n : Int32,
  context : String,
) -> Unit raise DatalogError {
  if n < 0 || n > self.rem {
    raise DatalogError::make(
      ResourceLimitExceeded,
      "\{context} expanded node count exceeds limit \{self.limit}",
      hint="Avoid exponentially shared nested Set DAGs or raise `max_arena_cells`.",
    )
  }
  self.rem -= n
}

///|
fn bounded_cap(len : Int32, budget : NodeBudget) -> Int32 {
  if len <= 0 || budget.rem <= 0 {
    0
  } else if len < budget.rem {
    len
  } else {
    budget.rem
  }
}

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
  set_depths : Array[Int32]
  set_tree_nodes : Array[Int32]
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
  let set_depths : Array[Int32] = [1] // slot 0 (`set[]`) has nesting depth 1
  let set_tree_nodes : Array[Int32] = [1] // slot 0 (`set[]`) has 1 tree node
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
    set_depths,
    set_tree_nodes,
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
fn ValTable::set_tree_node_limit(self : ValTable) -> Int32 {
  if self.max_arena_cells < MAX_SET_TREE_NODES {
    self.max_arena_cells
  } else {
    MAX_SET_TREE_NODES
  }
}

///|
fn ValTable::materialize_node_limit(self : ValTable) -> Int32 {
  if self.max_arena_cells > MAX_MATERIALIZE_NODES {
    self.max_arena_cells
  } else {
    MAX_MATERIALIZE_NODES
  }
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
      let mut max_child_depth = 0
      for x in xs {
        if x.tag() == TAG_SET {
          let d = self.set_depths[x.payload()]
          if d > max_child_depth {
            max_child_depth = d
          }
        }
      }
      let depth = max_child_depth + 1
      if depth > MAX_SET_DEPTH {
        raise DatalogError::make(
          ResourceLimitExceeded,
          "nested Set depth exceeds limit \{MAX_SET_DEPTH}",
          hint="Flatten nested Set values to depth <= \{MAX_SET_DEPTH}.",
        )
      }
      let max_nodes = self.set_tree_node_limit()
      let mut tree_nodes = 1
      for x in xs {
        let child_nodes = if x.tag() == TAG_SET {
          self.set_tree_nodes[x.payload()]
        } else {
          1
        }
        if child_nodes > max_nodes - tree_nodes {
          raise DatalogError::make(
            ResourceLimitExceeded,
            "expanded Set tree size exceeds limit \{max_nodes}",
            hint="Avoid exponentially shared nested Set DAGs or raise `max_arena_cells`.",
          )
        }
        tree_nodes += child_nodes
      }
      let idx = self.set_offsets.length() - 1
      self.check_pool_idx(idx)
      self.charge_arena(xs.length() + 1)
      for x in xs {
        self.set_elems.push(x)
      }
      self.set_offsets.push(self.set_elems.length())
      self.set_depths.push(depth)
      self.set_tree_nodes.push(tree_nodes)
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
/// Sorts `ids` in-place in ascending unsigned `UInt32` (`ValId.0`) order.
/// Uses insertion sort for small slices (`<= 16`) and iterative bottom-up
/// heapsort for larger slices (worst-case O(n log n), O(1) space, zero recursion).
fn sort_valids_u32(ids : Array[ValId]) -> Unit {
  let n = ids.length()
  if n <= 1 {
    return
  }
  if n <= 16 {
    for i = 1; i < n; i = i + 1 {
      let key = ids.unsafe_get(i)
      let mut j = i - 1
      while j >= 0 && ids.unsafe_get(j).0 > key.0 {
        ids.unsafe_set(j + 1, ids.unsafe_get(j))
        j -= 1
      }
      ids.unsafe_set(j + 1, key)
    }
    return
  }
  // Build max-heap
  let mut start = (n - 2) >> 1
  while start >= 0 {
    let mut root = start
    let val = ids.unsafe_get(root)
    while true {
      let left = (root << 1) + 1
      if left >= n {
        break
      }
      let right = left + 1
      let mut best = left
      let mut best_v = ids.unsafe_get(left)
      if right < n {
        let rv = ids.unsafe_get(right)
        if rv.0 > best_v.0 {
          best = right
          best_v = rv
        }
      }
      if best_v.0 > val.0 {
        ids.unsafe_set(root, best_v)
        root = best
      } else {
        break
      }
    }
    ids.unsafe_set(root, val)
    start -= 1
  }
  // Extract max repeatedly
  let mut end = n - 1
  while end > 0 {
    let top = ids.unsafe_get(0)
    let val = ids.unsafe_get(end)
    ids.unsafe_set(end, top)
    let mut root = 0
    while true {
      let left = (root << 1) + 1
      if left >= end {
        break
      }
      let right = left + 1
      let mut best = left
      let mut best_v = ids.unsafe_get(left)
      if right < end {
        let rv = ids.unsafe_get(right)
        if rv.0 > best_v.0 {
          best = right
          best_v = rv
        }
      }
      if best_v.0 > val.0 {
        ids.unsafe_set(root, best_v)
        root = best
      } else {
        break
      }
    }
    ids.unsafe_set(root, val)
    end -= 1
  }
}

///|
/// Sorts `ids` in ascending unsigned `UInt32` order and deduplicates in-place.
fn sort_dedup_valids_inplace(ids : Array[ValId]) -> Unit {
  let n = ids.length()
  if n <= 1 {
    return
  }
  sort_valids_u32(ids)
  let mut w = 1
  for i = 1; i < n; i = i + 1 {
    let x = ids.unsafe_get(i)
    if x != ids.unsafe_get(w - 1) {
      if w != i {
        ids.unsafe_set(w, x)
      }
      w += 1
    }
  }
  while ids.length() > w {
    ignore(ids.pop())
  }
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
  sort_dedup_valids_inplace(buf)
  self.intern_sorted_set(buf)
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
fn ValTable::intern_value_depth(
  self : ValTable,
  v : Value,
  depth : Int32,
  budget : NodeBudget,
) -> ValId raise DatalogError {
  match v {
    Int(i) => self.intern_int(i)
    Float(d) => self.intern_float(d)
    Bool(b) => ValTable::intern_bool(b)
    Str(s) => self.intern_str(s)
    Set(xs) => {
      if depth + 1 > MAX_SET_DEPTH {
        raise DatalogError::make(
          ResourceLimitExceeded,
          "nested Set depth exceeds limit \{MAX_SET_DEPTH}",
          hint="Flatten nested Set values to depth <= \{MAX_SET_DEPTH}.",
        )
      }
      if xs.length() == 0 {
        if depth > 0 {
          budget.charge(1, "Set")
        }
        return val_empty_set
      }
      budget.charge(1, "Set")
      let ids : Array[ValId] = Array(capacity=bounded_cap(xs.length(), budget))
      for x in xs {
        if !(x is Set(_)) {
          budget.charge(1, "Set")
        }
        ids.push(self.intern_value_depth(x, depth + 1, budget))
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
/// Interns a public `Value` into its canonical 32-bit `ValId`.
fn ValTable::intern_value(
  self : ValTable,
  v : Value,
) -> ValId raise DatalogError {
  let budget = new_node_budget(self.set_tree_node_limit())
  self.intern_value_depth(v, 0, budget)
}

///|
fn ValTable::lookup_value_depth(
  self : ValTable,
  v : Value,
  depth : Int32,
  budget : NodeBudget,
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
      if depth + 1 > MAX_SET_DEPTH {
        raise DatalogError::make(
          ResourceLimitExceeded,
          "nested Set depth exceeds limit \{MAX_SET_DEPTH}",
          hint="Flatten nested Set values to depth <= \{MAX_SET_DEPTH}.",
        )
      }
      if xs.length() == 0 {
        if depth > 0 {
          budget.charge(1, "Set")
        }
        return Some(val_empty_set)
      }
      budget.charge(1, "Set")
      let ids : Array[ValId] = Array(capacity=bounded_cap(xs.length(), budget))
      let mut all_found = true
      for x in xs {
        if !(x is Set(_)) {
          budget.charge(1, "Set")
        }
        match self.lookup_value_depth(x, depth + 1, budget) {
          Some(id) => ids.push(id)
          None => all_found = false
        }
      }
      if !all_found {
        return None
      }
      sort_dedup_valids_inplace(ids)
      let h = hash_valid_slice(ids)
      let mask = self.set_mask
      let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
      while true {
        let id = self.set_slots[pos]
        if id == -1 {
          return None
        }
        if self.set_equals_slice(id, ids) {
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
/// Pure read-only lookup of a public `Value` (zero pool mutation, zero budget charge).
/// Validates and canonicalizes ALL nested values (e.g. rejects `NaN`/`±Inf` and
/// nested `Set` depth > `MAX_SET_DEPTH` even when an earlier sibling is absent).
fn ValTable::lookup_value(
  self : ValTable,
  v : Value,
) -> ValId? raise DatalogError {
  let budget = new_node_budget(MAX_SET_TREE_NODES)
  self.lookup_value_depth(v, 0, budget)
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
      ignore(self.set_depths.pop())
      ignore(self.set_tree_nodes.pop())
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
/// Deep-clones all 6 hash-consing pools and slot tables so parent and forked
/// engines share zero mutable arrays while preserving identical `ValId` indices.
fn ValTable::clone(self : ValTable) -> ValTable {
  {
    max_arena_cells: self.max_arena_cells,
    max_string_bytes: self.max_string_bytes,
    arena_cells: self.arena_cells,
    ext_arena_cells: self.ext_arena_cells,
    string_bytes: self.string_bytes,
    strings: self.strings.copy(),
    str_slots: self.str_slots.copy(),
    str_mask: self.str_mask,
    int64s: self.int64s.copy(),
    i64_slots: self.i64_slots.copy(),
    i64_mask: self.i64_mask,
    floats: self.floats.copy(),
    float_bits: self.float_bits.copy(),
    f64_slots: self.f64_slots.copy(),
    f64_mask: self.f64_mask,
    set_elems: self.set_elems.copy(),
    set_offsets: self.set_offsets.copy(),
    set_depths: self.set_depths.copy(),
    set_tree_nodes: self.set_tree_nodes.copy(),
    set_slots: self.set_slots.copy(),
    set_mask: self.set_mask,
    iv_lo: self.iv_lo.copy(),
    iv_hi: self.iv_hi.copy(),
    iv_flags: self.iv_flags.copy(),
    iv_slots: self.iv_slots.copy(),
    iv_mask: self.iv_mask,
    exts: self.exts.copy(),
    ext_slots: self.ext_slots.copy(),
    ext_mask: self.ext_mask,
  }
}
