///|
/// Strict RFC 8259 numeric, surrogate-safe JSON string, schema-guided row/value
/// validation/decoding, and tagged-mode query encoding for `wehhew/latticelog_js_bridge`.

///|
const MAX_SAFE_JSON_INT : Int64 = 9_007_199_254_740_991L

///|
const MIN_SAFE_JSON_INT : Int64 = -9_007_199_254_740_991L

///|
const MAX_SAFE_JSON_F64 : Double = 9007199254740991.0

///|
const MIN_SAFE_JSON_F64 : Double = -9007199254740991.0

///|
const MAX_VALUE_DEPTH : Int32 = 64

///|
const MAX_VALUE_NODES_DEFAULT : Int32 = 4_000_000

///|
priv enum ColEncoding {
  EncNumber
  EncString
  EncTagged
}

///|
priv struct NodeBudget {
  mut remaining : Int32
}

///|
fn new_node_budget(limit : Int32) -> NodeBudget {
  let eff = if limit < MAX_VALUE_NODES_DEFAULT {
    MAX_VALUE_NODES_DEFAULT
  } else {
    limit
  }
  { remaining: eff }
}

///|
fn NodeBudget::charge(
  self : NodeBudget,
  n : Int32,
  context : String,
) -> Unit raise @latticelog.DatalogError {
  if self.remaining < n {
    raise @latticelog.DatalogError::resource_limit(
      "\{context} node budget exceeded",
      MAX_VALUE_NODES_DEFAULT,
    )
  }
  self.remaining -= n
}

///|
fn truncate_msg(s : String, max_units : Int32) -> String {
  if s.length() <= max_units {
    return s
  }
  let mut end = max_units
  if end > 0 && end < s.length() {
    let prev = s.unsafe_get(end - 1)
    if prev >= 0xD800 && prev <= 0xDBFF {
      end -= 1
    }
  }
  s.clamped_view(start=0, end~).to_owned() + "..."
}

///|
/// Replaces unpaired UTF-16 surrogates with `U+FFFD` so JSON output is strictly valid UTF-8.
/// Zero-allocation fast path when no lone surrogates exist.
fn sanitize_json_str(s : String) -> String {
  let n = s.length()
  let mut i = 0
  let mut first_bad = -1
  while i < n {
    let u = s.unsafe_get(i)
    if u >= 0xD800 && u <= 0xDBFF {
      if i + 1 < n {
        let low = s.unsafe_get(i + 1)
        if low >= 0xDC00 && low <= 0xDFFF {
          i += 2
          continue
        }
      }
      first_bad = i
      break
    } else if u >= 0xDC00 && u <= 0xDFFF {
      first_bad = i
      break
    }
    i += 1
  }
  if first_bad < 0 {
    return s
  }
  let buf = StringBuilder(capacity=n)
  let mut run_start = 0
  i = first_bad
  while i < n {
    let u = s.unsafe_get(i)
    if u >= 0xD800 && u <= 0xDBFF {
      if i + 1 < n {
        let low = s.unsafe_get(i + 1)
        if low >= 0xDC00 && low <= 0xDFFF {
          i += 2
          continue
        }
      }
      if i > run_start {
        buf.write_view(s.unsafe_view(start=run_start, end=i))
      }
      buf.write_char('\u{FFFD}')
      i += 1
      run_start = i
    } else if u >= 0xDC00 && u <= 0xDFFF {
      if i > run_start {
        buf.write_view(s.unsafe_view(start=run_start, end=i))
      }
      buf.write_char('\u{FFFD}')
      i += 1
      run_start = i
    } else {
      i += 1
    }
  }
  if run_start < n {
    buf.write_view(s.unsafe_view(start=run_start, end=n))
  }
  buf.to_string()
}

///|
fn safe_json_string(s : String) -> Json {
  Json::string(sanitize_json_str(s))
}

///|
fn raw_has_frac_or_exp(raw : String) -> Bool {
  for i = 0; i < raw.length(); i = i + 1 {
    let c = raw.unsafe_get(i)
    if c == '.' || c == 'e' || c == 'E' {
      return true
    }
  }
  false
}

///|
fn parse_json_strict(input : String) -> Json raise @latticelog.DatalogError {
  @json.parse(input, preserve_number_repr=true) catch {
    err =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        truncate_msg(err.to_string(), 160),
      )
  }
}

///|
fn canon_float(d : Double) -> Double raise @latticelog.DatalogError {
  if !d.is_finite() {
    raise @latticelog.DatalogError::float_non_finite(
      "non-finite Float value rejected",
    )
  }
  if d == 0.0 {
    0.0
  } else {
    d
  }
}

