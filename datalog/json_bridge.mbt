///|
/// Stage 5 JSON Fact Bridge:
/// - Exact RFC 8259 `Int64` decoding via `@json.parse(..., preserve_number_repr=true)`
/// - Unified canonical JSON codec for all 9 `Value` variants (shared with `explain()`)
/// - Structured row APIs (`load_json_rows`, `load_json_str_rows`, `query_json`, `query_typed`)
/// - Schema-guided selective shredding (`ShredSpec` / `ShredRule`, iterative stack)
/// - Lossless 4-table document graph ingestion (`load_json_doc` / `load_json_str_doc`)

///|
/// Integer encoding strategy used by `Engine::query_json` and `Engine::query_typed`.
///
/// - `AsString` (default): encodes `Int64` as decimal JSON strings (lossless, aligns with RC1 `Int64::from_json`).
/// - `AsNumber`: encodes `Int64` as JSON numbers within `±(2^53 - 1)` and fails loudly with `JsonPrecisionError` outside safe range.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) enum JsonIntEncoding {
  /// Encode integers as decimal JSON strings (`"9007199254740993"`).
  AsString
  /// Encode integers as JSON numbers (strictly checked within `[-9007199254740991, 9007199254740991]`).
  AsNumber
}

///|
/// One navigation step in a `ShredRule` path over nested JSON values.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) enum ShredStep {
  /// Descend into object field by exact key (safe for keys containing `.`, `/`, `@`, `:`).
  Field(String)
  /// Descend into array element at non-negative 0-based index.
  Index(Int32)
  /// Fan out over every element of a JSON array.
  EachElem
  /// Fan out over every element of a JSON array while binding its 0-based `Int64` index to the named context variable.
  EachElemIndexed(String)
  /// Fan out over every `(key, val)` entry of a JSON object while binding `key` (`Str`) to the named context variable.
  EachEntry(String)
}

///|
/// Column or context binding expression evaluated at the current JSON node during `ShredSpec` traversal.
#derive(Eq, @debug.Debug)
pub(all) enum ShredExpr {
  /// The current JSON node itself.
  SelfVal
  /// Immediate field of the current JSON object.
  Field(String)
  /// Nested object-only field chain from the current JSON object (no array fan-out).
  Path(Array[String])
  /// Lexically inherited context binding (`bind`, `EachElemIndexed`, or `EachEntry`).
  Ctx(String)
  /// Constant `Value`.
  Const(Value)
}

///|
/// Immutable schema-guided shredding rule projecting nested JSON nodes into a Datalog relation
/// and/or binding parent context variables for child rules.
pub struct ShredRule {
  priv path : Array[ShredStep]
  priv rel : String?
  priv cols : Array[ShredExpr]
  priv bind : Array[(String, ShredExpr)]
  priv children : Array[ShredRule]
  priv optional : Bool
}

///|
/// Constructs an immutable `ShredRule`.
///
/// - `path`: navigation steps from the parent JSON node to matched target node(s).
/// - `rel` / `cols`: optional target relation and column projection expressions.
/// - `bind`: lexical `(name, expr)` bindings inherited by `cols` and `children`.
/// - `children`: nested child rules evaluated at each matched node.
/// - `optional`: when `true`, absent fields, out-of-bounds indices, or `null` skip this rule silently
///   (real type/precision mismatches still raise errors).
pub fn ShredRule::new(
  path~ : ArrayView[ShredStep] = [],
  rel? : String,
  cols~ : ArrayView[ShredExpr] = [],
  bind~ : ArrayView[(String, ShredExpr)] = [],
  children~ : ArrayView[ShredRule] = [],
  optional~ : Bool = false,
) -> ShredRule {
  let p = Array::makei(path.length(), i => path[i])
  let c = Array::makei(cols.length(), i => cols[i])
  let b = Array::makei(bind.length(), i => bind[i])
  let ch = Array::makei(children.length(), i => children[i])
  { path: p, rel, cols: c, bind: b, children: ch, optional, }
}

///|
/// Immutable top-level selective shredding specification passed to `Engine::load_json_shred`.
pub struct ShredSpec {
  priv rules : Array[ShredRule]
  priv max_depth : Int32
}

///|
/// Constructs a `ShredSpec` with top-level rules and an explicit iterative depth cap (`max_depth > 0`).
pub fn ShredSpec::new(
  rules : ArrayView[ShredRule],
  max_depth~ : Int32 = 256,
) -> ShredSpec {
  { rules: Array::makei(rules.length(), i => rules[i]), max_depth, }
}

///|
const MAX_SAFE_JSON_INT : Int64 = 9_007_199_254_740_991L // 2^53 - 1

///|
const MIN_SAFE_JSON_INT : Int64 = -9_007_199_254_740_991L // -(2^53 - 1)

///|
const MAX_SAFE_JSON_F64 : Double = 9007199254740991.0

///|
const MIN_SAFE_JSON_F64 : Double = -9007199254740991.0

///|
const MAX_SET_JSON_DEPTH : Int32 = 64

///|
const JSON_EXCERPT_LIMIT : Int32 = 160

