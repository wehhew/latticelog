///|
/// Fixed-seed, zero-allocation deterministic 32-bit hash mixer.
/// Identical across `wasm`, `wasm-gc`, `js`, and `native`.
const HASH_SEED : UInt32 = 0x811C_9DC5U

///|
fn mix_u32(h : UInt32, x : UInt32) -> UInt32 {
  let mut v = h ^ x
  v = v * 0x0100_0193U
  v = v ^ (v >> 16)
  v
}

///|
fn mix_u64(h : UInt32, x : UInt64) -> UInt32 {
  let lo = x.to_uint()
  let hi = (x >> 32).to_uint()
  mix_u32(mix_u32(h, lo), hi)
}

///|
fn finalize_hash(h : UInt32) -> UInt32 {
  let mut v = h
  v = v ^ (v >> 16)
  v = v * 0x85EB_CA6BU
  v = v ^ (v >> 13)
  v = v * 0xC2B2_AE35U
  v = v ^ (v >> 16)
  v
}

///|
/// Deterministic UTF-16 code-unit hash for a `String`.
fn hash_str_utf16(s : String) -> UInt32 {
  let mut h = mix_u32(HASH_SEED, s.length().reinterpret_as_uint())
  for i = 0; i < s.length(); i = i + 1 {
    h = mix_u32(h, s.unsafe_get(i).to_uint())
  }
  finalize_hash(h)
}

///|
/// Deterministic UTF-16 code-unit hash for a `StringView` (matches `hash_str_utf16`).
fn hash_str_view_utf16(sv : StringView) -> UInt32 {
  let mut h = mix_u32(HASH_SEED, sv.length().reinterpret_as_uint())
  for i = 0; i < sv.length(); i = i + 1 {
    h = mix_u32(h, sv.unsafe_get(i).to_uint())
  }
  finalize_hash(h)
}

///|
/// Deterministic hash over a `Bytes` payload.
fn hash_bytes(tag : Int32, b : Bytes) -> UInt32 {
  let mut h = mix_u32(HASH_SEED, tag.reinterpret_as_uint())
  h = mix_u32(h, b.length().reinterpret_as_uint())
  for i = 0; i < b.length(); i = i + 1 {
    h = mix_u32(h, b[i].to_uint())
  }
  finalize_hash(h)
}

///|
/// Checked unary negation on `Int64`.
fn checked_neg_i64(a : Int64) -> Int64 raise DatalogError {
  if a == @int64.MIN_VALUE {
    raise DatalogError::integer_overflow("Int64 negation overflow on MIN_VALUE")
  }
  -a
}

///|
/// Checked addition on `Int64` (prevents wrapping from inverting lattice order).
fn checked_add_i64(a : Int64, b : Int64) -> Int64 raise DatalogError {
  let s = a + b
  if ((a ^ s) & (b ^ s)) < 0L {
    raise DatalogError::integer_overflow("Int64 addition overflow: \{a} + \{b}")
  }
  s
}

///|
/// Checked subtraction on `Int64`.
fn checked_sub_i64(a : Int64, b : Int64) -> Int64 raise DatalogError {
  let d = a - b
  if ((a ^ b) & (a ^ d)) < 0L {
    raise DatalogError::integer_overflow(
      "Int64 subtraction overflow: \{a} - \{b}",
    )
  }
  d
}

///|
/// Checked multiplication on `Int64` with division-free fast path for 32-bit
/// operands (covers 100% of 29-bit inline integers).
fn checked_mul_i64(a : Int64, b : Int64) -> Int64 raise DatalogError {
  if a == a.to_int().to_int64() && b == b.to_int().to_int64() {
    // (-2^31)^2 = 2^62 < 2^63 - 1: provably overflow-free in Int64.
    return a * b
  }
  if a == 0L || b == 0L {
    return 0L
  }
  if (a == @int64.MIN_VALUE && b == -1L) || (b == @int64.MIN_VALUE && a == -1L) {
    raise DatalogError::integer_overflow(
      "Int64 multiplication overflow: \{a} * \{b}",
    )
  }
  let p = a * b
  if p / a != b {
    raise DatalogError::integer_overflow(
      "Int64 multiplication overflow: \{a} * \{b}",
    )
  }
  p
}

///|
/// 4-target trap-free checked division on `Int64`.
fn checked_div_i64(a : Int64, b : Int64) -> Int64 raise DatalogError {
  if b == 0L {
    raise DatalogError::division_by_zero("Int64 division by zero: \{a} / 0")
  }
  if a == @int64.MIN_VALUE && b == -1L {
    raise DatalogError::integer_overflow(
      "Int64 division overflow: MIN_VALUE / -1",
    )
  }
  a / b
}