///|
/// Exact RFC 8259 decimal-with-exponent integer parser into `Int64`.
fn parse_rfc8259_exact_i64(raw : String) -> Int64 raise @latticelog.DatalogError {
  let n = raw.length()
  if n == 0 {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "empty JSON number representation",
    )
  }
  let mut i = 0
  let mut neg = false
  if raw.unsafe_get(i) == '-' {
    neg = true
    i += 1
  }
  if i >= n {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "malformed JSON number `\{truncate_msg(raw, 64)}`",
    )
  }
  let int_start = i
  let first_d = raw.unsafe_get(i)
  if first_d == '0' {
    i += 1
  } else if first_d >= '1' && first_d <= '9' {
    i += 1
    while i < n && raw.unsafe_get(i) >= '0' && raw.unsafe_get(i) <= '9' {
      i += 1
    }
  } else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "malformed JSON number `\{truncate_msg(raw, 64)}`",
    )
  }
  let int_end = i
  let mut frac_start = i
  let mut frac_end = i
  if i < n && raw.unsafe_get(i) == '.' {
    i += 1
    frac_start = i
    while i < n && raw.unsafe_get(i) >= '0' && raw.unsafe_get(i) <= '9' {
      i += 1
    }
    frac_end = i
    if frac_end == frac_start {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "malformed JSON number `\{truncate_msg(raw, 64)}`",
      )
    }
  }
  let mut exp_val = 0L
  let mut exp_clamped_pos = false
  let mut exp_clamped_neg = false
  if i < n && (raw.unsafe_get(i) == 'e' || raw.unsafe_get(i) == 'E') {
    i += 1
    let mut exp_neg = false
    if i < n && (raw.unsafe_get(i) == '+' || raw.unsafe_get(i) == '-') {
      exp_neg = raw.unsafe_get(i) == '-'
      i += 1
    }
    let exp_start = i
    let mut mag = 0L
    while i < n && raw.unsafe_get(i) >= '0' && raw.unsafe_get(i) <= '9' {
      let d = (raw.unsafe_get(i).to_int() - 48).to_int64()
      if mag <= 1_000_000L {
        mag = mag * 10L + d
      }
      i += 1
    }
    if i == exp_start {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "malformed JSON number `\{truncate_msg(raw, 64)}`",
      )
    }
    if mag > 1_000_000L {
      if exp_neg {
        exp_clamped_neg = true
      } else {
        exp_clamped_pos = true
      }
    } else {
      exp_val = if exp_neg { -mag } else { mag }
    }
  }
  if i != n {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "malformed JSON number `\{truncate_msg(raw, 64)}`",
    )
  }
  let digits : Array[Int64] = []
  let mut started = false
  let mut trailing_zeros = 0L
  let push_range = fn(
    lo : Int32,
    hi : Int32,
  ) -> Unit raise @latticelog.DatalogError {
    for p = lo; p < hi; p = p + 1 {
      let d = (raw.unsafe_get(p).to_int() - 48).to_int64()
      if !started {
        if d != 0L {
          started = true
          digits.push(d)
        }
      } else if d == 0L {
        trailing_zeros += 1L
      } else {
        if digits.length().to_int64() + trailing_zeros + 1L > 19L {
          raise @latticelog.DatalogError::make(
            JsonPrecisionError,
            "JSON number `\{truncate_msg(raw, 64)}` overflows Int64 range",
          )
        }
        for _z = 0L; _z < trailing_zeros; _z = _z + 1L {
          digits.push(0L)
        }
        trailing_zeros = 0L
        digits.push(d)
      }
    }
  }
  push_range(int_start, int_end)
  let frac_len = (frac_end - frac_start).to_int64()
  push_range(frac_start, frac_end)
  if digits.length() == 0 {
    return 0L
  }
  if exp_clamped_neg || exp_clamped_pos {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_msg(raw, 64)}` is not an exact Int64",
    )
  }
  let eff_exp = exp_val - frac_len + trailing_zeros
  if eff_exp < 0L {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_msg(raw, 64)}` has fractional digits and cannot decode losslessly to Int64",
    )
  }
  let total_digits = digits.length().to_int64() + eff_exp
  if total_digits > 19L {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_msg(raw, 64)}` overflows Int64 range",
    )
  }
  let min_div_10 = -922_337_203_685_477_580L
  let mut acc = 0L
  for d in digits {
    if acc < min_div_10 || (acc == min_div_10 && d > 8L) {
      raise @latticelog.DatalogError::make(
        JsonPrecisionError,
        "JSON number `\{truncate_msg(raw, 64)}` overflows Int64 range",
      )
    }
    acc = acc * 10L - d
  }
  for _z = 0L; _z < eff_exp; _z = _z + 1L {
    if acc < min_div_10 {
      raise @latticelog.DatalogError::make(
        JsonPrecisionError,
        "JSON number `\{truncate_msg(raw, 64)}` overflows Int64 range",
      )
    }
    acc = acc * 10L
  }
  if neg {
    acc
  } else if acc == @int64.MIN_VALUE {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_msg(raw, 64)}` overflows Int64::MAX_VALUE",
    )
  } else {
    -acc
  }
}