///|
fn truncate_str(s : String, max_units : Int32) -> String {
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
fn json_pos_to_span_and_excerpt(
  input : String,
  pos : @json.Position,
) -> (Span, String) {
  let n = input.length()
  let mut line_no = 1
  let mut line_start = 0
  let mut i = 0
  while i < n && line_no < pos.line {
    if input.unsafe_get(i) == '\n' {
      line_no += 1
      line_start = i + 1
    }
    i += 1
  }
  let mut line_end = line_start
  while line_end < n &&
        input.unsafe_get(line_end) != '\n' &&
        input.unsafe_get(line_end) != '\r' {
    line_end += 1
  }
  let raw_off = line_start + pos.column
  let clamped_off = if raw_off > line_end {
    line_end
  } else if raw_off < line_start {
    line_start
  } else {
    raw_off
  }
  // Convert 0-based UTF-16 column to 1-based Unicode codepoint column
  let mut cp_col = 1
  let mut k = line_start
  while k < clamped_off {
    k += utf16_step(input, k, clamped_off)
    cp_col += 1
  }
  let line_len = line_end - line_start
  if n <= 4096 && line_len <= 200 {
    return (
      { offset: clamped_off, length: 1, line: pos.line, column: cp_col, },
      input,
    )
  }
  // Surrogate-safe bounded excerpt around `clamped_off`
  let half = JSON_EXCERPT_LIMIT / 2
  let mut win_start = clamped_off - half
  if win_start < line_start {
    win_start = line_start
  }
  if win_start > line_start && win_start < n {
    let u = input.unsafe_get(win_start)
    if u >= 0xDC00 && u <= 0xDFFF {
      win_start += 1
    }
  }
  let mut win_end = win_start + JSON_EXCERPT_LIMIT
  if win_end > line_end {
    win_end = line_end
  }
  if win_end > win_start && win_end < n {
    let prev = input.unsafe_get(win_end - 1)
    if prev >= 0xD800 && prev <= 0xDBFF {
      win_end -= 1
    }
  }
  let buf = StringBuilder()
  if win_start > line_start {
    buf.write_string("...")
  }
  buf.write_string(input.clamped_view(start=win_start, end=win_end).to_owned())
  if win_end < line_end {
    buf.write_string("...")
  }
  (
    { offset: clamped_off, length: 1, line: pos.line, column: cp_col, },
    buf.to_string(),
  )
}

///|

///|
fn parse_uint_from(s : String, start : Int32) -> (Int32, Int32)? {
  let n = s.length()
  let mut i = start
  if i >= n {
    return None
  }
  let mut acc = 0
  let mut digits = 0
  while i < n {
    let c = s.unsafe_get(i)
    if c >= '0' && c <= '9' {
      let d = c.to_int() - '0'.to_int()
      if acc < 214748364 || (acc == 214748364 && d <= 7) {
        acc = acc * 10 + d
      }
      digits += 1
      i += 1
    } else {
      break
    }
  }
  if digits == 0 {
    None
  } else {
    Some((acc, i))
  }
}

///|
/// Extracts `at line L, column C` from `@json.ParseError::to_string()` without
/// matching on `ParseError` constructors (forward-compatible with abstract `ParseError`).
fn extract_json_err_pos(msg : String) -> (Int32, Int32)? {
  let marker = " at line "
  let mlen = marker.length()
  let n = msg.length()
  let mut start = n - mlen
  while start >= 0 {
    let mut ok = true
    for j = 0; j < mlen; j = j + 1 {
      if msg.unsafe_get(start + j) != marker.unsafe_get(j) {
        ok = false
        break
      }
    }
    if ok {
      match parse_uint_from(msg, start + mlen) {
        Some((line, after_line)) => {
          let col_marker = ", column "
          let clen = col_marker.length()
          if after_line + clen <= n {
            let mut cok = true
            for j = 0; j < clen; j = j + 1 {
              if msg.unsafe_get(after_line + j) != col_marker.unsafe_get(j) {
                cok = false
                break
              }
            }
            if cok {
              match parse_uint_from(msg, after_line + clen) {
                Some((col, _)) => return Some((line, col))
                None => ()
              }
            }
          }
        }
        None => ()
      }
      break
    }
    start -= 1
  }
  None
}

///|
fn parse_json_strict(input : StringView) -> Json raise DatalogError {
  @json.parse(input, preserve_number_repr=true) catch {
    err => {
      let owned = input.to_owned()
      let raw_msg = err.to_string()
      let msg = truncate_str(raw_msg, 160)
      match extract_json_err_pos(raw_msg) {
        Some((line, column)) => {
          let (sp, src) = json_pos_to_span_and_excerpt(owned, { line, column, })
          raise DatalogError::make(InvalidJson, msg, span=sp, source=src)
        }
        None => {
          let tail_start = if owned.length() > JSON_EXCERPT_LIMIT {
            owned.length() - JSON_EXCERPT_LIMIT
          } else {
            0
          }
          let excerpt = owned
            .clamped_view(start=tail_start, end=owned.length())
            .to_owned()
          raise DatalogError::make(InvalidJson, msg, source=excerpt)
        }
      }
    }
  }
}

///|
/// Exact RFC 8259 decimal-with-exponent integer parser into `Int64`.
///
/// - Strictly validates `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?` (`InvalidJson` otherwise).
/// - Short-circuits all-zero mantissa (`0e9999999999` -> `0L`) with zero giant loops.
/// - Strips leading/trailing zeros BEFORE checking exponent (`1000000000000000000000e-18` -> `1000L`).
/// - Uses negative accumulation so `INT64_MIN` (`-9223372036854775808`) parses without overflow UB.
fn parse_rfc8259_exact_i64(raw : String) -> Int64 raise DatalogError {
  let n = raw.length()
  if n == 0 {
    raise DatalogError::make(InvalidJson, "empty JSON number representation")
  }
  let mut i = 0
  let mut neg = false
  if raw.unsafe_get(i) == '-' {
    neg = true
    i += 1
  }
  if i >= n {
    raise DatalogError::make(
      InvalidJson,
      "malformed JSON number `\{truncate_str(raw, 64)}`",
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
    raise DatalogError::make(
      InvalidJson,
      "malformed JSON number `\{truncate_str(raw, 64)}`",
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
      raise DatalogError::make(
        InvalidJson,
        "malformed JSON number `\{truncate_str(raw, 64)}`",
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
      raise DatalogError::make(
        InvalidJson,
        "malformed JSON number `\{truncate_str(raw, 64)}`",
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
    raise DatalogError::make(
      InvalidJson,
      "malformed JSON number `\{truncate_str(raw, 64)}`",
    )
  }

  // Extract significant digits (stripping leading and trailing zeros; cap at 19 digits)
  let digits : Array[Int64] = []
  let mut started = false
  let mut trailing_zeros = 0L
  let push_range = fn(lo : Int32, hi : Int32) -> Unit raise DatalogError {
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
          raise DatalogError::make(
            JsonPrecisionError,
            "JSON number `\{truncate_str(raw, 64)}` overflows Int64 range",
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
  // All-zero mantissa (`0`, `-0`, `0.0`, `0e9999999999`) -> 0L!
  if digits.length() == 0 {
    return 0L
  }
  if exp_clamped_neg || exp_clamped_pos {
    raise DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_str(raw, 64)}` is not an exact Int64",
    )
  }
  let eff_exp = exp_val - frac_len + trailing_zeros
  if eff_exp < 0L {
    raise DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_str(raw, 64)}` has fractional digits and cannot decode losslessly to Int64",
    )
  }
  let total_digits = digits.length().to_int64() + eff_exp
  if total_digits > 19L {
    raise DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_str(raw, 64)}` overflows Int64 range",
    )
  }
  // Negative magnitude accumulation (`acc <= 0`, exact down to INT64_MIN)
  let min_div_10 = -922_337_203_685_477_580L
  let mut acc = 0L
  for d in digits {
    if acc < min_div_10 || (acc == min_div_10 && d > 8L) {
      raise DatalogError::make(
        JsonPrecisionError,
        "JSON number `\{truncate_str(raw, 64)}` overflows Int64 range",
      )
    }
    acc = acc * 10L - d
  }
  for _z = 0L; _z < eff_exp; _z = _z + 1L {
    if acc < min_div_10 {
      raise DatalogError::make(
        JsonPrecisionError,
        "JSON number `\{truncate_str(raw, 64)}` overflows Int64 range",
      )
    }
    acc = acc * 10L
  }
  if neg {
    acc
  } else if acc == @int64.MIN_VALUE {
    raise DatalogError::make(
      JsonPrecisionError,
      "JSON number `\{truncate_str(raw, 64)}` overflows Int64::MAX_VALUE",
    )
  } else {
    -acc
  }
}

///|
/// Strict base-10 signed integer string parser (`^-?[0-9]+$`) for `AsString` round-trip.
fn parse_strict_decimal_i64_str(s : String) -> Int64 raise DatalogError {
  let n = s.length()
  if n == 0 {
    raise DatalogError::make(InvalidJson, "empty integer string")
  }
  let mut i = 0
  let mut neg = false
  if s.unsafe_get(0) == '-' {
    neg = true
    i = 1
  }
  if i >= n {
    raise DatalogError::make(
      InvalidJson,
      "invalid integer string `\{truncate_str(s, 64)}`",
    )
  }
  for p = i; p < n; p = p + 1 {
    let ch = s.unsafe_get(p)
    if ch < '0' || ch > '9' {
      raise DatalogError::make(
        InvalidJson,
        "invalid integer string `\{truncate_str(s, 64)}`",
      )
    }
  }
  let min_div_10 = -922_337_203_685_477_580L
  let mut acc = 0L
  for p = i; p < n; p = p + 1 {
    let d = (s.unsafe_get(p).to_int() - 48).to_int64()
    if acc < min_div_10 || (acc == min_div_10 && d > 8L) {
      raise DatalogError::make(
        JsonPrecisionError,
        "integer string `\{truncate_str(s, 64)}` overflows Int64 range",
      )
    }
    acc = acc * 10L - d
  }
  if neg {
    acc
  } else if acc == @int64.MIN_VALUE {
    raise DatalogError::make(
      JsonPrecisionError,
      "integer string `\{truncate_str(s, 64)}` overflows Int64::MAX_VALUE",
    )
  } else {
    -acc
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
fn parse_hex_bytes(s : String) -> Bytes raise DatalogError {
  let n = s.length()
  if (n & 1) != 0 {
    raise DatalogError::make(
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
        raise DatalogError::make(
          InvalidJson,
          "invalid hex character in custom payload",
        )
    }
  }
  Bytes::from_array(arr)
}

///|
fn encode_int_json(v : Int64, enc : JsonIntEncoding) -> Json raise DatalogError {
  match enc {
    AsString => Json::string(v.to_string())
    AsNumber =>
      if v < MIN_SAFE_JSON_INT || v > MAX_SAFE_JSON_INT {
        raise DatalogError::make(
          JsonPrecisionError,
          "Int64 value \{v} exceeds IEEE-754 safe JSON number range ±(2^53 - 1)",
          hint="Use `JsonIntEncoding::AsString` (default) or `RowView` / `query_typed_rows` for lossless 64-bit integers.",
        )
      } else {
        Json::number(v.to_double())
      }
  }
}

///|
/// Canonical JSON encoder shared by `query_json`, `query_typed`, and `explain()`.
/// Propagates `enc` recursively into `Set` elements and `Interval` bounds.
fn encode_value_json(
  v : Value,
  enc : JsonIntEncoding,
) -> Json raise DatalogError {
  match v {
    Int(i) => encode_int_json(i, enc)
    Float(d) => Json::number(canon_float(d))
    Bool(b) => Json::boolean(b)
    Str(s) => Json::string(s)
    Set(xs) => {
      let arr : Array[Json] = Array(capacity=xs.length())
      for x in xs {
        arr.push(encode_value_json(x, enc))
      }
      Json::array(arr)
    }
    IntervalEmpty => {
      let m : Map[String, Json] = Map([])
      m["$interval"] = Json::string("empty")
      Json::object(m)
    }
    Interval(lo~, hi~) => {
      let inner : Map[String, Json] = Map([])
      inner["lo"] = match lo {
        Some(a) => encode_int_json(a, enc)
        None => Json::null()
      }
      inner["hi"] = match hi {
        Some(b) => encode_int_json(b, enc)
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
  }
}

///|
fn decode_json_int(j : Json) -> Int64 raise DatalogError {
  match j {
    Number(_, repr=Some(raw)) => parse_rfc8259_exact_i64(raw)
    Number(d, repr=None) => {
      if !d.is_finite() {
        raise DatalogError::float_non_finite("non-finite JSON number for Int")
      }
      if d < MIN_SAFE_JSON_F64 || d > MAX_SAFE_JSON_F64 {
        raise DatalogError::make(
          JsonPrecisionError,
          "pre-parsed JSON number \{d} outside safe integer range ±(2^53 - 1)",
          hint="Use `load_json_str_rows` / `@json.parse(..., preserve_number_repr=true)`, or encode Int64 as a JSON string.",
        )
      }
      if d != d.trunc() {
        raise DatalogError::make(
          JsonPrecisionError,
          "non-integer JSON number \{d} for Int column",
        )
      }
      d.to_int64()
    }
    String(s) => parse_strict_decimal_i64_str(s)
    _ => raise DatalogError::make(InvalidJson, "expected Int JSON value")
  }
}

///|
fn decode_json_float(j : Json) -> Double raise DatalogError {
  match j {
    Number(d, ..) => canon_float(d)
    String(s) if s == "NaN" || s == "Infinity" || s == "-Infinity" =>
      raise DatalogError::float_non_finite(
        "non-finite float string `\{s}` rejected",
      )
    _ =>
      raise DatalogError::make(InvalidJson, "expected finite Float JSON value")
  }
}

///|
fn decode_json_interval(j : Json, vt : ValTable) -> ValId raise DatalogError {
  match j {
    Object(m) if m.length() == 1 =>
      match m.get("$interval") {
        Some(String(s)) if s == "empty" => val_interval_empty
        Some(Object(inner)) if inner.length() == 2 =>
          match (inner.get("lo"), inner.get("hi")) {
            (Some(lo_j), Some(hi_j)) => {
              let lo : Int64? = match lo_j {
                Null => None
                other => Some(decode_json_int(other))
              }
              let hi : Int64? = match hi_j {
                Null => None
                other => Some(decode_json_int(other))
              }
              vt.intern_interval(lo, hi)
            }
            _ =>
              raise DatalogError::make(
                InvalidJson,
                "interval object requires exact `lo` and `hi` keys",
              )
          }
        _ =>
          raise DatalogError::make(
            InvalidJson,
            "invalid `$interval` JSON encoding",
          )
      }
    _ =>
      raise DatalogError::make(
        InvalidJson,
        "expected `$interval` sentinel object",
      )
  }
}

///|
fn decode_json_custom(j : Json, vt : ValTable) -> ValId raise DatalogError {
  match j {
    Object(m) if m.length() == 2 =>
      match (m.get("$custom"), m.get("payload")) {
        (Some(tag_j), Some(String(hex))) => {
          let tag64 = decode_json_int(tag_j)
          if tag64 < -2147483648L || tag64 > 2147483647L {
            raise DatalogError::make(
              JsonPrecisionError,
              "custom tag \{tag64} out of Int32 range",
            )
          }
          let payload = parse_hex_bytes(hex)
          vt.intern_custom(tag64.to_int(), payload)
        }
        _ =>
          raise DatalogError::make(
            InvalidJson,
            "expected `{\"$custom\": Int32, \"payload\": \"<hex>\"}`",
          )
      }
    _ =>
      raise DatalogError::make(
        InvalidJson,
        "expected `$custom` sentinel object",
      )
  }
}

///|
fn is_json_top_sentinel(j : Json) -> Bool {
  match j {
    Object(m) if m.length() == 1 => m.get("$top") is Some(True)
    _ => false
  }
}

///|
/// Iterative decoder for `Set` (nested JSON arrays up to `MAX_SET_JSON_DEPTH = 64`).
fn decode_json_set_iter(root : Json, vt : ValTable) -> ValId raise DatalogError {
  guard root is Array(root_elems) else {
    raise DatalogError::make(InvalidJson, "expected JSON array for Set column")
  }
  let frames : Array[(Array[Json], Int32, Array[ValId])] = [
    (root_elems, 0, Array(capacity=root_elems.length())),
  ]
  while true {
    let top_idx = frames.length() - 1
    let (src, pos, acc) = frames[top_idx]
    if pos < src.length() {
      let elem = src[pos]
      frames[top_idx] = (src, pos + 1, acc)
      match elem {
        Array(sub) => {
          if frames.length() >= MAX_SET_JSON_DEPTH {
            raise DatalogError::make(
              InvalidJson,
              "nested Set depth exceeds limit \{MAX_SET_JSON_DEPTH}",
            )
          }
          frames.push((sub, 0, Array(capacity=sub.length())))
        }
        other => acc.push(decode_json_any_scalar(other, vt))
      }
    } else {
      let sid = vt.intern_set(acc)
      ignore(frames.pop())
      if frames.length() == 0 {
        return sid
      }
      frames[frames.length() - 1].2.push(sid)
    }
  }
  val_empty_set
}

///|
fn decode_json_any_scalar(j : Json, vt : ValTable) -> ValId raise DatalogError {
  match j {
    Null =>
      raise DatalogError::make(
        InvalidJson,
        "JSON `null` is not allowed in relational columns",
        hint="Use `load_json_doc(...)` for lossless null/container graphs or `ShredRule(optional=true)` to skip null fields.",
      )
    True => val_true
    False => val_false
    String(s) => vt.intern_str(s)
    Number(d, repr=Some(raw)) =>
      if raw_has_frac_or_exp(raw) {
        vt.intern_float(canon_float(d))
      } else {
        vt.intern_int(parse_rfc8259_exact_i64(raw))
      }
    Number(d, repr=None) => {
      let cf = canon_float(d)
      if cf >= MIN_SAFE_JSON_F64 && cf <= MAX_SAFE_JSON_F64 && cf == cf.trunc() {
        vt.intern_int(cf.to_int64())
      } else {
        vt.intern_float(cf)
      }
    }
    Array(_) => decode_json_set_iter(j, vt)
    Object(m) =>
      if m.length() == 1 && m.get("$top") is Some(True) {
        val_top
      } else if m.length() == 1 && m.contains("$interval") {
        decode_json_interval(j, vt)
      } else if m.length() == 2 &&
        m.contains("$custom") &&
        m.contains("payload") {
        decode_json_custom(j, vt)
      } else {
        raise DatalogError::make(
          InvalidJson,
          "nested JSON object cannot be stored directly in `Any` column",
          hint="Use `load_json_shred(...)` or `load_json_doc(...)` to ingest nested JSON objects.",
        )
      }
  }
}

///|
fn decode_json_col(
  ty : ColType,
  j : Json,
  vt : ValTable,
) -> ValId raise DatalogError {
  match ty {
    Any => decode_json_any_scalar(j, vt)
    Int => vt.intern_int(decode_json_int(j))
    Float => vt.intern_float(decode_json_float(j))
    Bool =>
      match j {
        True => val_true
        False => val_false
        _ => raise DatalogError::make(InvalidJson, "expected Bool JSON value")
      }
    Str =>
      match j {
        String(s) => vt.intern_str(s)
        _ => raise DatalogError::make(InvalidJson, "expected Str JSON value")
      }
    Set => decode_json_set_iter(j, vt)
    Interval => decode_json_interval(j, vt)
  }
}

///|
fn decode_json_lattice(
  lk : LatticeKind,
  j : Json,
  vt : ValTable,
) -> ValId raise DatalogError {
  match lk {
    MinInt | MaxInt => vt.intern_int(decode_json_int(j))
    MinFloat | MaxFloat => vt.intern_float(decode_json_float(j))
    BoolOr | BoolAnd =>
      match j {
        True => val_true
        False => val_false
        _ => raise DatalogError::make(InvalidJson, "expected Bool JSON value")
      }
    SetUnion => decode_json_set_iter(j, vt)
    Interval => decode_json_interval(j, vt)
    Flat(inner) =>
      if is_json_top_sentinel(j) {
        val_top
      } else {
        decode_json_col(inner, j, vt)
      }
    Custom(_) => decode_json_any_scalar(j, vt)
  }
}

///|
fn decode_json_row_for_schema(
  sch : RelSchema,
  j : Json,
  vt : ValTable,
  strict_keys : Bool,
) -> Array[ValId] raise DatalogError {
  guard j is Object(obj) else {
    raise DatalogError::make(
      InvalidJson,
      "each row for `\{sch.name}` must be a JSON object",
    )
  }
  let klen = sch.key_cols.length()
  let total_cols = klen + (if sch.lattice is Some(_) { 1 } else { 0 })
  if strict_keys {
    let allowed : Map[String, Bool] = Map([])
    let names : Array[String] = Array(capacity=total_cols)
    for p in sch.key_cols {
      allowed[p.0] = true
      names.push(p.0)
    }
    if sch.lattice is Some((vn, _)) {
      allowed[vn] = true
      names.push(vn)
    }
    let bad_keys : Array[String] = []
    obj.each((k, _) => if !allowed.contains(k) { bad_keys.push(k) })
    if bad_keys.length() > 0 {
      let bk = bad_keys[0]
      let hint = match suggest_closest(bk, names) {
        Some(sug) => Some("did you mean `\{sug}`?")
        None => None
      }
      raise DatalogError::make(
        InvalidJson,
        "unknown JSON key `\{bk}` for relation `\{sch.name}`",
        hint?,
      )
    }
  }
  let row : Array[ValId] = Array(capacity=total_cols)
  for c = 0; c < klen; c = c + 1 {
    let (cname, cty) = sch.key_cols[c]
    match obj.get(cname) {
      Some(v) => row.push(decode_json_col(cty, v, vt))
      None =>
        raise DatalogError::make(
          InvalidJson,
          "missing required JSON key `\{cname}` for relation `\{sch.name}`",
        )
    }
  }
  if sch.lattice is Some((vname, lk)) {
    match obj.get(vname) {
      Some(v) => row.push(decode_json_lattice(lk, v, vt))
      None =>
        raise DatalogError::make(
          InvalidJson,
          "missing required JSON lattice key `\{vname}` for relation `\{sch.name}`",
        )
    }
  }
  row
}

///|
/// Lexical context binding value inside `ShredSpec` (preserves raw `Json` with `repr=Some`).
priv enum BoundVal {
  JsonNode(Json)
  ExactVal(Value)
}

///|
fn lookup_shred_ctx(
  stack : Array[(String, BoundVal)],
  name : String,
) -> BoundVal? {
  let mut i = stack.length() - 1
  while i >= 0 {
    if stack[i].0 == name {
      return Some(stack[i].1)
    }
    i -= 1
  }
  None
}

///|
fn eval_shred_expr_raw(
  expr : ShredExpr,
  cur : Json,
  ctx : Array[(String, BoundVal)],
  optional : Bool,
) -> BoundVal? raise DatalogError {
  match expr {
    SelfVal =>
      if cur is Null {
        if optional {
          None
        } else {
          raise DatalogError::make(InvalidJson, "unexpected `null` at SelfVal")
        }
      } else {
        Some(JsonNode(cur))
      }
    Const(v) => Some(ExactVal(v))
    Ctx(name) =>
      match lookup_shred_ctx(ctx, name) {
        Some(b) => Some(b)
        None =>
          raise DatalogError::make(
            DecodeError,
            "unbound ShredSpec context variable `\{name}`",
          )
      }
    Field(k) =>
      match cur {
        Object(m) =>
          match m.get(k) {
            None | Some(Null) =>
              if optional {
                None
              } else {
                raise DatalogError::make(
                  InvalidJson,
                  "missing or null JSON field `\{k}` in ShredRule",
                )
              }
            Some(v) => Some(JsonNode(v))
          }
        Null if optional => None
        _ =>
          raise DatalogError::make(
            InvalidJson,
            "expected JSON object to read field `\{k}` in ShredRule",
          )
      }
    Path(keys) => {
      let mut node = cur
      for k in keys {
        match node {
          Object(m) =>
            match m.get(k) {
              None | Some(Null) =>
                if optional {
                  return None
                } else {
                  raise DatalogError::make(
                    InvalidJson,
                    "missing or null JSON field `\{k}` in ShredExpr::Path",
                  )
                }
              Some(v) => node = v
            }
          Null if optional => return None
          _ =>
            raise DatalogError::make(
              InvalidJson,
              "expected JSON object along ShredExpr::Path at `\{k}`",
            )
        }
      }
      if node is Null {
        if optional {
          None
        } else {
          raise DatalogError::make(
            InvalidJson,
            "unexpected `null` at ShredExpr::Path",
          )
        }
      } else {
        Some(JsonNode(node))
      }
    }
  }
}

///|
fn intern_bound_for_col(
  bv : BoundVal,
  ty : ColType,
  rel : String,
  vt : ValTable,
) -> ValId raise DatalogError {
  match bv {
    JsonNode(j) => decode_json_col(ty, j, vt)
    ExactVal(v) => {
      let vid = vt.intern_value(v)
      check_valid_col_type(ty, vid, rel)
      vid
    }
  }
}

///|
fn intern_bound_for_lat(
  bv : BoundVal,
  lk : LatticeKind,
  rel : String,
  vt : ValTable,
) -> ValId raise DatalogError {
  match bv {
    JsonNode(j) => decode_json_lattice(lk, j, vt)
    ExactVal(v) => {
      let vid = vt.intern_value(v)
      check_valid_lattice_type(lk, vid, rel)
      vid
    }
  }
}

///|
/// Iterative static validation of `ShredSpec` before touching JSON input.
fn Engine::validate_shred_spec(
  self : Engine,
  spec : ShredSpec,
) -> Unit raise DatalogError {
  if spec.max_depth <= 0 {
    raise DatalogError::make(
      DecodeError,
      "ShredSpec `max_depth` must be positive (got \{spec.max_depth})",
    )
  }
  let work : Array[(ShredRule, Map[String, Bool])] = []
  let empty_env : Map[String, Bool] = Map([])
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push((spec.rules[i], empty_env))
  }
  let check_expr_ctx = fn(
    e : ShredExpr,
    env : Map[String, Bool],
  ) -> Unit raise DatalogError {
    if e is Ctx(name) && !env.contains(name) {
      raise DatalogError::make(
        DecodeError,
        "ShredExpr::Ctx(\"\{name}\") is not bound in enclosing ShredRule scope",
      )
    }
  }
  while work.length() > 0 {
    let (rule, parent_env) = work.pop().unwrap()
    let env : Map[String, Bool] = Map([])
    parent_env.each((k, v) => env[k] = v)
    for st in rule.path {
      match st {
        Index(idx) =>
          if idx < 0 {
            raise DatalogError::make(
              DecodeError,
              "ShredStep::Index must be non-negative (got \{idx})",
            )
          }
        EachElemIndexed(name) | EachEntry(name) => env[name] = true
        _ => ()
      }
    }
    for pair in rule.bind {
      check_expr_ctx(pair.1, env)
      env[pair.0] = true
    }
    match rule.rel {
      None =>
        if rule.cols.length() > 0 {
          raise DatalogError::make(
            DecodeError,
            "ShredRule has non-empty `cols` without a target `rel`",
          )
        }
      Some(rname) => {
        let rid = self.resolve_rel_id(rname, context="in ShredRule")
        let expected_w = self.tables[rid].cols.length()
        if rule.cols.length() != expected_w {
          raise DatalogError::type_mismatch(
            "ShredRule column count mismatch for `\{rname}`: expected \{expected_w}, got \{rule.cols.length()}",
          )
        }
        for ce in rule.cols {
          check_expr_ctx(ce, env)
        }
      }
    }
    for i = rule.children.length() - 1; i >= 0; i = i - 1 {
      work.push((rule.children[i], env))
    }
  }
}

///|
priv enum ShredWork {
  StepNode(ShredRule, Int32, Json, Int32) // (rule, step_idx, cur_json, depth)
  PushCtx(String, BoundVal)
  PopCtx(Int32) // truncate ctx stack back to saved len
}

///|
fn is_valid_ident_prefix(prefix : String) -> Bool {
  if prefix.length() == 0 {
    return true
  }
  let c0 = prefix.unsafe_get(0)
  let ok0 = (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_'
  if !ok0 {
    return false
  }
  for i = 1; i < prefix.length(); i = i + 1 {
    let c = prefix.unsafe_get(i)
    let ok = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '_'
    if !ok {
      return false
    }
  }
  true
}

///|
fn verify_doc_rel_schema(
  sch : RelSchema,
  expected_cols : Array[ColType],
) -> Unit raise DatalogError {
  if sch.lattice is Some(_) || sch.key_cols.length() != expected_cols.length() {
    raise DatalogError::type_mismatch(
      "existing relation `\{sch.name}` does not match load_json_doc schema",
    )
  }
  for i = 0; i < expected_cols.length(); i = i + 1 {
    if sch.key_cols[i].1 != expected_cols[i] {
      raise DatalogError::type_mismatch(
        "existing relation `\{sch.name}` column \{i} type mismatch for load_json_doc",
      )
    }
  }
}

///|
/// Loads structured JSON rows (`Json::Array` of `Json::Object`) atomically into `rel`.
///
/// Returns the number of newly added EDB rows; on any error rolls back `ValTable` cleanly
/// without mutating tables or setting `aborted`.
pub fn Engine::load_json_rows(
  self : Engine,
  rel : String,
  rows : Json,
  strict_keys~ : Bool = false,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  guard rows is Array(arr) else {
    raise DatalogError::make(
      InvalidJson,
      "load_json_rows expects top-level JSON array",
    )
  }
  if arr.length() == 0 {
    return 0
  }
  let sch = self.schemas[rid]
  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)
  let batch : Array[(Int32, Array[ValId])] = Array(capacity=arr.length())
  for item in arr {
    batch.push(
      (rid, decode_json_row_for_schema(sch, item, self.vt, strict_keys)),
    )
  }
  self.commit_fact_batch(batch)
}

///|
/// Parses a JSON array string with `preserve_number_repr=true` and atomically loads rows into `rel`.
///
/// Preserves exact `Int64` keys beyond `2^53` via RFC 8259 decimal decoding.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program("rel Event(trace_id: Int, svc: Str).")
///   let n = eng.load_json_str_rows(
///     "Event", "[{\"trace_id\":9007199254740993,\"svc\":\"auth\"}]",
///   )
///   assert_eq(n, 1)
///   assert_eq(eng.query("Event"), [[Int(9007199254740993L), Str("auth")]])
/// }
/// ```
pub fn Engine::load_json_str_rows(
  self : Engine,
  rel : String,
  json_str : StringView,
  strict_keys~ : Bool = false,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let parsed = parse_json_strict(json_str)
  self.load_json_rows(rel, parsed, strict_keys~)
}

///|
fn Engine::resolve_col_encodings(
  self : Engine,
  rid : Int32,
  int_encoding : JsonIntEncoding,
  col_encodings : Map[String, JsonIntEncoding]?,
) -> (Array[String], FixedArray[JsonIntEncoding]) raise DatalogError {
  let names = self.col_names_for(rid)
  let encs = FixedArray::make(names.length(), int_encoding)
  if col_encodings is Some(cmap) {
    let name_to_idx : Map[String, Int32] = Map([])
    for i = 0; i < names.length(); i = i + 1 {
      name_to_idx[names[i]] = i
    }
    let bad : Array[String] = []
    cmap.each((k, enc) => {
      match name_to_idx.get(k) {
        Some(ci) => encs.unsafe_set(ci, enc)
        None => bad.push(k)
      }
    })
    if bad.length() > 0 {
      let bk = bad[0]
      let hint = match suggest_closest(bk, names) {
        Some(sug) => Some("did you mean `\{sug}`?")
        None => None
      }
      raise DatalogError::make(
        DecodeError,
        "unknown column `\{bk}` in `col_encodings` for relation `\{self.schemas[rid].name}`",
        hint?,
      )
    }
  }
  (names, encs)
}

///|
/// Queries all live rows in `rel` as a canonically sorted `Json::Array` of `Json::Object`s.
pub fn Engine::query_json(
  self : Engine,
  rel : String,
  int_encoding~ : JsonIntEncoding = AsString,
  col_encodings? : Map[String, JsonIntEncoding],
) -> Json raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let (names, encs) = self.resolve_col_encodings(
    rid, int_encoding, col_encodings,
  )
  let tbl = self.tables[rid]
  let tids = self.sorted_tids(tbl)
  let out : Array[Json] = Array(capacity=tids.length())
  for tid in tids {
    let obj : Map[String, Json] = Map([])
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      let v = self.vt.materialize(tbl.cols.unsafe_get(c).get(tid))
      obj[names[c]] = encode_value_json(v, encs.unsafe_get(c))
    }
    out.push(Json::object(obj))
  }
  Json::array(out)
}

