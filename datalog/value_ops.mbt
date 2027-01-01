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
fn ValTable::set_bsearch_pos(
  self : ValTable,
  lo0 : Int32,
  hi0 : Int32,
  target : UInt32,
) -> Int32 {
  let mut l = lo0
  let mut r = hi0
  while l < r {
    let mid = l + ((r - l) >> 1)
    let cur = self.set_elems[mid].0
    if cur == target {
      return mid
    } else if cur < target {
      l = mid + 1
    } else {
      r = mid
    }
  }
  -1
}

///|
fn ValTable::set_contains(
  self : ValTable,
  set_id : ValId,
  elem : ValId,
) -> Bool {
  assert_set_tag(set_id)
  let idx = set_id.payload()
  self.set_bsearch_pos(self.set_offsets[idx], self.set_offsets[idx + 1], elem.0) >=
  0
}

///|
/// Zero-alloc subset check on sorted `set_elems` ranges `small <= big`.
/// Uses narrowing binary search (`O(|small| log |big|)`) when `|small| * 8 <= |big|`,
/// otherwise a linear two-pointer scan (`O(|small| + |big|)`).
fn ValTable::set_range_is_subset(
  self : ValTable,
  s_lo : Int32,
  s_hi : Int32,
  b_lo : Int32,
  b_hi : Int32,
) -> Bool {
  let len_s = s_hi - s_lo
  let len_b = b_hi - b_lo
  if len_s > len_b {
    return false
  }
  if len_s <= len_b >> 3 {
    let mut lo = b_lo
    for i = s_lo; i < s_hi; i = i + 1 {
      let pos = self.set_bsearch_pos(lo, b_hi, self.set_elems[i].0)
      if pos < 0 {
        return false
      }
      lo = pos + 1
    }
    return true
  }
  let mut i = s_lo
  let mut j = b_lo
  while i < s_hi && j < b_hi {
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
  i == s_hi
}

///|
/// Fast-path subset test `a <= b` with zero allocation.
fn ValTable::set_is_subset(self : ValTable, a : ValId, b : ValId) -> Bool {
  assert_set_tag(a)
  assert_set_tag(b)
  if a == b || a == val_empty_set {
    return true
  }
  let ia = a.payload()
  let ib = b.payload()
  self.set_range_is_subset(
    self.set_offsets[ia],
    self.set_offsets[ia + 1],
    self.set_offsets[ib],
    self.set_offsets[ib + 1],
  )
}

///|
/// Single-pass CSR set union with zero-alloc `b <= a` and `a <= b` fast paths;
/// allocates and interns ONLY when neither operand subsumes the other.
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
  let start_a = self.set_offsets[ia]
  let end_a = self.set_offsets[ia + 1]
  let start_b = self.set_offsets[ib]
  let end_b = self.set_offsets[ib + 1]
  let len_a = end_a - start_a
  let len_b = end_b - start_b
  if len_b <= len_a && self.set_range_is_subset(start_b, end_b, start_a, end_a) {
    return a
  }
  if len_a < len_b && self.set_range_is_subset(start_a, end_a, start_b, end_b) {
    return b
  }
  let mut i = start_a
  let mut j = start_b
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
  self.intern_sorted_set(out)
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
  id != val_interval_empty && self.iv_flags_unchecked(id) == b'\x00'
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
  if a == val_interval_top || b == val_interval_top {
    return val_interval_top
  }
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  if ((fa | fb) & IV_FLAG_LO_NEG_INF) != b'\x00' {
    flags = flags | IV_FLAG_LO_NEG_INF
  } else {
    let x = self.iv_lo[ia]
    let y = self.iv_lo[ib]
    lo_v = if x < y { x } else { y }
  }
  let mut hi_v = 0L
  if ((fa | fb) & IV_FLAG_HI_POS_INF) != b'\x00' {
    flags = flags | IV_FLAG_HI_POS_INF
  } else {
    let x = self.iv_hi[ia]
    let y = self.iv_hi[ib]
    hi_v = if x > y { x } else { y }
  }
  self.intern_interval_raw(flags, lo_v, hi_v)
}

///|
/// Interval intersection (`meet`): disjoint ranges normalize to `val_interval_empty`.
fn ValTable::interval_meet(
  self : ValTable,
  a : ValId,
  b : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == b {
    return a
  }
  if a == val_interval_empty || b == val_interval_empty {
    return val_interval_empty
  }
  if a == val_interval_top {
    return b
  }
  if b == val_interval_top {
    return a
  }
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  let a_lo_inf = (fa & IV_FLAG_LO_NEG_INF) != b'\x00'
  let b_lo_inf = (fb & IV_FLAG_LO_NEG_INF) != b'\x00'
  if a_lo_inf && b_lo_inf {
    flags = flags | IV_FLAG_LO_NEG_INF
  } else if a_lo_inf {
    lo_v = self.iv_lo[ib]
  } else if b_lo_inf {
    lo_v = self.iv_lo[ia]
  } else {
    let x = self.iv_lo[ia]
    let y = self.iv_lo[ib]
    lo_v = if x > y { x } else { y }
  }
  let mut hi_v = 0L
  let a_hi_inf = (fa & IV_FLAG_HI_POS_INF) != b'\x00'
  let b_hi_inf = (fb & IV_FLAG_HI_POS_INF) != b'\x00'
  if a_hi_inf && b_hi_inf {
    flags = flags | IV_FLAG_HI_POS_INF
  } else if a_hi_inf {
    hi_v = self.iv_hi[ib]
  } else if b_hi_inf {
    hi_v = self.iv_hi[ia]
  } else {
    let x = self.iv_hi[ia]
    let y = self.iv_hi[ib]
    hi_v = if x < y { x } else { y }
  }
  self.intern_interval_raw(flags, lo_v, hi_v)
}