///|
/// Strict base-10 signed integer string parser (`^-?[0-9]+$`).
fn parse_strict_decimal_i64_str(s : String) -> Int64 raise @latticelog.DatalogError {
  let n = s.length()
  if n == 0 {
    raise @latticelog.DatalogError::make(InvalidJson, "empty integer string")
  }
  let mut i = 0
  let mut neg = false
  if s.unsafe_get(0) == '-' {
    neg = true
    i = 1
  }
  if i >= n {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "invalid integer string `\{truncate_msg(s, 64)}`",
    )
  }
  for p = i; p < n; p = p + 1 {
    let ch = s.unsafe_get(p)
    if ch < '0' || ch > '9' {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "invalid integer string `\{truncate_msg(s, 64)}`",
      )
    }
  }
  let min_div_10 = -922_337_203_685_477_580L
  let mut acc = 0L
  for p = i; p < n; p = p + 1 {
    let d = (s.unsafe_get(p).to_int() - 48).to_int64()
    if acc < min_div_10 || (acc == min_div_10 && d > 8L) {
      raise @latticelog.DatalogError::make(
        JsonPrecisionError,
        "integer string `\{truncate_msg(s, 64)}` overflows Int64 range",
      )
    }
    acc = acc * 10L - d
  }
  if neg {
    acc
  } else if acc == @int64.MIN_VALUE {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "integer string `\{truncate_msg(s, 64)}` overflows Int64::MAX_VALUE",
    )
  } else {
    -acc
  }
}

///|
fn parse_nonneg_int32_json(
  j : Json,
  field : String,
) -> Int32 raise @latticelog.DatalogError {
  match j {
    Number(d, repr~) => {
      let cf = canon_float(d)
      if cf < 0.0 {
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "field `\{field}` must be a non-negative Int32",
        )
      }
      match repr {
        Some(raw) => {
          if raw_has_frac_or_exp(raw) {
            if cf == cf.trunc() && cf > 2147483647.0 {
              raise @latticelog.DatalogError::make(
                JsonPrecisionError,
                "field `\{field}` out of non-negative Int32 range",
              )
            }
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "field `\{field}` must be an exact Int32 integer",
            )
          }
          let v = parse_rfc8259_exact_i64(raw)
          if v < 0L || v > 2_147_483_647L {
            raise @latticelog.DatalogError::make(
              JsonPrecisionError,
              "field `\{field}` out of non-negative Int32 range",
            )
          }
          v.to_int()
        }
        None => {
          if cf != cf.trunc() || cf > 2147483647.0 {
            raise @latticelog.DatalogError::make(
              JsonPrecisionError,
              "field `\{field}` out of non-negative Int32 range",
            )
          }
          cf.to_int()
        }
      }
    }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "field `\{field}` must be an Int32 integer",
      )
  }
}

///|
fn hex_nibble(n : Int32) -> Char {
  if n < 10 {
    (48 + n).unsafe_to_char()
  } else {
    (87 + n).unsafe_to_char()
  }
}

///|
fn bytes_to_lower_hex(bs : Bytes) -> String {
  let buf = StringBuilder()
  for i = 0; i < bs.length(); i = i + 1 {
    let b = bs[i].to_int()
    buf.write_char(hex_nibble((b >> 4) & 0xF))
    buf.write_char(hex_nibble(b & 0xF))
  }
  buf.to_string()
}

///|
fn hex_char_val(u : UInt16) -> Int32? {
  if u >= '0' && u <= '9' {
    Some(u.to_int() - 48)
  } else if u >= 'a' && u <= 'f' {
    Some(u.to_int() - 87)
  } else if u >= 'A' && u <= 'F' {
    Some(u.to_int() - 55)
  } else {
    None
  }
}

///|
fn parse_hex_bytes(s : String) -> Bytes raise @latticelog.DatalogError {
  let n = s.length()
  if (n & 1) != 0 {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "custom payload hex string must have even length",
    )
  }
  let half = n / 2
  let arr : FixedArray[Byte] = FixedArray::make(half, b'\x00')
  for i = 0; i < half; i = i + 1 {
    match
      (hex_char_val(s.unsafe_get(i * 2)), hex_char_val(s.unsafe_get(i * 2 + 1))) {
      (Some(hi), Some(lo)) => arr.unsafe_set(i, ((hi << 4) | lo).to_byte())
      _ =>
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "invalid hex character in custom payload",
        )
    }
  }
  Bytes::from_array(arr)
}

///|
fn is_json_top_sentinel(j : Json) -> Bool {
  match j {
    Object(m) if m.length() == 1 => m.get("$top") is Some(True)
    _ => false
  }
}

