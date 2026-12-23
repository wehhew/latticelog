///|
/// Exact JSON decoders for `EngineConfig` integers, `ShredSpec`, `ShredRule`,
/// `ShredStep` (5 variants), `ShredExpr` (6 variants incl. `Coalesce`), and
/// `ShredExpr::Const(Value)` (all 9 `Value` variants).
///
/// Strictly depends ONLY on the frozen public `.mbti` of `wehhew/latticelog`.

///|
const MAX_DECODE_DEPTH : Int32 = 64

///|
const INT64_MIN_VAL : Int64 = -922_337_203_685_477_5807L - 1L

///|
const INT64_MIN_DIV_10 : Int64 = -922_337_203_685_477_580L

///|
const SAFE_JSON_F64_MAX : Double = 9007199254740991.0

///|
const SAFE_JSON_F64_MIN : Double = -9007199254740991.0

///|
fn parse_json_preserve(
  raw : String,
  context : String,
) -> Json raise @latticelog.DatalogError {
  @json.parse(raw, preserve_number_repr=true) catch {
    err =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "invalid JSON in \{context}: \{err.to_string()}",
      )
  }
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
fn parse_strict_i64_str(
  s : String,
  context : String,
) -> Int64 raise @latticelog.DatalogError {
  let n = s.length()
  if n == 0 {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "empty integer string in \{context}",
    )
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
      "invalid integer string `\{s}` in \{context}",
    )
  }
  for p = i; p < n; p = p + 1 {
    let ch = s.unsafe_get(p)
    if ch < '0' || ch > '9' {
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "invalid integer string `\{s}` in \{context}",
      )
    }
  }
  let mut acc = 0L
  for p = i; p < n; p = p + 1 {
    let d = (s.unsafe_get(p).to_int() - 48).to_int64()
    if acc < INT64_MIN_DIV_10 || (acc == INT64_MIN_DIV_10 && d > 8L) {
      raise @latticelog.DatalogError::make(
        JsonPrecisionError,
        "integer `\{s}` overflows Int64 range in \{context}",
      )
    }
    acc = acc * 10L - d
  }
  if neg {
    acc
  } else if acc == INT64_MIN_VAL {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "integer `\{s}` overflows Int64::MAX_VALUE in \{context}",
    )
  } else {
    -acc
  }
}

///|
fn parse_rfc8259_i64_repr(
  raw : String,
  context : String,
) -> Int64 raise @latticelog.DatalogError {
  if !raw_has_frac_or_exp(raw) {
    return parse_strict_i64_str(raw, context)
  }
  let n = raw.length()
  let mut i = 0
  let mut neg = false
  if i < n && raw.unsafe_get(i) == '-' {
    neg = true
    i += 1
  }
  let int_start = i
  while i < n && raw.unsafe_get(i) >= '0' && raw.unsafe_get(i) <= '9' {
    i += 1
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
  }
  let mut exp_val = 0L
  let mut exp_clamped = false
  if i < n && (raw.unsafe_get(i) == 'e' || raw.unsafe_get(i) == 'E') {
    i += 1
    let mut exp_neg = false
    if i < n && (raw.unsafe_get(i) == '+' || raw.unsafe_get(i) == '-') {
      exp_neg = raw.unsafe_get(i) == '-'
      i += 1
    }
    let mut mag = 0L
    while i < n && raw.unsafe_get(i) >= '0' && raw.unsafe_get(i) <= '9' {
      let d = (raw.unsafe_get(i).to_int() - 48).to_int64()
      if mag <= 1_000_000L {
        mag = mag * 10L + d
      }
      i += 1
    }
    if mag > 1_000_000L {
      exp_clamped = true
    } else {
      exp_val = if exp_neg { -mag } else { mag }
    }
  }
  let digits : Array[Int64] = []
  let mut started = false
  let mut trailing_zeros = 0L
  let push_range = fn(lo : Int32, hi : Int32) -> Unit raise @latticelog.DatalogError {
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
            "JSON number `\{raw}` overflows Int64 range in \{context}",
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
  if exp_clamped {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{raw}` is not an exact Int64 in \{context}",
    )
  }
  let eff_exp = exp_val - frac_len + trailing_zeros
  if eff_exp < 0L {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{raw}` has fractional digits in \{context}",
    )
  }
  if digits.length().to_int64() + eff_exp > 19L {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{raw}` overflows Int64 range in \{context}",
    )
  }
  let mut acc = 0L
  for d in digits {
    if acc < INT64_MIN_DIV_10 || (acc == INT64_MIN_DIV_10 && d > 8L) {
      raise @latticelog.DatalogError::make(
        JsonPrecisionError,
        "JSON number `\{raw}` overflows Int64 range in \{context}",
      )
    }
    acc = acc * 10L - d
  }
  for _z = 0L; _z < eff_exp; _z = _z + 1L {
    if acc < INT64_MIN_DIV_10 {
      raise @latticelog.DatalogError::make(
        JsonPrecisionError,
        "JSON number `\{raw}` overflows Int64 range in \{context}",
      )
    }
    acc = acc * 10L
  }
  if neg {
    acc
  } else if acc == INT64_MIN_VAL {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{raw}` overflows Int64::MAX_VALUE in \{context}",
    )
  } else {
    -acc
  }
}