///|
/// Queries all live rows in `rel` directly into typed MoonBit structs via `@json.FromJson`.
///
/// Encodes one row object at a time to halve peak Wasm32 memory. Use `col_encodings` for
/// structs mixing `Int32` (`AsNumber`) and `Int64` (`AsString`), or prefer `query_typed_rows`.
pub fn[T : @json.FromJson] Engine::query_typed(
  self : Engine,
  rel : String,
  int_encoding~ : JsonIntEncoding = AsString,
  col_encodings? : Map[String, JsonIntEncoding],
) -> Array[T] raise DatalogError {
  self.ensure_not_aborted()
  let rid = self.resolve_rel_id(rel)
  let (names, encs) = self.resolve_col_encodings(
    rid, int_encoding, col_encodings,
  )
  let tbl = self.tables[rid]
  let tids = self.sorted_tids(tbl)
  let out : Array[T] = Array(capacity=tids.length())
  for row_idx = 0; row_idx < tids.length(); row_idx = row_idx + 1 {
    let tid = tids[row_idx]
    let obj : Map[String, Json] = Map([])
    for c = 0; c < tbl.cols.length(); c = c + 1 {
      let v = self.vt.materialize(tbl.cols.unsafe_get(c).get(tid))
      obj[names[c]] = encode_value_json(v, encs.unsafe_get(c))
    }
    let row_json = Json::object(obj)
    let decoded : T = @json.from_json(row_json) catch {
      JsonDecodeError((ctx, msg)) => {
        let hint = if msg.contains("Int::from_json") ||
          msg.contains("Int64::from_json") {
          Some(
            "Pass `col_encodings` (`AsNumber` for Int32, `AsString` for Int64), or use `query_typed_rows[T : FromRow]`.",
          )
        } else {
          None
        }
        raise DatalogError::make(
          DecodeError,
          "row \{row_idx} of `\{rel}` at `\{ctx.to_string()}`: \{msg}",
          hint?,
        )
      }
    }
    out.push(decoded)
  }
  out
}