///|
/// Strict Int64 JSON validator/decoder closing the `9007199254740992.0` hole.
/// - When `allow_str_int == false` (typed `addFact`/`addFacts`/`retract`/`explain`):
///   - Rejects bare strings (`E004 TypeMismatch`).
///   - Rejects any `Number` with `.`/`e`/`E`: non-integer or `|d| > 2^53-1` -> `E014`,
///     safe-integer float (from `float(42)`) -> `E004`.
/// - When `allow_str_int == true` (`loadJsonRows`):
///   - Allows strict decimal integer strings (`AsString` round-trip).
///   - Still rejects `Number` with `.`/`e`/`E` when `d != d.trunc()` or `|d| > 2^53-1` (`E014`).
fn decode_strict_int(
  j : Json,
  allow_str_int : Bool,
) -> Int64 raise @latticelog.DatalogError {
  match j {
    Number(d, repr=Some(raw)) => {
      if raw_has_frac_or_exp(raw) {
        if !d.is_finite() {
          raise @latticelog.DatalogError::float_non_finite(
            "non-finite JSON number for Int",
          )
        }
        if d != d.trunc() || d < MIN_SAFE_JSON_F64 || d > MAX_SAFE_JSON_F64 {
          raise @latticelog.DatalogError::make(
            JsonPrecisionError,
            "JSON float `\{truncate_msg(raw, 64)}` cannot decode losslessly to Int64 (use bigint/int() for integers outside ±(2^53 - 1))",
          )
        }
        if !allow_str_int {
          raise @latticelog.DatalogError::type_mismatch(
            "expected Int value, got Float `\{truncate_msg(raw, 64)}`",
          )
        }
        return parse_rfc8259_exact_i64(raw)
      }
      parse_rfc8259_exact_i64(raw)
    }
    Number(d, repr=None) => {
      if !d.is_finite() {
        raise @latticelog.DatalogError::float_non_finite(
          "non-finite JSON number for Int",
        )
      }
      if d != d.trunc() || d < MIN_SAFE_JSON_F64 || d > MAX_SAFE_JSON_F64 {
        raise @latticelog.DatalogError::make(
          JsonPrecisionError,
          "JSON number \{d} outside exact safe Int range ±(2^53 - 1)",
        )
      }
      d.to_int64()
    }
    String(s) =>
      if allow_str_int {
        parse_strict_decimal_i64_str(s)
      } else {
        raise @latticelog.DatalogError::type_mismatch(
          "expected Int value, got Str (pass bigint or safe integer number, not string)",
        )
      }
    _ =>
      raise @latticelog.DatalogError::type_mismatch(
        "expected Int JSON value",
      )
  }
}

///|
/// Strict Float JSON validator/decoder:
/// - Rejects `String` with `E013 InvalidJson` (prevents `"NaN"` from masquerading as `E012`).
/// - Rejects bare exact integers outside `±(2^53 - 1)` with `E014 JsonPrecisionError`
///   (prevents large `bigint` from silently rounding into IEEE-754 double).
fn decode_strict_float(j : Json) -> Double raise @latticelog.DatalogError {
  match j {
    Number(d, repr=Some(raw)) => {
      let cf = canon_float(d)
      if !raw_has_frac_or_exp(raw) {
        let i = parse_rfc8259_exact_i64(raw)
        if i < MIN_SAFE_JSON_INT || i > MAX_SAFE_JSON_INT {
          raise @latticelog.DatalogError::make(
            JsonPrecisionError,
            "exact integer `\{truncate_msg(raw, 64)}` exceeds IEEE-754 safe precision ±(2^53 - 1) for Float column",
          )
        }
      }
      cf
    }
    Number(d, repr=None) => canon_float(d)
    String(_) =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "expected finite Float JSON number, got string",
      )
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "expected finite Float JSON number",
      )
  }
}

///|
fn decode_strict_interval(
  j : Json,
  allow_str_int : Bool,
) -> @latticelog.Value raise @latticelog.DatalogError {
  match j {
    Object(m) if m.length() == 1 =>
      match m.get("$interval") {
        Some(String(s)) if s == "empty" => IntervalEmpty
        Some(Object(inner)) if inner.length() == 2 =>
          match (inner.get("lo"), inner.get("hi")) {
            (Some(lo_j), Some(hi_j)) => {
              let lo : Int64? = match lo_j {
                Null => None
                other => Some(decode_strict_int(other, allow_str_int))
              }
              let hi : Int64? = match hi_j {
                Null => None
                other => Some(decode_strict_int(other, allow_str_int))
              }
              match (lo, hi) {
                (Some(a), Some(b)) if a > b => IntervalEmpty
                _ => Interval(lo~, hi~)
              }
            }
            _ =>
              raise @latticelog.DatalogError::make(
                InvalidJson,
                "interval object requires exact `lo` and `hi` keys",
              )
          }
        _ =>
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "invalid `$interval` JSON encoding",
          )
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "expected `$interval` sentinel object",
      )
  }
}

///|
fn decode_strict_custom(
  j : Json,
  allow_str_int : Bool,
) -> (Int32, Bytes) raise @latticelog.DatalogError {
  match j {
    Object(m) if m.length() == 2 =>
      match (m.get("$custom"), m.get("payload")) {
        (Some(tag_j), Some(String(hex))) => {
          let tag64 = decode_strict_int(tag_j, allow_str_int)
          if tag64 < -2_147_483_648L || tag64 > 2_147_483_647L {
            raise @latticelog.DatalogError::make(
              JsonPrecisionError,
              "custom tag \{tag64} out of Int32 range",
            )
          }
          let payload = parse_hex_bytes(hex)
          (tag64.to_int(), payload)
        }
        _ =>
          raise @latticelog.DatalogError::make(
            InvalidJson,
            "expected `{\"$custom\": Int32, \"payload\": \"<hex>\"}`",
          )
      }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "expected `$custom` sentinel object",
      )
  }
}