///|
/// Zero-allocation binary search for the index of the largest `t` in sorted
/// `thresholds` with `t <= bound`, or `-1` if none exists.
fn bsearch_threshold_le_idx(
  thresholds : FixedArray[Int64],
  bound : Int64,
) -> Int32 {
  let mut lo = 0
  let mut hi = thresholds.length()
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    if thresholds.unsafe_get(mid) <= bound {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  if lo == 0 {
    -1
  } else {
    lo - 1
  }
}

///|
/// Zero-allocation binary search for the index of the smallest `t` in sorted
/// `thresholds` with `t >= bound`, or `-1` if none exists.
fn bsearch_threshold_ge_idx(
  thresholds : FixedArray[Int64],
  bound : Int64,
) -> Int32 {
  let mut lo = 0
  let mut hi = thresholds.length()
  while lo < hi {
    let mid = lo + ((hi - lo) >> 1)
    if thresholds.unsafe_get(mid) < bound {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  if lo >= thresholds.length() {
    -1
  } else {
    lo
  }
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
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  if ((fa | fb) & IV_FLAG_LO_NEG_INF) != b'\x00' {
    flags = flags | IV_FLAG_LO_NEG_INF
  } else {
    let x = self.iv_lo[ia]
    let y = self.iv_lo[ib]
    if y < x {
      flags = flags | IV_FLAG_LO_NEG_INF
    } else {
      lo_v = x
    }
  }
  let mut hi_v = 0L
  if ((fa | fb) & IV_FLAG_HI_POS_INF) != b'\x00' {
    flags = flags | IV_FLAG_HI_POS_INF
  } else {
    let x = self.iv_hi[ia]
    let y = self.iv_hi[ib]
    if y > x {
      flags = flags | IV_FLAG_HI_POS_INF
    } else {
      hi_v = x
    }
  }
  self.intern_interval_raw(flags, lo_v, hi_v)
}

///|
/// Threshold-guided Cousot interval widening using `EngineConfig`'s pre-sorted
/// deduplicated `thresholds` slice (O(log |T|) zero-allocation binary search).
fn ValTable::interval_widen_thresholds(
  self : ValTable,
  a : ValId,
  b : ValId,
  thresholds : FixedArray[Int64],
) -> ValId raise DatalogError {
  if thresholds.length() == 0 {
    return self.interval_widen(a, b)
  }
  assert_interval_tag(a)
  assert_interval_tag(b)
  if a == b || b == val_interval_empty {
    return a
  }
  if a == val_interval_empty {
    return b
  }
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  if ((fa | fb) & IV_FLAG_LO_NEG_INF) != b'\x00' {
    flags = flags | IV_FLAG_LO_NEG_INF
  } else {
    let x = self.iv_lo[ia]
    let y = self.iv_lo[ib]
    if y < x {
      let ti = bsearch_threshold_le_idx(thresholds, y)
      if ti < 0 {
        flags = flags | IV_FLAG_LO_NEG_INF
      } else {
        lo_v = thresholds.unsafe_get(ti)
      }
    } else {
      lo_v = x
    }
  }
  let mut hi_v = 0L
  if ((fa | fb) & IV_FLAG_HI_POS_INF) != b'\x00' {
    flags = flags | IV_FLAG_HI_POS_INF
  } else {
    let x = self.iv_hi[ia]
    let y = self.iv_hi[ib]
    if y > x {
      let ti = bsearch_threshold_ge_idx(thresholds, y)
      if ti < 0 {
        flags = flags | IV_FLAG_HI_POS_INF
      } else {
        hi_v = thresholds.unsafe_get(ti)
      }
    } else {
      hi_v = x
    }
  }
  self.intern_interval_raw(flags, lo_v, hi_v)
}

///|
/// Bounded descending interval narrowing (`old.meet(rhs)`): handles
/// `val_interval_empty` safely before reading bounds so `Empty` never traps.
fn ValTable::interval_narrow(
  self : ValTable,
  old : ValId,
  rhs : ValId,
) -> ValId raise DatalogError {
  assert_interval_tag(old)
  assert_interval_tag(rhs)
  if old == rhs {
    return old
  }
  if old == val_interval_empty || rhs == val_interval_empty {
    return val_interval_empty
  }
  self.interval_meet(old, rhs)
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
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  if ((fa | fb) & IV_FLAG_LO_NEG_INF) != b'\x00' {
    flags = flags | IV_FLAG_LO_NEG_INF
  } else {
    let x = self.iv_lo[ia]
    let y = self.iv_lo[ib]
    let s = x + y
    if ((x ^ s) & (y ^ s)) < 0L {
      if x < 0L {
        flags = flags | IV_FLAG_LO_NEG_INF
      } else {
        lo_v = @int64.MAX_VALUE
      }
    } else {
      lo_v = s
    }
  }
  let mut hi_v = 0L
  if ((fa | fb) & IV_FLAG_HI_POS_INF) != b'\x00' {
    flags = flags | IV_FLAG_HI_POS_INF
  } else {
    let x = self.iv_hi[ia]
    let y = self.iv_hi[ib]
    let s = x + y
    if ((x ^ s) & (y ^ s)) < 0L {
      if x < 0L {
        hi_v = @int64.MIN_VALUE
      } else {
        flags = flags | IV_FLAG_HI_POS_INF
      }
    } else {
      hi_v = s
    }
  }
  self.intern_interval_raw(flags, lo_v, hi_v)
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
  let ia = a.payload()
  let ib = b.payload()
  let fa = self.iv_flags[ia]
  let fb = self.iv_flags[ib]
  let mut flags : Byte = b'\x00'
  let mut lo_v = 0L
  if (fa & IV_FLAG_LO_NEG_INF) != b'\x00' ||
    (fb & IV_FLAG_HI_POS_INF) != b'\x00' {
    flags = flags | IV_FLAG_LO_NEG_INF
  } else {
    let x = self.iv_lo[ia]
    let y = self.iv_hi[ib]
    let d = x - y
    if ((x ^ y) & (x ^ d)) < 0L {
      if x < 0L {
        flags = flags | IV_FLAG_LO_NEG_INF
      } else {
        lo_v = @int64.MAX_VALUE
      }
    } else {
      lo_v = d
    }
  }
  let mut hi_v = 0L
  if (fa & IV_FLAG_HI_POS_INF) != b'\x00' ||
    (fb & IV_FLAG_LO_NEG_INF) != b'\x00' {
    flags = flags | IV_FLAG_HI_POS_INF
  } else {
    let x = self.iv_hi[ia]
    let y = self.iv_lo[ib]
    let d = x - y
    if ((x ^ y) & (x ^ d)) < 0L {
      if x < 0L {
        hi_v = @int64.MIN_VALUE
      } else {
        flags = flags | IV_FLAG_HI_POS_INF
      }
    } else {
      hi_v = d
    }
  }
  self.intern_interval_raw(flags, lo_v, hi_v)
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
  let ia = a.payload()
  let ib = b.payload()
  if self.iv_flags[ia] == b'\x00' && self.iv_flags[ib] == b'\x00' {
    let l1 = self.iv_lo[ia]
    let h1 = self.iv_hi[ia]
    let l2 = self.iv_lo[ib]
    let h2 = self.iv_hi[ib]
    if l1 == l1.to_int().to_int64() &&
      h1 == h1.to_int().to_int64() &&
      l2 == l2.to_int().to_int64() &&
      h2 == h2.to_int().to_int64() {
      let p0 = l1 * l2
      let p1 = l1 * h2
      let p2 = h1 * l2
      let p3 = h1 * h2
      let mut lo = if p0 < p1 { p0 } else { p1 }
      if p2 < lo {
        lo = p2
      }
      if p3 < lo {
        lo = p3
      }
      let mut hi = if p0 > p1 { p0 } else { p1 }
      if p2 > hi {
        hi = p2
      }
      if p3 > hi {
        hi = p3
      }
      return self.intern_interval_raw(b'\x00', lo, hi)
    }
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
  let idx = iv_id.payload()
  (self.iv_flags[idx] & IV_FLAG_LO_NEG_INF) != b'\x00' ||
  self.iv_lo[idx] <= bound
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
  let idx = iv_id.payload()
  (self.iv_flags[idx] & IV_FLAG_HI_POS_INF) != b'\x00' ||
  self.iv_hi[idx] >= bound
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
  let idx = iv_id.payload()
  let flags = self.iv_flags[idx]
  let ge_lo = (flags & IV_FLAG_LO_NEG_INF) != b'\x00' || x >= self.iv_lo[idx]
  let le_hi = (flags & IV_FLAG_HI_POS_INF) != b'\x00' || x <= self.iv_hi[idx]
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
fn compare_raw_bound(
  a_inf : Bool,
  a_val : Int64,
  b_inf : Bool,
  b_val : Int64,
  inf_is_low : Bool,
) -> Int32 {
  if a_inf {
    if b_inf {
      0
    } else if inf_is_low {
      -1
    } else {
      1
    }
  } else if b_inf {
    if inf_is_low {
      1
    } else {
      -1
    }
  } else {
    a_val.compare(b_val)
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
    1 =>
      if (a.0 | b.0) < 0x2000_0000U {
        (a.0 << 3).reinterpret_as_int().compare((b.0 << 3).reinterpret_as_int())
      } else {
        self.int_val_unchecked(a).compare(self.int_val_unchecked(b))
      }
    2 => self.float_val_unchecked(a).total_compare(self.float_val_unchecked(b))
    3 => (a == val_true).compare(b == val_true)
    4 => self.str_val_unchecked(a).lexical_compare(self.str_val_unchecked(b))
    7 => {
      let ia = a.payload()
      let ib = b.payload()
      let fa = self.iv_flags[ia]
      let fb = self.iv_flags[ib]
      let c = compare_raw_bound(
        (fa & IV_FLAG_LO_NEG_INF) != b'\x00',
        self.iv_lo[ia],
        (fb & IV_FLAG_LO_NEG_INF) != b'\x00',
        self.iv_lo[ib],
        true,
      )
      if c != 0 {
        c
      } else {
        compare_raw_bound(
          (fa & IV_FLAG_HI_POS_INF) != b'\x00',
          self.iv_hi[ia],
          (fb & IV_FLAG_HI_POS_INF) != b'\x00',
          self.iv_hi[ib],
          false,
        )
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
/// Lazy open-addressed hash table mapping `set_id.payload() : Int32` to its
/// semantically sorted element cache (`Array[ValId]`), replacing
/// `Map[Int32, Array[ValId]]` and `Ref[Map[Int32, Array[ValId]]?]`.
/// Allocates zero slot storage until the first `Set` is cached.
priv struct SetSortMemo {
  mut slots : FixedArray[Int32]
  keys : Array[Int32]
  vals : Array[Array[ValId]]
}

///|
fn SetSortMemo::new() -> SetSortMemo {
  { slots: [], keys: [], vals: [], }
}

///|
fn SetSortMemo::get(self : SetSortMemo, key : Int32) -> Array[ValId]? {
  let cap = self.slots.length()
  if cap == 0 {
    return None
  }
  let mask = cap - 1
  let h = finalize_hash(mix_u32(HASH_SEED, key.reinterpret_as_uint()))
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let idx = self.slots.unsafe_get(pos)
    if idx == -1 {
      return None
    }
    if self.keys[idx] == key {
      return Some(self.vals[idx])
    }
    pos = (pos + 1) & mask
  }
  None
}

///|
fn SetSortMemo::grow(self : SetSortMemo) -> Unit {
  let old_cap = self.slots.length()
  let new_cap = if old_cap == 0 { 16 } else { old_cap << 1 }
  let new_mask = new_cap - 1
  let slots = FixedArray::make(new_cap, -1)
  for i = 0; i < self.keys.length(); i = i + 1 {
    let h = finalize_hash(
      mix_u32(HASH_SEED, self.keys[i].reinterpret_as_uint()),
    )
    let mut pos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
    while slots.unsafe_get(pos) != -1 {
      pos = (pos + 1) & new_mask
    }
    slots.unsafe_set(pos, i)
  }
  self.slots = slots
}

///|
fn SetSortMemo::set(
  self : SetSortMemo,
  key : Int32,
  val : Array[ValId],
) -> Unit {
  if self.slots.length() == 0 {
    self.grow()
  }
  let mask = self.slots.length() - 1
  let h = finalize_hash(mix_u32(HASH_SEED, key.reinterpret_as_uint()))
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let idx = self.slots.unsafe_get(pos)
    if idx == -1 {
      if self.keys.length() >= self.slots.length() >> 1 {
        self.grow()
        let new_mask = self.slots.length() - 1
        let mut npos = (h & new_mask.reinterpret_as_uint()).reinterpret_as_int()
        while self.slots.unsafe_get(npos) != -1 {
          npos = (npos + 1) & new_mask
        }
        let id = self.keys.length()
        self.keys.push(key)
        self.vals.push(val)
        self.slots.unsafe_set(npos, id)
      } else {
        let id = self.keys.length()
        self.keys.push(key)
        self.vals.push(val)
        self.slots.unsafe_set(pos, id)
      }
      return
    }
    if self.keys[idx] == key {
      self.vals[idx] = val
      return
    }
    pos = (pos + 1) & mask
  }
}

///|
fn ValTable::semantic_compare_memo(
  self : ValTable,
  a : ValId,
  b : ValId,
  memo : SetSortMemo,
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
  memo : SetSortMemo,
) -> Array[ValId] {
  assert_set_tag(set_id)
  let idx = set_id.payload()
  match memo.get(idx) {
    Some(cached) => return cached
    None => ()
  }
  let start = self.set_offsets[idx]
  let end = self.set_offsets[idx + 1]
  let len = end - start
  let order : Array[Int32] = Array(capacity=len)
  for i = 0; i < len; i = i + 1 {
    order.push(start + i)
  }
  order.sort_by((a, b) => {
    self.semantic_compare_memo(self.set_elems[a], self.set_elems[b], memo)
  })
  let out : Array[ValId] = Array(capacity=len)
  for i = 0; i < len; i = i + 1 {
    out.push(self.set_elems[order[i]])
  }
  memo.set(idx, out)
  out
}

///|
fn ValTable::materialize_memo_bounded(
  self : ValTable,
  id : ValId,
  memo : SetSortMemo,
  budget : NodeBudget,
) -> Value raise DatalogError {
  budget.charge(1, "Value materialization")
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
    let sorted = self.sorted_set_semantic_memo(id, memo)
    let out : Array[Value] = Array(capacity=sorted.length())
    for x in sorted {
      out.push(self.materialize_memo_bounded(x, memo, budget))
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
fn ValTable::materialize_bounded_opt(
  self : ValTable,
  id : ValId,
  memo : SetSortMemo,
  budget : NodeBudget,
) -> Value raise DatalogError {
  if id.tag() == TAG_SET {
    self.materialize_memo_bounded(id, memo, budget)
  } else {
    budget.charge(1, "Value materialization")
    self.materialize(id)
  }
}

///|
fn ValTable::materialize_checked(
  self : ValTable,
  id : ValId,
) -> Value raise DatalogError {
  if id.tag() == TAG_SET {
    let memo = SetSortMemo::new()
    let budget = new_node_budget(MAX_SET_TREE_NODES)
    self.materialize_memo_bounded(id, memo, budget)
  } else {
    self.materialize(id)
  }
}

///|
fn ValTable::materialize_memo(
  self : ValTable,
  id : ValId,
  memo : SetSortMemo,
) -> Value {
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
    let sorted = self.sorted_set_semantic_memo(id, memo)
    let out : Array[Value] = Array(capacity=sorted.length())
    for x in sorted {
      out.push(self.materialize_memo(x, memo))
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
/// Materializes a canonical `ValId` back into a public `Value` with
/// deterministic cross-run set ordering (sharing one sort memo across nested sets).
fn ValTable::materialize(self : ValTable, id : ValId) -> Value {
  let t = id.tag()
  if t == TAG_SET {
    let memo = SetSortMemo::new()
    self.materialize_memo(id, memo)
  } else if t == TAG_INLINE_INT {
    Int(unpack_inline_int(id))
  } else if t == TAG_BIG_INT {
    Int(self.int64s[id.payload()])
  } else if t == TAG_FLOAT {
    Float(self.floats[id.payload()])
  } else if t == TAG_STR {
    Str(self.strings[id.payload()])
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
fn val_hex_nibble(n : Int32) -> Char {
  if n < 10 {
    (48 + n).unsafe_to_char()
  } else {
    (87 + n).unsafe_to_char()
  }
}

///|
/// Raw UTF-16 JSON string escaper (lone-surrogate safe; never calls `exact_view`
/// or `Json::string(s).stringify()`, so lone surrogates never panic).
fn write_json_escaped_str(s : String, logger : &Logger) -> Unit {
  logger.write_char('"')
  let n = s.length()
  let mut run_start = 0
  for i = 0; i < n; i = i + 1 {
    let u = s.unsafe_get(i)
    if u == '"' || u == '\\' || u < 0x20 {
      if i > run_start {
        logger.write_view(s.unsafe_view(start=run_start, end=i))
      }
      match u {
        '"' => logger.write_string("\\\"")
        '\\' => logger.write_string("\\\\")
        '\b' => logger.write_string("\\b")
        0x0C => logger.write_string("\\f")
        '\n' => logger.write_string("\\n")
        '\r' => logger.write_string("\\r")
        '\t' => logger.write_string("\\t")
        _ => {
          let code = u.to_int()
          logger.write_string("\\u00")
          logger.write_char(val_hex_nibble((code >> 4) & 0xF))
          logger.write_char(val_hex_nibble(code & 0xF))
        }
      }
      run_start = i + 1
    }
  }
  if run_start < n {
    logger.write_view(s.unsafe_view(start=run_start, end=n))
  }
  logger.write_char('"')
}

///|
/// Formats a `ValId` concisely for diagnostics and provenance trees.
fn ValTable::format_val(self : ValTable, id : ValId) -> String {
  format_public_value(self.materialize(id))
}

///|
/// Streams a deterministic human-readable representation of `Value` to `logger`
/// using an explicit stack for nested `Set`s (Wasm32 stack-safe, zero O(depth^2) copies).
fn write_public_value(v : Value, logger : &Logger) -> Unit {
  let stack_arrs : Array[Array[Value]] = []
  let stack_pos : Array[Int32] = []
  let write_leaf = fn(item : Value) -> Array[Value]? {
    match item {
      Int(i) => {
        logger.write_string(i.to_string())
        None
      }
      Float(d) => {
        if d == 0.0 {
          logger.write_string("0")
        } else {
          logger.write_string(d.to_string())
        }
        None
      }
      Bool(b) => {
        logger.write_string(b.to_string())
        None
      }
      Str(s) => {
        write_json_escaped_str(s, logger)
        None
      }
      Set(xs) => {
        logger.write_string("set[")
        Some(xs)
      }
      IntervalEmpty => {
        logger.write_string("IntervalEmpty")
        None
      }
      Interval(lo~, hi~) => {
        logger.write_char('[')
        match lo {
          None => logger.write_string("-inf")
          Some(a) => logger.write_string(a.to_string())
        }
        logger.write_string(", ")
        match hi {
          None => logger.write_string("+inf")
          Some(b) => logger.write_string(b.to_string())
        }
        logger.write_char(']')
        None
      }
      Top => {
        logger.write_string("Top")
        None
      }
      Custom(tag~, payload~) => {
        logger.write_string("Custom(")
        logger.write_string(tag.to_string())
        logger.write_string(", len=")
        logger.write_string(payload.length().to_string())
        logger.write_char(')')
        None
      }
    }
  }
  match write_leaf(v) {
    None => return
    Some(xs) => {
      stack_arrs.push(xs)
      stack_pos.push(0)
    }
  }
  while stack_arrs.length() > 0 {
    let top_idx = stack_arrs.length() - 1
    let elems = stack_arrs[top_idx]
    let pos = stack_pos[top_idx]
    if pos < elems.length() {
      if pos > 0 {
        logger.write_string(", ")
      }
      stack_pos[top_idx] = pos + 1
      match write_leaf(elems[pos]) {
        None => ()
        Some(sub) => {
          stack_arrs.push(sub)
          stack_pos.push(0)
        }
      }
    } else {
      logger.write_char(']')
      ignore(stack_arrs.pop())
      ignore(stack_pos.pop())
    }
  }
}

///|
fn format_public_value(v : Value) -> String {
  let buf = StringBuilder()
  write_public_value(v, buf)
  buf.to_string()
}

///|
pub impl Show for Value with fn output(self, logger) {
  write_public_value(self, logger)
}

///|
fn ascii_case_unit(u : UInt16, to_upper : Bool) -> UInt16 {
  if to_upper {
    if u >= 'a' && u <= 'z' {
      (u.to_int() - 32).to_uint16()
    } else {
      u
    }
  } else if u >= 'A' && u <= 'Z' {
    (u.to_int() + 32).to_uint16()
  } else {
    u
  }
}

///|
fn str_equals_ascii_case(cand : String, src : String, to_upper : Bool) -> Bool {
  let n = src.length()
  if cand.length() != n {
    return false
  }
  for i = 0; i < n; i = i + 1 {
    if cand.unsafe_get(i) != ascii_case_unit(src.unsafe_get(i), to_upper) {
      return false
    }
  }
  true
}

///|
/// Pure-ASCII case folding (`'A'..'Z'` <-> `'a'..'z'`) with zero-alloc identity
/// fast path, zero-alloc cache-hit hash probe, pre-alloc `check_and_charge`,
/// and raw UTF-16 preservation for all non-ASCII & lone-surrogate code units.
fn ValTable::str_ascii_case(
  self : ValTable,
  id : ValId,
  to_upper : Bool,
) -> ValId raise DatalogError {
  if id.tag() != TAG_STR {
    abort("internal invariant violated: str_ascii_case requires TAG_STR")
  }
  let s = self.strings[id.payload()]
  let n = s.length()
  let mut changed = false
  let mut h = mix_u32(HASH_SEED, n.reinterpret_as_uint())
  for i = 0; i < n; i = i + 1 {
    let u = s.unsafe_get(i)
    let m = ascii_case_unit(u, to_upper)
    if m != u {
      changed = true
    }
    h = mix_u32(h, m.to_uint())
  }
  if !changed {
    return id
  }
  h = finalize_hash(h)
  let mask = self.str_mask
  let mut pos = (h & mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let existing = self.str_slots[pos]
    if existing == -1 {
      let idx = self.strings.length()
      self.check_pool_idx(idx)
      self.check_and_charge(1, n)
      let buf = StringBuilder(capacity=n)
      let mut seg_start = 0
      for i = 0; i < n; i = i + 1 {
        let u = s.unsafe_get(i)
        let m = ascii_case_unit(u, to_upper)
        if m != u {
          if i > seg_start {
            buf.write_view(s.unsafe_view(start=seg_start, end=i))
          }
          buf.write_char(m.to_int().unsafe_to_char())
          seg_start = i + 1
        }
      }
      if seg_start < n {
        buf.write_view(s.unsafe_view(start=seg_start, end=n))
      }
      self.strings.push(buf.to_string())
      self.str_slots[pos] = idx
      if need_rehash(idx + 1, self.str_mask) {
        self.rehash_str()
      }
      return make_valid(TAG_STR, idx)
    }
    if str_equals_ascii_case(self.strings[existing], s, to_upper) {
      return make_valid(TAG_STR, existing)
    }
    pos = (pos + 1) & mask
  }
  val_bottom
}

///|
fn is_ascii_trim_ws(u : UInt16) -> Bool {
  u == ' ' || u == '\t' || u == '\n' || u == '\r'
}

///|
/// Strips leading and trailing ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`)
/// with zero-alloc identity fast path and raw UTF-16 `unsafe_view` interning.
fn ValTable::str_trim_ascii(
  self : ValTable,
  id : ValId,
) -> ValId raise DatalogError {
  if id.tag() != TAG_STR {
    abort("internal invariant violated: str_trim_ascii requires TAG_STR")
  }
  let s = self.strings[id.payload()]
  let n = s.length()
  let mut lo = 0
  while lo < n && is_ascii_trim_ws(s.unsafe_get(lo)) {
    lo += 1
  }
  let mut hi = n
  while hi > lo && is_ascii_trim_ws(s.unsafe_get(hi - 1)) {
    hi -= 1
  }
  if lo == 0 && hi == n {
    return id
  }
  self.intern_str_view(s.unsafe_view(start=lo, end=hi))
}

///|
fn clamp_i64_to_utf16_len(x : Int64, len : Int32) -> Int32 {
  let len64 = len.to_int64()
  if x <= 0L {
    0
  } else if x >= len64 {
    len
  } else {
    x.to_int()
  }
}

///|
/// Pure UTF-16 half-open slice `[start, end)` clamping in `Int64` before `.to_int()`.
/// Uses raw `unsafe_view` so surrogate boundaries are never shifted or trapped.
fn ValTable::str_slice_utf16(
  self : ValTable,
  id : ValId,
  start : Int64,
  end : Int64,
) -> ValId raise DatalogError {
  if id.tag() != TAG_STR {
    abort("internal invariant violated: str_slice_utf16 requires TAG_STR")
  }
  let s = self.strings[id.payload()]
  let n = s.length()
  let lo = clamp_i64_to_utf16_len(start, n)
  let hi = clamp_i64_to_utf16_len(end, n)
  if lo == 0 && hi == n {
    return id
  }
  if lo >= hi {
    return self.intern_str("")
  }
  self.intern_str_view(s.unsafe_view(start=lo, end=hi))
}

///|
/// Splits `s_id` by `sep_id` into a canonical deduplicated `Set` of `Str`s.
/// - `sep == ""`: splits into Unicode scalar units (valid surrogate pairs stay
///   2 code units, lone surrogates stay 1 code unit; `"" -> set[]`).
/// - `sep != ""`: non-overlapping left-to-right split (`str_split_set("", ",") == set[""]`),
///   with single-element fast path and on-the-fly `ValId.0` deduplication.
fn ValTable::str_split_set(
  self : ValTable,
  s_id : ValId,
  sep_id : ValId,
) -> ValId raise DatalogError {
  if s_id.tag() != TAG_STR || sep_id.tag() != TAG_STR {
    abort("internal invariant violated: str_split_set requires TAG_STR")
  }
  let s = self.strings[s_id.payload()]
  let sep = self.strings[sep_id.payload()]
  let n = s.length()
  let sep_len = sep.length()
  let ids : Array[ValId] = []
  let mut next_compact = 256
  let push_vid = fn(vid : ValId) -> Unit {
    ids.push(vid)
    if ids.length() >= next_compact {
      sort_dedup_valids_inplace(ids)
      let cur = ids.length()
      let doubled = if cur >= 1_073_741_823 { 2_147_483_647 } else { cur * 2 }
      next_compact = if doubled > 256 { doubled } else { 256 }
    }
  }
  if sep_len == 0 {
    if n == 0 {
      return val_empty_set
    }
    let first_step = utf16_step(s, 0, n)
    if first_step == n {
      return self.intern_sorted_set([s_id])
    }
    let mut i = 0
    while i < n {
      let step = utf16_step(s, i, n)
      push_vid(self.intern_str_view(s.unsafe_view(start=i, end=i + step)))
      i += step
    }
    sort_dedup_valids_inplace(ids)
    return self.intern_sorted_set(ids)
  }
  let first_hit = match s.find(sep) {
    None => return self.intern_sorted_set([s_id])
    Some(pos) => pos
  }
  let push_part = fn(start : Int32, end : Int32) -> Unit raise DatalogError {
    push_vid(self.intern_str_view(s.unsafe_view(start~, end~)))
  }
  push_part(0, first_hit)
  let mut cursor = first_hit + sep_len
  while cursor <= n {
    let rem = s.unsafe_view(start=cursor, end=n)
    match rem.find(sep) {
      None => {
        push_part(cursor, n)
        break
      }
      Some(rel) => {
        push_part(cursor, cursor + rel)
        cursor = cursor + rel + sep_len
      }
    }
  }
  sort_dedup_valids_inplace(ids)
  self.intern_sorted_set(ids)
}

///|
/// Live UTF-16 code-unit bounded string builder preventing exponential DAG OOM
/// during iterative `to_str(v)` formatting of nested `Set` values.
priv struct BoundedStrWriter {
  buf : StringBuilder
  cap_units : Int32
  max_string_bytes : Int32
  mut written : Int32
}

///|
fn BoundedStrWriter::breserve(
  self : BoundedStrWriter,
  add : Int32,
) -> Unit raise DatalogError {
  if add < 0 || add > self.cap_units - self.written {
    raise DatalogError::resource_limit(
      "max_string_bytes",
      self.max_string_bytes,
    )
  }
  self.written += add
}

///|
fn BoundedStrWriter::bwrite_str(
  self : BoundedStrWriter,
  s : String,
) -> Unit raise DatalogError {
  self.breserve(s.length())
  self.buf.write_string(s)
}

///|
fn BoundedStrWriter::bwrite_view(
  self : BoundedStrWriter,
  sv : StringView,
) -> Unit raise DatalogError {
  self.breserve(sv.length())
  self.buf.write_view(sv)
}

///|
fn BoundedStrWriter::bwrite_ascii_char(
  self : BoundedStrWriter,
  c : Char,
) -> Unit raise DatalogError {
  self.breserve(1)
  self.buf.write_char(c)
}

///|
fn write_json_escaped_bounded(
  s : String,
  w : BoundedStrWriter,
) -> Unit raise DatalogError {
  w.bwrite_ascii_char('"')
  let n = s.length()
  let mut run_start = 0
  for i = 0; i < n; i = i + 1 {
    let u = s.unsafe_get(i)
    if u == '"' || u == '\\' || u < 0x20 {
      if i > run_start {
        w.bwrite_view(s.unsafe_view(start=run_start, end=i))
      }
      match u {
        '"' => w.bwrite_str("\\\"")
        '\\' => w.bwrite_str("\\\\")
        '\b' => w.bwrite_str("\\b")
        0x0C => w.bwrite_str("\\f")
        '\n' => w.bwrite_str("\\n")
        '\r' => w.bwrite_str("\\r")
        '\t' => w.bwrite_str("\\t")
        _ => {
          let code = u.to_int()
          w.bwrite_str("\\u00")
          w.bwrite_ascii_char(val_hex_nibble((code >> 4) & 0xF))
          w.bwrite_ascii_char(val_hex_nibble(code & 0xF))
        }
      }
      run_start = i + 1
    }
  }
  if run_start < n {
    w.bwrite_view(s.unsafe_view(start=run_start, end=n))
  }
  w.bwrite_ascii_char('"')
}

///|
/// Formats any `ValId` into an interned `Str` `ValId`:
/// - `Str(s)` returns `id` directly (unquoted identity fast path).
/// - `Float` normalizes `-0.0 -> "0"` and formats via `Double::to_string()`.
/// - Compound values (`Set`, `Interval`, `Custom`) are formatted iteratively
///   directly over `ValId`s with live `cap_units` `max_string_bytes` protection
///   and ZERO `materialize` allocation.
fn ValTable::val_to_str(
  self : ValTable,
  id : ValId,
) -> ValId raise DatalogError {
  let t = id.tag()
  if t == TAG_STR {
    return id
  }
  if t == TAG_INLINE_INT {
    return self.intern_str(unpack_inline_int(id).to_string())
  }
  if t == TAG_BIG_INT {
    return self.intern_str(self.int64s[id.payload()].to_string())
  }
  if t == TAG_FLOAT {
    let d = self.floats[id.payload()]
    return self.intern_str(if d == 0.0 { "0" } else { d.to_string() })
  }
  if id == val_true {
    return self.intern_str("true")
  }
  if id == val_false {
    return self.intern_str("false")
  }
  if id == val_interval_empty {
    return self.intern_str("IntervalEmpty")
  }
  if id == val_top {
    return self.intern_str("Top")
  }
  if id == val_empty_set {
    return self.intern_str("set[]")
  }
  let max_existing = self.string_bytes / 2
  let rem_units = if self.max_string_bytes > self.string_bytes {
    (self.max_string_bytes - self.string_bytes) / 2
  } else {
    0
  }
  let cap_units = if rem_units > max_existing {
    rem_units
  } else {
    max_existing
  }
  let w : BoundedStrWriter = {
    buf: StringBuilder(),
    cap_units,
    max_string_bytes: self.max_string_bytes,
    written: 0,
  }
  let memo = SetSortMemo::new()
  let stack_arrs : Array[Array[ValId]] = []
  let stack_pos : Array[Int32] = []
  let write_vid_leaf = fn(vid : ValId) -> Array[ValId]? raise DatalogError {
    let vt = vid.tag()
    if vt == TAG_INLINE_INT {
      w.bwrite_str(unpack_inline_int(vid).to_string())
      None
    } else if vt == TAG_BIG_INT {
      w.bwrite_str(self.int64s[vid.payload()].to_string())
      None
    } else if vt == TAG_FLOAT {
      let d = self.floats[vid.payload()]
      w.bwrite_str(if d == 0.0 { "0" } else { d.to_string() })
      None
    } else if vt == TAG_STR {
      write_json_escaped_bounded(self.strings[vid.payload()], w)
      None
    } else if vt == TAG_SET {
      w.bwrite_str("set[")
      Some(self.sorted_set_semantic_memo(vid, memo))
    } else if vt == TAG_INTERVAL {
      let (lo, hi) = self.interval_bounds(vid)
      w.bwrite_ascii_char('[')
      match lo {
        None => w.bwrite_str("-inf")
        Some(a) => w.bwrite_str(a.to_string())
      }
      w.bwrite_str(", ")
      match hi {
        None => w.bwrite_str("+inf")
        Some(b) => w.bwrite_str(b.to_string())
      }
      w.bwrite_ascii_char(']')
      None
    } else if vt == TAG_EXT {
      let e = self.exts[vid.payload()]
      w.bwrite_str("Custom(")
      w.bwrite_str(e.tag.to_string())
      w.bwrite_str(", len=")
      w.bwrite_str(e.payload.length().to_string())
      w.bwrite_ascii_char(')')
      None
    } else if vid == val_true {
      w.bwrite_str("true")
      None
    } else if vid == val_false {
      w.bwrite_str("false")
      None
    } else if vid == val_interval_empty {
      w.bwrite_str("IntervalEmpty")
      None
    } else if vid == val_top {
      w.bwrite_str("Top")
      None
    } else {
      abort("internal invariant violated: attempted to format VAL_BOTTOM")
    }
  }
  match write_vid_leaf(id) {
    None => ()
    Some(xs) => {
      stack_arrs.push(xs)
      stack_pos.push(0)
    }
  }
  while stack_arrs.length() > 0 {
    let top_idx = stack_arrs.length() - 1
    let elems = stack_arrs[top_idx]
    let pos = stack_pos[top_idx]
    if pos < elems.length() {
      if pos > 0 {
        w.bwrite_str(", ")
      }
      stack_pos[top_idx] = pos + 1
      match write_vid_leaf(elems[pos]) {
        None => ()
        Some(sub) => {
          stack_arrs.push(sub)
          stack_pos.push(0)
        }
      }
    } else {
      w.bwrite_ascii_char(']')
      ignore(stack_arrs.pop())
      ignore(stack_pos.pop())
    }
  }
  self.intern_str(w.buf.to_string())
}