///|
/// Selectively shreds a nested `Json` document into declared relations according to `spec`.
///
/// Uses an explicit iterative work stack (Wasm32 stack-safe) and commits atomically.
pub fn Engine::load_json_shred(
  self : Engine,
  doc : Json,
  spec : ShredSpec,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  self.validate_shred_spec(spec)
  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)

  let batch : Array[(Int32, Array[ValId])] = []
  let ctx : Array[(String, BoundVal)] = []
  let work : Array[ShredWork] = []
  for i = spec.rules.length() - 1; i >= 0; i = i - 1 {
    work.push(StepNode(spec.rules[i], 0, doc, 0))
  }

  while work.length() > 0 {
    match work.pop().unwrap() {
      PushCtx(name, bv) => ctx.push((name, bv))
      PopCtx(target_len) =>
        while ctx.length() > target_len {
          ignore(ctx.pop())
        }
      StepNode(rule, step_idx, cur, depth) => {
        if depth > spec.max_depth {
          raise DatalogError::make(
            InvalidJson,
            "ShredSpec traversal depth exceeded max_depth=\{spec.max_depth}",
          )
        }
        if step_idx < rule.path.length() {
          match rule.path[step_idx] {
            Field(k) =>
              match cur {
                Object(m) =>
                  match m.get(k) {
                    None | Some(Null) =>
                      if !rule.optional {
                        raise DatalogError::make(
                          InvalidJson,
                          "missing or null JSON field `\{k}` along ShredRule path",
                        )
                      }
                    Some(v) =>
                      work.push(StepNode(rule, step_idx + 1, v, depth + 1))
                  }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON object at ShredStep::Field(\"\{k}\")",
                  )
              }
            Index(idx) =>
              match cur {
                Array(arr) =>
                  if idx < 0 || idx >= arr.length() {
                    if !rule.optional {
                      raise DatalogError::make(
                        InvalidJson,
                        "JSON array index \{idx} out of bounds (len=\{arr.length()})",
                      )
                    }
                  } else {
                    let elem = arr[idx]
                    if elem is Null {
                      if !rule.optional {
                        raise DatalogError::make(
                          InvalidJson,
                          "unexpected `null` at ShredStep::Index(\{idx})",
                        )
                      }
                    } else {
                      work.push(StepNode(rule, step_idx + 1, elem, depth + 1))
                    }
                  }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON array at ShredStep::Index(\{idx})",
                  )
              }
            EachElem =>
              match cur {
                Array(arr) =>
                  for i = arr.length() - 1; i >= 0; i = i - 1 {
                    work.push(StepNode(rule, step_idx + 1, arr[i], depth + 1))
                  }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON array at ShredStep::EachElem",
                  )
              }
            EachElemIndexed(var_name) =>
              match cur {
                Array(arr) => {
                  let base_ctx = ctx.length()
                  for i = arr.length() - 1; i >= 0; i = i - 1 {
                    work.push(PopCtx(base_ctx))
                    work.push(StepNode(rule, step_idx + 1, arr[i], depth + 1))
                    work.push(PushCtx(var_name, ExactVal(Int(i.to_int64()))))
                  }
                }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON array at ShredStep::EachElemIndexed",
                  )
              }
            EachEntry(var_name) =>
              match cur {
                Object(m) => {
                  let keys : Array[String] = Array(capacity=m.length())
                  m.each((k, _) => keys.push(k))
                  keys.sort_by((a, b) => a.lexical_compare(b))
                  let base_ctx = ctx.length()
                  for i = keys.length() - 1; i >= 0; i = i - 1 {
                    let k = keys[i]
                    work.push(PopCtx(base_ctx))
                    work.push(StepNode(rule, step_idx + 1, m[k], depth + 1))
                    work.push(PushCtx(var_name, ExactVal(Str(k))))
                  }
                }
                Null if rule.optional => ()
                _ =>
                  raise DatalogError::make(
                    InvalidJson,
                    "expected JSON object at ShredStep::EachEntry",
                  )
              }
          }
        } else {
          // Reached target node: evaluate `bind`, project `cols`, then schedule `children`
          let saved_ctx = ctx.length()
          let mut skipped = false
          for pair in rule.bind {
            match eval_shred_expr_raw(pair.1, cur, ctx, rule.optional) {
              Some(bv) => ctx.push((pair.0, bv))
              None => {
                skipped = true
                break
              }
            }
          }
          if skipped {
            while ctx.length() > saved_ctx {
              ignore(ctx.pop())
            }
            continue
          }
          if rule.rel is Some(rname) {
            let rid = self.name_to_id[rname]
            let sch = self.schemas[rid]
            let klen = sch.key_cols.length()
            let row : Array[ValId] = Array(capacity=rule.cols.length())
            let mut row_skipped = false
            for c = 0; c < klen; c = c + 1 {
              match eval_shred_expr_raw(rule.cols[c], cur, ctx, rule.optional) {
                Some(bv) =>
                  row.push(
                    intern_bound_for_col(bv, sch.key_cols[c].1, rname, self.vt),
                  )
                None => {
                  row_skipped = true
                  break
                }
              }
            }
            if !row_skipped && sch.lattice is Some((_, lk)) {
              match
                eval_shred_expr_raw(rule.cols[klen], cur, ctx, rule.optional) {
                Some(bv) =>
                  row.push(intern_bound_for_lat(bv, lk, rname, self.vt))
                None => row_skipped = true
              }
            }
            if !row_skipped {
              batch.push((rid, row))
            }
          }
          if rule.children.length() > 0 {
            work.push(PopCtx(saved_ctx))
            for i = rule.children.length() - 1; i >= 0; i = i - 1 {
              work.push(StepNode(rule.children[i], 0, cur, depth + 1))
            }
          } else {
            while ctx.length() > saved_ctx {
              ignore(ctx.pop())
            }
          }
        }
      }
    }
  }
  self.commit_fact_batch(batch)
}