///|
priv struct SetDecodeFrame {
  elems : Array[Json]
  mut idx : Int32
  out : Array[@latticelog.Value]
}

///|
/// Iterative read-only `Set` decoder (depth <= 64, bounded node budget).
fn decode_strict_set(
  root : Json,
  allow_str_int : Bool,
  budget : NodeBudget,
) -> @latticelog.Value raise @latticelog.DatalogError {
  guard root is Array(root_elems) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "expected JSON array for Set value",
    )
  }
  budget.charge(1, "Set decoding")
  let stack : Array[SetDecodeFrame] = [
    { elems: root_elems, idx: 0, out: Array(capacity=root_elems.length()) },
  ]
  while stack.length() > 0 {
    let top_i = stack.length() - 1
    let frame = stack[top_i]
    if frame.idx < frame.elems.length() {
      let elem = frame.elems[frame.idx]
      frame.idx += 1
      match elem {
        Array(sub) => {
          if stack.length() >= MAX_VALUE_DEPTH {
            raise @latticelog.DatalogError::resource_limit(
              "nested Set depth exceeds limit",
              MAX_VALUE_DEPTH,
            )
          }
          budget.charge(1, "Set decoding")
          stack.push({ elems: sub, idx: 0, out: Array(capacity=sub.length()) })
        }
        other => {
          budget.charge(1, "Set decoding")
          frame.out.push(
            decode_strict_any_scalar(other, allow_str_int, budget),
          )
        }
      }
    } else {
      let finished = stack.unsafe_pop()
      let v : @latticelog.Value = Set(finished.out)
      if stack.length() == 0 {
        return v
      }
      stack[stack.length() - 1].out.push(v)
    }
  }
  Set([])
}

///|
fn decode_strict_any_scalar(
  j : Json,
  allow_str_int : Bool,
  budget : NodeBudget,
) -> @latticelog.Value raise @latticelog.DatalogError {
  match j {
    Null =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "JSON `null` is not allowed in relational columns",
      )
    True => Bool(true)
    False => Bool(false)
    String(s) => Str(s)
    Number(d, repr~) =>
      match repr {
        Some(raw) =>
          if raw_has_frac_or_exp(raw) {
            Float(canon_float(d))
          } else {
            Int(parse_rfc8259_exact_i64(raw))
          }
        None => {
          let cf = canon_float(d)
          if cf == cf.trunc() {
            if cf < MIN_SAFE_JSON_F64 || cf > MAX_SAFE_JSON_F64 {
              raise @latticelog.DatalogError::make(
                JsonPrecisionError,
                "JSON number \{d} outside safe integer range ±(2^53 - 1)",
              )
            }
            Int(cf.to_int64())
          } else {
            Float(cf)
          }
        }
      }
    Array(_) => decode_strict_set(j, allow_str_int, budget)
    Object(m) =>
      if m.length() == 1 && m.get("$top") is Some(True) {
        Top
      } else if m.length() == 1 && m.contains("$interval") {
        decode_strict_interval(j, allow_str_int)
      } else if m.length() == 2 &&
        m.contains("$custom") &&
        m.contains("payload") {
        let (tag, payload) = decode_strict_custom(j, allow_str_int)
        Custom(tag~, payload~)
      } else {
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "nested JSON object cannot be stored directly in `Any` column",
        )
      }
  }
}

///|
fn decode_strict_col_value(
  ty : @latticelog.ColType,
  j : Json,
  allow_str_int : Bool,
  budget : NodeBudget,
) -> @latticelog.Value raise @latticelog.DatalogError {
  match ty {
    Int => Int(decode_strict_int(j, allow_str_int))
    Float => Float(decode_strict_float(j))
    Bool =>
      match j {
        True => Bool(true)
        False => Bool(false)
        _ =>
          raise @latticelog.DatalogError::type_mismatch(
            "expected Bool JSON value",
          )
      }
    Str =>
      match j {
        String(s) => Str(s)
        _ =>
          raise @latticelog.DatalogError::type_mismatch(
            "expected Str JSON value",
          )
      }
    Set => decode_strict_set(j, allow_str_int, budget)
    Interval => decode_strict_interval(j, allow_str_int)
    Any => decode_strict_any_scalar(j, allow_str_int, budget)
    @latticelog.ColType::.. => decode_strict_any_scalar(j, allow_str_int, budget)
  }
}

///|
fn decode_strict_lattice_value(
  lk : @latticelog.LatticeKind,
  j : Json,
  allow_str_int : Bool,
  budget : NodeBudget,
) -> @latticelog.Value raise @latticelog.DatalogError {
  match lk {
    MinInt | MaxInt => Int(decode_strict_int(j, allow_str_int))
    MinFloat | MaxFloat => Float(decode_strict_float(j))
    BoolOr | BoolAnd =>
      match j {
        True => Bool(true)
        False => Bool(false)
        _ =>
          raise @latticelog.DatalogError::type_mismatch(
            "expected Bool JSON value",
          )
      }
    SetUnion => decode_strict_set(j, allow_str_int, budget)
    Interval => decode_strict_interval(j, allow_str_int)
    Flat(inner) =>
      if is_json_top_sentinel(j) {
        Top
      } else {
        decode_strict_col_value(inner, j, allow_str_int, budget)
      }
    Custom(_) => decode_strict_any_scalar(j, allow_str_int, budget)
    @latticelog.LatticeKind::.. =>
      decode_strict_any_scalar(j, allow_str_int, budget)
  }
}