///|
fn decode_exact_i64(
  j : Json,
  context : String,
  allow_string~ : Bool = true,
) -> Int64 raise @latticelog.DatalogError {
  match j {
    Number(_, repr=Some(raw)) => parse_rfc8259_i64_repr(raw, context)
    Number(d, repr=None) => {
      if !d.is_finite() {
        raise @latticelog.DatalogError::float_non_finite(
          "non-finite number in \{context}",
        )
      }
      if d < SAFE_JSON_F64_MIN || d > SAFE_JSON_F64_MAX {
        raise @latticelog.DatalogError::make(
          JsonPrecisionError,
          "number \{d} outside safe JSON integer range in \{context}",
        )
      }
      if d != d.trunc() {
        raise @latticelog.DatalogError::make(
          JsonPrecisionError,
          "non-integer number \{d} in \{context}",
        )
      }
      d.to_int64()
    }
    String(s) if allow_string => parse_strict_i64_str(s, context)
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "expected integer value in \{context}",
      )
  }
}

///|
fn decode_exact_i32(
  j : Json,
  context : String,
  non_negative~ : Bool = false,
) -> Int32 raise @latticelog.DatalogError {
  let v = decode_exact_i64(j, context, allow_string=false)
  if non_negative && v < 0L {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "expected non-negative Int32 in \{context}, got \{v}",
    )
  }
  if v < -2147483648L || v > 2147483647L {
    raise @latticelog.DatalogError::make(
      JsonPrecisionError,
      "integer \{v} out of Int32 range in \{context}",
    )
  }
  v.to_int()
}

///|
fn hex_nibble_val(u : UInt16) -> Int32? {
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
fn decode_hex_bytes(s : String) -> Bytes raise @latticelog.DatalogError {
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
      (
        hex_nibble_val(s.unsafe_get(i * 2)),
        hex_nibble_val(s.unsafe_get(i * 2 + 1)),
      ) {
      (Some(hi), Some(lo)) => arr.unsafe_set(i, ((hi << 4) | lo).to_byte())
      _ =>
        raise @latticelog.DatalogError::make(
          InvalidJson,
          "invalid hex character in `$custom` payload",
        )
    }
  }
  Bytes::from_array(arr)
}