///|
/// 4-target trap-free checked remainder on `Int64` (shares `(MIN_VALUE, -1)`
/// overflow guard with division per Round 2 Decision 4).
fn checked_mod_i64(a : Int64, b : Int64) -> Int64 raise DatalogError {
  if b == 0L {
    raise DatalogError::division_by_zero("Int64 modulo by zero: \{a} % 0")
  }
  if a == @int64.MIN_VALUE && b == -1L {
    raise DatalogError::integer_overflow(
      "Int64 modulo overflow: MIN_VALUE % -1",
    )
  }
  a % b
}

///|
/// Canonicalizes finite `Double` (`-0.0 -> +0.0`), rejecting `NaN`/`±Infinity`.
fn canon_float(d : Double) -> Double raise DatalogError {
  if !d.is_finite() {
    raise DatalogError::float_non_finite("Non-finite floating-point value")
  }
  if d == 0.0 {
    0.0
  } else {
    d
  }
}

///|
fn checked_add_f64(a : Double, b : Double) -> Double raise DatalogError {
  canon_float(a + b)
}

///|
fn checked_sub_f64(a : Double, b : Double) -> Double raise DatalogError {
  canon_float(a - b)
}

///|
fn checked_mul_f64(a : Double, b : Double) -> Double raise DatalogError {
  canon_float(a * b)
}

///|
fn checked_div_f64(a : Double, b : Double) -> Double raise DatalogError {
  if b == 0.0 {
    raise DatalogError::division_by_zero("Float division by zero")
  }
  canon_float(a / b)
}

///|
/// Trap-free `Double -> Int64` truncation guarded to `[-2^63, 2^63)` so Wasm
/// `i64.trunc_f64_s` and native C casts never invoke UB or trap.
fn checked_double_to_int64(d : Double) -> Int64 raise DatalogError {
  let c = canon_float(d)
  if c < -9223372036854775808.0 || c >= 9223372036854775808.0 {
    raise DatalogError::integer_overflow(
      "Float to Int64 conversion out of range: \{c}",
    )
  }
  c.trunc().to_int64()
}

///|
fn abs_u64(x : Int64) -> UInt64 {
  if x >= 0L {
    x.reinterpret_as_uint64()
  } else {
    (-(x + 1L)).reinterpret_as_uint64() + 1UL
  }
}

///|
priv enum ExtBound {
  NegInf
  Fin(Int64)
  PosInf
}

///|
fn ext_min(a : ExtBound, b : ExtBound) -> ExtBound {
  match (a, b) {
    (NegInf, _) | (_, NegInf) => NegInf
    (PosInf, x) | (x, PosInf) => x
    (Fin(x), Fin(y)) => Fin(if x < y { x } else { y })
  }
}

///|
fn ext_max(a : ExtBound, b : ExtBound) -> ExtBound {
  match (a, b) {
    (PosInf, _) | (_, PosInf) => PosInf
    (NegInf, x) | (x, NegInf) => x
    (Fin(x), Fin(y)) => Fin(if x > y { x } else { y })
  }
}

///|
fn sat_add_ext(a : Int64, b : Int64) -> ExtBound {
  let s = a + b
  if ((a ^ s) & (b ^ s)) < 0L {
    if a < 0L {
      NegInf
    } else {
      PosInf
    }
  } else {
    Fin(s)
  }
}

///|
fn sat_sub_ext(a : Int64, b : Int64) -> ExtBound {
  let d = a - b
  if ((a ^ b) & (a ^ d)) < 0L {
    if a < 0L {
      NegInf
    } else {
      PosInf
    }
  } else {
    Fin(d)
  }
}

///|
fn sat_mul_ext(a : ExtBound, b : ExtBound) -> ExtBound {
  match (a, b) {
    (Fin(0L), _) | (_, Fin(0L)) => Fin(0L)
    (NegInf, NegInf) | (PosInf, PosInf) => PosInf
    (NegInf, PosInf) | (PosInf, NegInf) => NegInf
    (NegInf, Fin(y)) | (Fin(y), NegInf) => if y > 0L { NegInf } else { PosInf }
    (PosInf, Fin(y)) | (Fin(y), PosInf) => if y > 0L { PosInf } else { NegInf }
    (Fin(x), Fin(y)) => {
      let neg = (x < 0L) != (y < 0L)
      let ax = abs_u64(x)
      let ay = abs_u64(y)
      let limit : UInt64 = if neg {
        0x8000_0000_0000_0000UL
      } else {
        0x7FFF_FFFF_FFFF_FFFFUL
      }
      if ax > limit / ay {
        if neg {
          NegInf
        } else {
          PosInf
        }
      } else {
        let mag = ax * ay
        if neg {
          if mag == 0x8000_0000_0000_0000UL {
            Fin(@int64.MIN_VALUE)
          } else {
            Fin(-mag.reinterpret_as_int64())
          }
        } else {
          Fin(mag.reinterpret_as_int64())
        }
      }
    }
  }
}