///|
fn suggest_closest(target : String, candidates : Array[String]) -> String? {
  let mut best : String? = None
  let mut best_dist = 3
  for cand in candidates {
    let m = target.length()
    let n = cand.length()
    let diff = if m > n { m - n } else { n - m }
    if diff >= best_dist {
      continue
    }
    let prev : FixedArray[Int32] = FixedArray::makei(n + 1, j => j)
    let cur : FixedArray[Int32] = FixedArray::make(n + 1, 0)
    for i = 1; i <= m; i = i + 1 {
      cur[0] = i
      for j = 1; j <= n; j = j + 1 {
        let cost = if target.unsafe_get(i - 1) == cand.unsafe_get(j - 1) {
          0
        } else {
          1
        }
        let del = prev[j] + 1
        let ins = cur[j - 1] + 1
        let sub = prev[j - 1] + cost
        let m1 = if del < ins { del } else { ins }
        cur[j] = if m1 < sub { m1 } else { sub }
      }
      for j = 0; j <= n; j = j + 1 {
        prev[j] = cur[j]
      }
    }
    let d = prev[n]
    if d < best_dist {
      best_dist = d
      best = Some(cand)
    } else if d == best_dist {
      match best {
        Some(b) if cand.lexical_compare(b) < 0 => best = Some(cand)
        _ => ()
      }
    }
  }
  best
}

///|
fn check_strict_keys_map(
  obj : Map[String, Json],
  allowed_names : Array[String],
  subject : String,
  lat_val_name? : String,
) -> Unit raise @latticelog.DatalogError {
  let allowed : Map[String, Int32] = Map([])
  for name in allowed_names {
    allowed[name] = 1
  }
  let mut min_bad : String? = None
  obj.each((k, _) => {
    if !allowed.contains(k) {
      match min_bad {
        None => min_bad = Some(k)
        Some(cur) =>
          if k.lexical_compare(cur) < 0 {
            min_bad = Some(k)
          }
      }
    }
  })
  if min_bad is Some(bk) {
    let hint = match lat_val_name {
      Some(vn) if bk == vn =>
        Some(
          "lattice value column `\{vn}` is not a primary key; pass `strictKeys: false` (default) to ignore non-key fields",
        )
      _ =>
        match suggest_closest(bk, allowed_names) {
          Some(sug) => Some("did you mean `\{sug}`?")
          None => None
        }
    }
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "unknown JSON key `\{bk}` for \{subject}",
      hint?,
    )
  }
}

///|
fn schema_all_col_names(sch : @latticelog.RelSchema) -> Array[String] {
  let names : Array[String] = Array(
    capacity=sch.key_cols.length() + (if sch.lattice is Some(_) { 1 } else { 0 }),
  )
  for col in sch.key_cols {
    names.push(col.0)
  }
  if sch.lattice is Some(lat) {
    names.push(lat.0)
  }
  names
}

///|
fn schema_key_col_names(sch : @latticelog.RelSchema) -> Array[String] {
  let names : Array[String] = Array(capacity=sch.key_cols.length())
  for col in sch.key_cols {
    names.push(col.0)
  }
  names
}

///|
/// Validates and normalizes one tuple (`[...]` or `{...}`) into a strict `Json::Object`
/// suitable for atomic `Engine::load_json_rows(..., strict_keys=true)`.
fn normalize_row_for_schema(
  sch : @latticelog.RelSchema,
  item : Json,
  allow_str_int : Bool,
  strict_keys : Bool,
  budget : NodeBudget,
) -> Json raise @latticelog.DatalogError {
  let all_names = schema_all_col_names(sch)
  let total_arity = all_names.length()
  let out : Map[String, Json] = Map([])
  match item {
    Array(arr) => {
      if arr.length() != total_arity {
        raise @latticelog.DatalogError::type_mismatch(
          "arity mismatch for `\{sch.name}`: expected \{total_arity}, got \{arr.length()}",
        )
      }
      for i = 0; i < sch.key_cols.length(); i = i + 1 {
        let (cname, cty) = sch.key_cols[i]
        let cell = arr[i]
        ignore(decode_strict_col_value(cty, cell, allow_str_int, budget))
        out[cname] = cell
      }
      if sch.lattice is Some((lname, lkind)) {
        let cell = arr[sch.key_cols.length()]
        ignore(decode_strict_lattice_value(lkind, cell, allow_str_int, budget))
        out[lname] = cell
      }
      Json::object(out)
    }
    Object(obj) => {
      if strict_keys {
        check_strict_keys_map(obj, all_names, "relation `\{sch.name}`")
      }
      for i = 0; i < sch.key_cols.length(); i = i + 1 {
        let (cname, cty) = sch.key_cols[i]
        match obj.get(cname) {
          Some(cell) => {
            ignore(decode_strict_col_value(cty, cell, allow_str_int, budget))
            out[cname] = cell
          }
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "missing required column `\{cname}` for relation `\{sch.name}`",
            )
        }
      }
      if sch.lattice is Some((lname, lkind)) {
        match obj.get(lname) {
          Some(cell) => {
            ignore(
              decode_strict_lattice_value(lkind, cell, allow_str_int, budget),
            )
            out[lname] = cell
          }
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "missing required lattice column `\{lname}` for relation `\{sch.name}`",
            )
        }
      }
      Json::object(out)
    }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "each tuple for `\{sch.name}` must be a JSON array or object",
      )
  }
}