///|
fn decode_const_value(
  j : Json,
  depth : Int32,
) -> @latticelog.Value raise @latticelog.DatalogError {
  if depth > MAX_DECODE_DEPTH {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "ShredExpr::Const nesting exceeds max depth (\{MAX_DECODE_DEPTH})",
    )
  }
  match j {
    True => Bool(true)
    False => Bool(false)
    String(s) => Str(s)
    Number(d, repr=Some(raw)) =>
      if raw_has_frac_or_exp(raw) {
        if !d.is_finite() {
          raise @latticelog.DatalogError::float_non_finite(
            "non-finite float constant in ShredExpr::Const",
          )
        }
        Float(if d == 0.0 { 0.0 } else { d })
      } else {
        Int(parse_strict_i64_str(raw, "ShredExpr::Const"))
      }
    Number(d, repr=None) => {
      if !d.is_finite() {
        raise @latticelog.DatalogError::float_non_finite(
          "non-finite float constant in ShredExpr::Const",
        )
      }
      let c = if d == 0.0 { 0.0 } else { d }
      if c == c.trunc() && c >= SAFE_JSON_F64_MIN && c <= SAFE_JSON_F64_MAX {
        Int(c.to_int64())
      } else {
        Float(c)
      }
    }
    Array(elems) => {
      let out : Array[@latticelog.Value] = Array(capacity=elems.length())
      for e in elems {
        out.push(decode_const_value(e, depth + 1))
      }
      Set(out)
    }
    Object(m) => {
      if m.length() == 1 {
        match m.get("$int") {
          Some(v) => return Int(decode_exact_i64(v, "ShredExpr::Const($int)"))
          None => ()
        }
        match m.get("$float") {
          Some(Number(d, ..)) => {
            if !d.is_finite() {
              raise @latticelog.DatalogError::float_non_finite(
                "non-finite `$float` in ShredExpr::Const",
              )
            }
            return Float(if d == 0.0 { 0.0 } else { d })
          }
          Some(_) =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "`$float` expects a finite JSON number",
            )
          None => ()
        }
        match m.get("$set") {
          Some(Array(elems)) => {
            let out : Array[@latticelog.Value] = Array(capacity=elems.length())
            for e in elems {
              out.push(decode_const_value(e, depth + 1))
            }
            return Set(out)
          }
          Some(_) =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "`$set` expects a JSON array",
            )
          None => ()
        }
        match m.get("$top") {
          Some(True) => return Top
          Some(_) =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "`$top` sentinel requires `{\"$top\": true}`",
            )
          None => ()
        }
        match m.get("$interval") {
          Some(String(s)) if s == "empty" => return IntervalEmpty
          Some(Object(iv)) if iv.length() == 2 =>
            match (iv.get("lo"), iv.get("hi")) {
              (Some(lo_j), Some(hi_j)) => {
                let lo : Int64? = match lo_j {
                  Null => None
                  other => Some(decode_exact_i64(other, "$interval.lo"))
                }
                let hi : Int64? = match hi_j {
                  Null => None
                  other => Some(decode_exact_i64(other, "$interval.hi"))
                }
                match (lo, hi) {
                  (Some(a), Some(b)) if a > b => return IntervalEmpty
                  _ => return Interval(lo~, hi~)
                }
              }
              _ =>
                raise @latticelog.DatalogError::make(
                  InvalidJson,
                  "`$interval` object requires exact `lo` and `hi` keys",
                )
            }
          Some(_) =>
            raise @latticelog.DatalogError::make(
              InvalidJson,
              "invalid `$interval` sentinel in ShredExpr::Const",
            )
          None => ()
        }
      }
      if m.length() == 2 {
        match (m.get("$custom"), m.get("payload")) {
          (Some(tag_j), Some(String(hex))) => {
            let tag = decode_exact_i32(tag_j, "$custom")
            let payload = decode_hex_bytes(hex)
            return Custom(tag~, payload~)
          }
          _ => ()
        }
      }
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "unsupported JSON object in ShredExpr::Const (expected primitive, array, or $int/$float/$set/$interval/$top/$custom sentinel)",
      )
    }
    Null =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "`null` is not a valid ShredExpr::Const value",
      )
  }
}

