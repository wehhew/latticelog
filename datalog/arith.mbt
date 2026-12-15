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