///|
/// Pure read-only schema-guided full-tuple decoder (no `ValTable` mutation, no `AsString` fallback).
fn decode_full_tuple_values(
  sch : @latticelog.RelSchema,
  item : Json,
  budget : NodeBudget,
) -> Array[@latticelog.Value] raise @latticelog.DatalogError {
  let all_names = schema_all_col_names(sch)
  let total_arity = all_names.length()
  let vals : Array[@latticelog.Value] = Array(capacity=total_arity)
  match item {
    Array(arr) => {
      if arr.length() != total_arity {
        raise @latticelog.DatalogError::type_mismatch(
          "arity mismatch for `\{sch.name}`: expected \{total_arity}, got \{arr.length()}",
        )
      }
      for i = 0; i < sch.key_cols.length(); i = i + 1 {
        vals.push(
          decode_strict_col_value(sch.key_cols[i].1, arr[i], false, budget),
        )
      }
      if sch.lattice is Some((_, lkind)) {
        vals.push(
          decode_strict_lattice_value(
            lkind,
            arr[sch.key_cols.length()],
            false,
            budget,
          ),
        )
      }
      vals
    }
    Object(obj) => {
      check_strict_keys_map(obj, all_names, "relation `\{sch.name}`")
      for i = 0; i < sch.key_cols.length(); i = i + 1 {
        let (cname, cty) = sch.key_cols[i]
        match obj.get(cname) {
          Some(cell) =>
            vals.push(decode_strict_col_value(cty, cell, false, budget))
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "missing required column `\{cname}` for relation `\{sch.name}`",
            )
        }
      }
      if sch.lattice is Some((lname, lkind)) {
        match obj.get(lname) {
          Some(cell) =>
            vals.push(decode_strict_lattice_value(lkind, cell, false, budget))
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "missing required lattice column `\{lname}` for relation `\{sch.name}`",
            )
        }
      }
      vals
    }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "tuple for `\{sch.name}` must be a JSON array or object",
      )
  }
}

///|
/// Pure read-only schema-guided key-tuple decoder (no `ValTable` mutation, no `AsString` fallback).
fn decode_key_tuple_values(
  sch : @latticelog.RelSchema,
  item : Json,
  strict_keys : Bool,
  budget : NodeBudget,
) -> Array[@latticelog.Value] raise @latticelog.DatalogError {
  let key_names = schema_key_col_names(sch)
  let key_arity = key_names.length()
  let vals : Array[@latticelog.Value] = Array(capacity=key_arity)
  match item {
    Array(arr) => {
      if arr.length() != key_arity {
        raise @latticelog.DatalogError::type_mismatch(
          "key arity mismatch for `\{sch.name}`: expected \{key_arity}, got \{arr.length()}",
        )
      }
      for i = 0; i < key_arity; i = i + 1 {
        vals.push(
          decode_strict_col_value(sch.key_cols[i].1, arr[i], false, budget),
        )
      }
      vals
    }
    Object(obj) => {
      if strict_keys {
        let lat_name = match sch.lattice {
          Some((ln, _)) => Some(ln)
          None => None
        }
        check_strict_keys_map(
          obj,
          key_names,
          "key of relation `\{sch.name}`",
          lat_val_name?=lat_name,
        )
      }
      for i = 0; i < key_arity; i = i + 1 {
        let (cname, cty) = sch.key_cols[i]
        match obj.get(cname) {
          Some(cell) =>
            vals.push(decode_strict_col_value(cty, cell, false, budget))
          None =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "missing required key column `\{cname}` for relation `\{sch.name}`",
            )
        }
      }
      vals
    }
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "key for `\{sch.name}` must be a JSON array or object",
      )
  }
}

///|
fn encode_float_json_plain(d : Double) -> Json raise @latticelog.DatalogError {
  let c = canon_float(d)
  if c != c.trunc() {
    return Json::number(c)
  }
  if c == 0.0 {
    return Json::number(0.0, repr="0.0")
  }
  let s = c.to_string()
  if raw_has_frac_or_exp(s) {
    Json::number(c, repr=s)
  } else {
    Json::number(c, repr=s + ".0")
  }
}