///|
fn decode_shred_step(j : Json) -> @latticelog.ShredStep raise @latticelog.DatalogError {
  let m = match j {
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "ShredStep must be a JSON object with `op`",
      )
  }
  let op = match m.get("op") {
    Some(String(s)) => s
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "ShredStep requires string field `op`",
      )
  }
  match op {
    "field" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredStep `field` requires exact keys `op` and `name`",
        )
      }
      match m.get("name") {
        Some(String(name)) => Field(name)
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredStep `field` requires string `name`",
          )
      }
    }
    "index" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredStep `index` requires exact keys `op` and `index`",
        )
      }
      match m.get("index") {
        Some(idx_j) => Index(decode_exact_i32(idx_j, "ShredStep.index", non_negative=true))
        None =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredStep `index` requires non-negative integer `index`",
          )
      }
    }
    "eachElem" => {
      if m.length() != 1 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredStep `eachElem` does not accept extra fields",
        )
      }
      EachElem
    }
    "eachElemIndexed" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredStep `eachElemIndexed` requires exact keys `op` and `bind`",
        )
      }
      match m.get("bind") {
        Some(String(b)) => EachElemIndexed(b)
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredStep `eachElemIndexed` requires string `bind`",
          )
      }
    }
    "eachEntry" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredStep `eachEntry` requires exact keys `op` and `bind`",
        )
      }
      match m.get("bind") {
        Some(String(b)) => EachEntry(b)
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredStep `eachEntry` requires string `bind`",
          )
      }
    }
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "unknown ShredStep op `\{op}` (expected field, index, eachElem, eachElemIndexed, or eachEntry)",
      )
  }
}

///|
fn decode_shred_expr(
  j : Json,
  depth : Int32,
) -> @latticelog.ShredExpr raise @latticelog.DatalogError {
  if depth > MAX_DECODE_DEPTH {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "ShredExpr nesting exceeds max depth (\{MAX_DECODE_DEPTH})",
    )
  }
  let m = match j {
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "ShredExpr must be a JSON object with `op`",
      )
  }
  let op = match m.get("op") {
    Some(String(s)) => s
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "ShredExpr requires string field `op`",
      )
  }
  match op {
    "self" => {
      if m.length() != 1 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredExpr `self` does not accept extra fields",
        )
      }
      SelfVal
    }
    "field" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredExpr `field` requires exact keys `op` and `name`",
        )
      }
      match m.get("name") {
        Some(String(name)) => Field(name)
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredExpr `field` requires string `name`",
          )
      }
    }
    "path" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredExpr `path` requires exact keys `op` and `fields`",
        )
      }
      match m.get("fields") {
        Some(Array(xs)) => {
          let fields : Array[String] = Array(capacity=xs.length())
          for x in xs {
            match x {
              String(s) => fields.push(s)
              _ =>
                raise @latticelog.DatalogError::make(
                  DecodeError,
                  "ShredExpr `path.fields` entries must be strings",
                )
            }
          }
          Path(fields)
        }
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredExpr `path` requires string array `fields`",
          )
      }
    }
    "ctx" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredExpr `ctx` requires exact keys `op` and `name`",
        )
      }
      match m.get("name") {
        Some(String(name)) => Ctx(name)
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredExpr `ctx` requires string `name`",
          )
      }
    }
    "const" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredExpr `const` requires exact keys `op` and `value`",
        )
      }
      match m.get("value") {
        Some(v) => Const(decode_const_value(v, 0))
        None =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredExpr `const` requires field `value`",
          )
      }
    }
    "coalesce" => {
      if m.length() != 2 {
        raise @latticelog.DatalogError::make(
          DecodeError,
          "ShredExpr `coalesce` requires exact keys `op` and `exprs`",
        )
      }
      match m.get("exprs") {
        Some(Array(xs)) => {
          let exprs : Array[@latticelog.ShredExpr] = Array(capacity=xs.length())
          for x in xs {
            exprs.push(decode_shred_expr(x, depth + 1))
          }
          Coalesce(exprs)
        }
        _ =>
          raise @latticelog.DatalogError::make(
            DecodeError,
            "ShredExpr `coalesce` requires array `exprs`",
          )
      }
    }
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "unknown ShredExpr op `\{op}` (expected self, field, path, ctx, const, or coalesce)",
      )
  }
}