///|
fn ext_to_lo(b : ExtBound) -> Int64? {
  match b {
    NegInf => None
    Fin(v) => Some(v)
    PosInf => Some(@int64.MAX_VALUE)
  }
}

///|
fn ext_to_hi(b : ExtBound) -> Int64? {
  match b {
    PosInf => None
    Fin(v) => Some(v)
    NegInf => Some(@int64.MIN_VALUE)
  }
}

///|
fn interval_add_bounds(
  l1 : Int64?,
  h1 : Int64?,
  l2 : Int64?,
  h2 : Int64?,
) -> (Int64?, Int64?) {
  let lo = match (l1, l2) {
    (None, _) | (_, None) => None
    (Some(a), Some(b)) => ext_to_lo(sat_add_ext(a, b))
  }
  let hi = match (h1, h2) {
    (None, _) | (_, None) => None
    (Some(a), Some(b)) => ext_to_hi(sat_add_ext(a, b))
  }
  (lo, hi)
}

///|
fn interval_sub_bounds(
  l1 : Int64?,
  h1 : Int64?,
  l2 : Int64?,
  h2 : Int64?,
) -> (Int64?, Int64?) {
  let lo = match (l1, h2) {
    (None, _) | (_, None) => None
    (Some(a), Some(b)) => ext_to_lo(sat_sub_ext(a, b))
  }
  let hi = match (h1, l2) {
    (None, _) | (_, None) => None
    (Some(a), Some(b)) => ext_to_hi(sat_sub_ext(a, b))
  }
  (lo, hi)
}

///|
fn interval_mul_bounds(
  l1 : Int64?,
  h1 : Int64?,
  l2 : Int64?,
  h2 : Int64?,
) -> (Int64?, Int64?) {
  let a0 = match l1 {
    None => NegInf
    Some(v) => Fin(v)
  }
  let a1 = match h1 {
    None => PosInf
    Some(v) => Fin(v)
  }
  let b0 = match l2 {
    None => NegInf
    Some(v) => Fin(v)
  }
  let b1 = match h2 {
    None => PosInf
    Some(v) => Fin(v)
  }
  let p0 = sat_mul_ext(a0, b0)
  let p1 = sat_mul_ext(a0, b1)
  let p2 = sat_mul_ext(a1, b0)
  let p3 = sat_mul_ext(a1, b1)
  (
    ext_to_lo(ext_min(ext_min(p0, p1), ext_min(p2, p3))),
    ext_to_hi(ext_max(ext_max(p0, p1), ext_max(p2, p3))),
  )
}

///|
/// Zero-allocation strict pure-ASCII decimal `Int64` parser (`^[+-]?[0-9]+$`).
/// Rejects surrounding whitespace, underscores, hex/octal prefixes, empty inputs,
/// and values outside `[INT64_MIN, INT64_MAX]`, returning `None`.
fn parse_int64_ascii(s : String) -> Int64? {
  let n = s.length()
  if n == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  let first = s.unsafe_get(0)
  if first == '-' {
    neg = true
    i = 1
  } else if first == '+' {
    i = 1
  }
  if i >= n {
    return None
  }
  let limit : UInt64 = if neg {
    0x8000_0000_0000_0000UL
  } else {
    0x7FFF_FFFF_FFFF_FFFFUL
  }
  let cutoff_div : UInt64 = limit / 10UL
  let cutoff_rem : UInt64 = limit % 10UL
  let mut acc : UInt64 = 0UL
  while i < n {
    let u = s.unsafe_get(i)
    if u < '0' || u > '9' {
      return None
    }
    let d = (u.to_int() - 48).to_uint64()
    if acc > cutoff_div || (acc == cutoff_div && d > cutoff_rem) {
      return None
    }
    acc = acc * 10UL + d
    i += 1
  }
  if neg {
    if acc == 0x8000_0000_0000_0000UL {
      Some(@int64.MIN_VALUE)
    } else {
      Some(-acc.reinterpret_as_int64())
    }
  } else {
    Some(acc.reinterpret_as_int64())
  }
}