///|
fn encode_int_for_col(
  v : Int64,
  enc : ColEncoding,
) -> Json raise @latticelog.DatalogError {
  match enc {
    EncString => Json::string(v.to_string())
    EncNumber =>
      if v < MIN_SAFE_JSON_INT || v > MAX_SAFE_JSON_INT {
        raise @latticelog.DatalogError::make(
          JsonPrecisionError,
          "Int64 value \{v} exceeds IEEE-754 safe JSON number range ±(2^53 - 1)",
          hint="Use `intEncoding: 'bigint'` or `'string'` (or per-column `colEncodings`) for lossless 64-bit integers.",
        )
      } else {
        Json::number(v.to_double())
      }
    EncTagged => {
      let m : Map[String, Json] = Map([])
      m["$i64"] = Json::string(v.to_string())
      Json::object(m)
    }
  }
}

///|
fn encode_float_for_col(
  d : Double,
  enc : ColEncoding,
  tag_int_float : Bool,
) -> Json raise @latticelog.DatalogError {
  let c = canon_float(d)
  match enc {
    EncTagged if tag_int_float && c == c.trunc() => {
      let m : Map[String, Json] = Map([])
      m["$f64"] = Json::number(c)
      Json::object(m)
    }
    _ => encode_float_json_plain(c)
  }
}

///|
priv struct EncodeSetFrame {
  elems : Array[@latticelog.Value]
  mut idx : Int32
  out : Array[Json]
}

///|
/// Iterative bounded Value -> Json encoder supporting `"number"`, `"string"`, and `"tagged"`.
/// - `in_any_or_set == true` tags integer-valued floats as `{"$f64": d}` under `EncTagged`.
/// - Depth strictly bounded to `MAX_VALUE_DEPTH = 64`; cross-row node budget enforced.
fn encode_value_for_col(
  root : @latticelog.Value,
  enc : ColEncoding,
  in_any_or_set : Bool,
  budget : NodeBudget,
) -> Json raise @latticelog.DatalogError {
  let encode_scalar = fn(
    v : @latticelog.Value,
    tag_f : Bool,
  ) -> Json raise @latticelog.DatalogError {
    budget.charge(1, "JSON query encoding")
    match v {
      Int(i) => encode_int_for_col(i, enc)
      Float(d) => encode_float_for_col(d, enc, tag_f)
      Bool(b) => Json::boolean(b)
      Str(s) => safe_json_string(s)
      IntervalEmpty => {
        let m : Map[String, Json] = Map([])
        m["$interval"] = Json::string("empty")
        Json::object(m)
      }
      Interval(lo~, hi~) => {
        let inner : Map[String, Json] = Map([])
        inner["lo"] = match lo {
          Some(a) => encode_int_for_col(a, enc)
          None => Json::null()
        }
        inner["hi"] = match hi {
          Some(b) => encode_int_for_col(b, enc)
          None => Json::null()
        }
        let outer : Map[String, Json] = Map([])
        outer["$interval"] = Json::object(inner)
        Json::object(outer)
      }
      Top => {
        let m : Map[String, Json] = Map([])
        m["$top"] = Json::boolean(true)
        Json::object(m)
      }
      Custom(tag~, payload~) => {
        let m : Map[String, Json] = Map([])
        m["$custom"] = Json::number(tag.to_double())
        m["payload"] = Json::string(bytes_to_lower_hex(payload))
        Json::object(m)
      }
      Set(_) => Json::array([])
    }
  }
  match root {
    Set(root_elems) => {
      budget.charge(1, "JSON query encoding")
      let stack : Array[EncodeSetFrame] = [
        { elems: root_elems, idx: 0, out: Array(capacity=root_elems.length()) },
      ]
      while stack.length() > 0 {
        let top_i = stack.length() - 1
        let frame = stack[top_i]
        if frame.idx < frame.elems.length() {
          let elem = frame.elems[frame.idx]
          frame.idx += 1
          match elem {
            Set(sub) => {
              if stack.length() >= MAX_VALUE_DEPTH {
                raise @latticelog.DatalogError::resource_limit(
                  "nested Set query depth exceeds limit",
                  MAX_VALUE_DEPTH,
                )
              }
              budget.charge(1, "JSON query encoding")
              stack.push({
                elems: sub,
                idx: 0,
                out: Array(capacity=sub.length()),
              })
            }
            other => frame.out.push(encode_scalar(other, true))
          }
        } else {
          let finished = stack.unsafe_pop()
          let arr_j = Json::array(finished.out)
          if stack.length() == 0 {
            return arr_j
          }
          stack[stack.length() - 1].out.push(arr_j)
        }
      }
      Json::array([])
    }
    other => encode_scalar(other, in_any_or_set)
  }
}

///|
fn col_needs_any_float_tag(
  sch : @latticelog.RelSchema,
  col_idx : Int32,
) -> Bool {
  if col_idx < sch.key_cols.length() {
    match sch.key_cols[col_idx].1 {
      Any | Set => true
      _ => false
    }
  } else {
    match sch.lattice {
      Some((_, SetUnion | Custom(_))) => true
      Some((_, Flat(Any | Set))) => true
      _ => false
    }
  }
}