///|
/// Parses a JSON string with `preserve_number_repr=true` and shreds it using `spec`.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   eng.load_program("rel Comp(name: Str, ver: Str).")
///   let spec = @latticelog.ShredSpec::new([
///     @latticelog.ShredRule::new(
///       path=[Field("components"), EachElem],
///       rel="Comp",
///       cols=[Field("name"), Field("version")],
///     ),
///   ])
///   let inserted = eng.load_json_str_shred(
///     "{\"components\":[{\"name\":\"core\",\"version\":\"1.0.0\"}]}", spec,
///   )
///   assert_eq(inserted, 1)
/// }
/// ```
pub fn Engine::load_json_str_shred(
  self : Engine,
  json_str : StringView,
  spec : ShredSpec,
) -> Int32 raise DatalogError {
  self.ensure_not_aborted()
  let parsed = parse_json_strict(json_str)
  self.load_json_shred(parsed, spec)
}

///|
/// Loads an arbitrary `Json` document into a lossless 4-relation graph:
/// - `<prefix>j_node(id: Int, kind: Str, len: Int)`
/// - `<prefix>j_val(id: Int, val: Any)`
/// - `<prefix>j_prop(obj_id: Int, key: Str, val_id: Int)`
/// - `<prefix>j_elem(arr_id: Int, idx: Int, val_id: Int)`
///
/// Auto-declares missing relations atomically ONLY after traversal and budget checks succeed.
/// Returns the monotonically allocated root node ID (`Int64`).
pub fn Engine::load_json_doc(
  self : Engine,
  doc : Json,
  prefix~ : String = "",
  max_depth~ : Int32 = 256,
) -> Int64 raise DatalogError {
  self.ensure_not_aborted()
  if max_depth <= 0 {
    raise DatalogError::make(
      DecodeError,
      "load_json_doc `max_depth` must be positive (got \{max_depth})",
    )
  }
  if !is_valid_ident_prefix(prefix) {
    raise DatalogError::make(
      DecodeError,
      "invalid load_json_doc prefix `\{prefix}` (must be empty or a valid identifier prefix)",
    )
  }
  let r_node = prefix + "j_node"
  let r_val = prefix + "j_val"
  let r_prop = prefix + "j_prop"
  let r_elem = prefix + "j_elem"
  let names = [r_node, r_val, r_prop, r_elem]
  let expected_schemas : Array[Array[ColType]] = [
    [Int, Str, Int],
    [Int, Any],
    [Int, Str, Int],
    [Int, Int, Int],
  ]
  let decl_snippets = [
    "rel \{r_node}(id: Int, kind: Str, len: Int).\n",
    "rel \{r_val}(id: Int, val: Any).\n",
    "rel \{r_prop}(obj_id: Int, key: Str, val_id: Int).\n",
    "rel \{r_elem}(arr_id: Int, idx: Int, val_id: Int).\n",
  ]
  let missing_buf = StringBuilder()
  let mut missing_count = 0
  for i = 0; i < 4; i = i + 1 {
    let rn = names[i]
    if lookup_builtin_arity(rn) is Some(_) || self.custom_fns.contains(rn) {
      raise DatalogError::make(
        DuplicateDeclaration,
        "load_json_doc relation `\{rn}` conflicts with a registered function",
      )
    }
    match self.name_to_id.get(rn) {
      Some(rid) => verify_doc_rel_schema(self.schemas[rid], expected_schemas[i])
      None => {
        missing_buf.write_string(decl_snippets[i])
        missing_count += 1
      }
    }
  }

  let snap = self.vt.snapshot()
  errdefer self.vt.rollback_to(snap)

  let root_id = self.next_json_node_id
  let mut next_id = root_id
  let tagged_rows : Array[(Int32, Array[ValId])] = []

  // Pre-intern kind strings once
  let k_null = self.vt.intern_str("null")
  let k_bool = self.vt.intern_str("bool")
  let k_int = self.vt.intern_str("int")
  let k_float = self.vt.intern_str("float")
  let k_str = self.vt.intern_str("str")
  let k_arr = self.vt.intern_str("array")
  let k_obj = self.vt.intern_str("object")

  // Explicit iterative DFS stack (deterministic pre-order IDs, zero recursion)
  let work : Array[(Int64, Json, Int32)] = [(next_id, doc, 0)]
  next_id += 1L
  let mut doc_fact_est = 0
  while work.length() > 0 {
    let (nid, cur, depth) = work.pop().unwrap()
    if depth > max_depth {
      raise DatalogError::make(
        InvalidJson,
        "load_json_doc nesting depth exceeded max_depth=\{max_depth}",
      )
    }
    let nid_vid = self.vt.intern_int(nid)
    let zero_vid = pack_inline_int(0L)
    match cur {
      Null => {
        tagged_rows.push((0, [nid_vid, k_null, zero_vid]))
        doc_fact_est += 1
      }
      True => {
        tagged_rows.push((0, [nid_vid, k_bool, zero_vid]))
        tagged_rows.push((1, [nid_vid, val_true]))
        doc_fact_est += 2
      }
      False => {
        tagged_rows.push((0, [nid_vid, k_bool, zero_vid]))
        tagged_rows.push((1, [nid_vid, val_false]))
        doc_fact_est += 2
      }
      String(s) => {
        let sv = self.vt.intern_str(s)
        tagged_rows.push((0, [nid_vid, k_str, zero_vid]))
        tagged_rows.push((1, [nid_vid, sv]))
        doc_fact_est += 2
      }
      Number(d, repr=Some(raw)) =>
        if raw_has_frac_or_exp(raw) {
          let fv = self.vt.intern_float(canon_float(d))
          tagged_rows.push((0, [nid_vid, k_float, zero_vid]))
          tagged_rows.push((1, [nid_vid, fv]))
          doc_fact_est += 2
        } else {
          let iv = self.vt.intern_int(parse_rfc8259_exact_i64(raw))
          tagged_rows.push((0, [nid_vid, k_int, zero_vid]))
          tagged_rows.push((1, [nid_vid, iv]))
          doc_fact_est += 2
        }
      Number(d, repr=None) => {
        let cf = canon_float(d)
        if cf >= MIN_SAFE_JSON_F64 &&
          cf <= MAX_SAFE_JSON_F64 &&
          cf == cf.trunc() {
          let iv = self.vt.intern_int(cf.to_int64())
          tagged_rows.push((0, [nid_vid, k_int, zero_vid]))
          tagged_rows.push((1, [nid_vid, iv]))
          doc_fact_est += 2
        } else {
          let fv = self.vt.intern_float(cf)
          tagged_rows.push((0, [nid_vid, k_float, zero_vid]))
          tagged_rows.push((1, [nid_vid, fv]))
          doc_fact_est += 2
        }
      }
      Array(arr) => {
        let len_vid = self.vt.intern_int(arr.length().to_int64())
        tagged_rows.push((0, [nid_vid, k_arr, len_vid]))
        doc_fact_est += 1
        let child_ids : Array[Int64] = Array(capacity=arr.length())
        for idx = 0; idx < arr.length(); idx = idx + 1 {
          let cid = next_id
          next_id += 1L
          child_ids.push(cid)
          let idx_vid = self.vt.intern_int(idx.to_int64())
          let cid_vid = self.vt.intern_int(cid)
          tagged_rows.push((3, [nid_vid, idx_vid, cid_vid]))
          doc_fact_est += 1
        }
        for idx = arr.length() - 1; idx >= 0; idx = idx - 1 {
          work.push((child_ids[idx], arr[idx], depth + 1))
        }
      }
      Object(m) => {
        let len_vid = self.vt.intern_int(m.length().to_int64())
        tagged_rows.push((0, [nid_vid, k_obj, len_vid]))
        doc_fact_est += 1
        // Sort keys canonically so pre-order IDs are 100% deterministic across all 4 targets
        let keys : Array[String] = Array(capacity=m.length())
        m.each((k, _) => keys.push(k))
        keys.sort_by((a, b) => a.lexical_compare(b))
        let child_ids : Array[Int64] = Array(capacity=keys.length())
        for k in keys {
          let cid = next_id
          next_id += 1L
          child_ids.push(cid)
          let kv = self.vt.intern_str(k)
          let cid_vid = self.vt.intern_int(cid)
          tagged_rows.push((2, [nid_vid, kv, cid_vid]))
          doc_fact_est += 1
        }
        for ki = keys.length() - 1; ki >= 0; ki = ki - 1 {
          work.push((child_ids[ki], m[keys[ki]], depth + 1))
        }
      }
    }
    if doc_fact_est > self.config.max_facts {
      raise DatalogError::resource_limit("max_facts", self.config.max_facts)
    }
  }

  // Pre-flight budgets BEFORE auto-declaring any missing relations (zero schema leak on failure!)
  let per_tag_counts = Array::make(4, 0)
  for pair in tagged_rows {
    per_tag_counts[pair.0] += 1
  }
  let mut pre_ext = 0
  let mut pre_idx = 0
  let mut pre_proofs = 0
  let mut pre_facts = 0
  let proof_col = if self.config.enable_provenance { 1 } else { 0 }
  for tag = 0; tag < 4; tag = tag + 1 {
    let add_n = per_tag_counts[tag]
    if add_n == 0 {
      continue
    }
    let klen = expected_schemas[tag].length()
    match self.name_to_id.get(names[tag]) {
      Some(rid) => {
        let tbl = self.tables[rid]
        let s = self.compiled.unwrap().checked.rel_stratum[rid]
        let will_live = tbl.edb is None ||
          (!self.strata[s].needs_recompute && !self.stratum_has_widen[s])
        if tbl.edb is Some(edb) {
          edb.check_can_insert(add_n, self.vt)
          pre_ext += add_n * edb.entry_cells()
        }
        if will_live {
          pre_facts += add_n
          if self.config.enable_provenance {
            pre_proofs += add_n
          }
          let target_len = tbl.len + add_n
          let target_cap = compute_paged_cap_for(target_len)
          if target_cap > tbl.row_cap {
            pre_ext += (target_cap - tbl.row_cap) * tbl.col_count_for_arena()
          }
          let target_pk = needed_pow2_cap(target_len, self.idx_budget)
          if target_pk > tbl.pk_slots.length() {
            pre_idx += target_pk - tbl.pk_slots.length()
          }
        }
      }
      None => {
        pre_facts += add_n
        if self.config.enable_provenance {
          pre_proofs += add_n
        }
        let target_cap = compute_paged_cap_for(add_n)
        pre_ext += target_cap * (klen + 1 + proof_col)
        pre_idx += needed_pow2_cap(add_n, self.idx_budget)
      }
    }
  }
  if self.total_facts + pre_facts > self.config.max_facts {
    raise DatalogError::resource_limit("max_facts", self.config.max_facts)
  }
  if pre_ext > 0 {
    self.vt.check_ext_budget(pre_ext)
  }
  if pre_idx > 0 {
    self.idx_budget.check_delta(pre_idx)
  }
  if pre_proofs > 0 {
    self.ensure_proof_capacity(pre_proofs, None)
  }

  // Infallible commit: auto-declare missing tables, map tags -> rel_ids, commit batch
  if missing_count > 0 {
    self.load_program(missing_buf.to_string())
  }
  let tag_to_rid = FixedArray::makei(4, i => self.name_to_id[names[i]])
  let batch : Array[(Int32, Array[ValId])] = Array(
    capacity=tagged_rows.length(),
  )
  for pair in tagged_rows {
    batch.push((tag_to_rid.unsafe_get(pair.0), pair.1))
  }
  ignore(self.commit_fact_batch(batch))
  self.next_json_node_id = next_id
  root_id
}

///|
/// Parses a JSON string with `preserve_number_repr=true` and loads it via `load_json_doc`.
///
/// ```mbt check
/// test {
///   let eng = @latticelog.Engine::new()
///   let root_id = eng.load_json_str_doc("{\"items\":[],\"empty\":null}")
///   assert_eq(root_id, 0L)
///   assert_eq(eng.query("j_node").length(), 3)
/// }
/// ```
pub fn Engine::load_json_str_doc(
  self : Engine,
  json_str : StringView,
  prefix~ : String = "",
  max_depth~ : Int32 = 256,
) -> Int64 raise DatalogError {
  self.ensure_not_aborted()
  let parsed = parse_json_strict(json_str)
  self.load_json_doc(parsed, prefix~, max_depth~)
}