///|
fn decode_shred_rule(
  j : Json,
  depth : Int32,
) -> @latticelog.ShredRule raise @latticelog.DatalogError {
  if depth > MAX_DECODE_DEPTH {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "ShredRule nesting exceeds max depth (\{MAX_DECODE_DEPTH})",
    )
  }
  let m = match j {
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "ShredRule must be a JSON object",
      )
  }
  let path : Array[@latticelog.ShredStep] = []
  let mut rel : String? = None
  let cols : Array[@latticelog.ShredExpr] = []
  let bind : Array[(String, @latticelog.ShredExpr)] = []
  let children : Array[@latticelog.ShredRule] = []
  let mut optional = false

  for entry in m {
    let (k, v) = entry
    match k {
      "path" =>
        match v {
          Array(xs) =>
            for x in xs {
              path.push(decode_shred_step(x))
            }
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredRule.path must be an array",
            )
        }
      "rel" =>
        match v {
          String(s) => rel = Some(s)
          Null => rel = None
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredRule.rel must be a string",
            )
        }
      "cols" =>
        match v {
          Array(xs) =>
            for x in xs {
              cols.push(decode_shred_expr(x, 0))
            }
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredRule.cols must be an array",
            )
        }
      "bind" =>
        match v {
          Array(pairs) =>
            for pair in pairs {
              match pair {
                Array([String(name), expr_j]) =>
                  bind.push((name, decode_shred_expr(expr_j, 0)))
                _ =>
                  raise @latticelog.DatalogError::make(
                    DecodeError,
                    "ShredRule.bind array entries must be [name, ShredExpr] pairs",
                  )
              }
            }
          Object(bm) =>
            for bentry in bm {
              let (bname, bexpr) = bentry
              bind.push((bname, decode_shred_expr(bexpr, 0)))
            }
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredRule.bind must be an array of [name, expr] pairs or an object map",
            )
        }
      "children" =>
        match v {
          Array(xs) =>
            for x in xs {
              children.push(decode_shred_rule(x, depth + 1))
            }
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredRule.children must be an array",
            )
        }
      "optional" =>
        match v {
          True => optional = true
          False => optional = false
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredRule.optional must be a boolean",
            )
        }
      _ =>
        raise @latticelog.DatalogError::make(
          DecodeError,
          "unknown ShredRule field `\{k}`",
        )
    }
  }

  @latticelog.ShredRule::new(
    path~,
    rel?,
    cols~,
    bind~,
    children~,
    optional~,
  )
}

///|
fn decode_shred_spec_json(
  spec_json : String,
) -> @latticelog.ShredSpec raise @latticelog.DatalogError {
  let root = parse_json_preserve(spec_json, "ShredSpec")
  let m = match root {
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "ShredSpec must be a JSON object with `rules`",
      )
  }
  let rules : Array[@latticelog.ShredRule] = []
  let mut has_rules = false
  let mut max_depth : Int32 = 256
  for entry in m {
    let (k, v) = entry
    match k {
      "rules" =>
        match v {
          Array(xs) => {
            has_rules = true
            for x in xs {
              rules.push(decode_shred_rule(x, 0))
            }
          }
          _ =>
            raise @latticelog.DatalogError::make(
              DecodeError,
              "ShredSpec.rules must be an array",
            )
        }
      "maxDepth" =>
        max_depth = decode_exact_i32(v, "ShredSpec.maxDepth", non_negative=false)
      _ =>
        raise @latticelog.DatalogError::make(
          DecodeError,
          "unknown ShredSpec field `\{k}`",
        )
    }
  }
  if !has_rules {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "ShredSpec requires array field `rules`",
    )
  }
  @latticelog.ShredSpec::new(rules, max_depth~)
}
