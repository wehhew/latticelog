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
#non_exhaustive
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
#non_exhaustive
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
  /// Evaluates candidate expressions left-to-right and returns the first present non-null value.
  Coalesce(Array[ShredExpr])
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
/// Sanitizes a UTF-16 `String` for RFC 8259 / UTF-8 JSON export by replacing any
/// unpaired UTF-16 surrogate code unit with `U+FFFD` (`'\u{FFFD}'`).
/// Zero-allocation fast path when `s` contains no lone surrogates.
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
/// Encodes a finite canonical `Float` preserving exact `Float` identity across
/// both in-memory `Json` and `.stringify()` text round-trips.
///
/// Fractional floats (`c != c.trunc()`) stay allocation-free (`repr=None`)
/// because both in-memory decoders and RFC 8259 stringification always classify
/// them as `Float`; integer-valued floats (`0.0`, `1.0`, `9007199254740992.0`)
/// carry explicit `.0`/exponent `repr` so `Any`/`Set` columns never conflate them with `Int`.
fn encode_float_json(d : Double) -> Json raise DatalogError {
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
/// Bounded canonical JSON encoder shared by `query_json`, `query_typed`, and `explain()`.
/// Propagates `enc` recursively into `Set` elements and `Interval` bounds.
fn encode_value_json_bounded(
  v : Value,
  enc : JsonIntEncoding,
  budget : NodeBudget,
) -> Json raise DatalogError {
  budget.charge(1, "JSON encoding")
  match v {
    Int(i) => encode_int_json(i, enc)
    Float(d) => encode_float_json(d)
    Bool(b) => Json::boolean(b)
    Str(s) => safe_json_string(s)
    Set(xs) => {
      let arr : Array[Json] = Array(capacity=xs.length())
      for x in xs {
        arr.push(encode_value_json_bounded(x, enc, budget))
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
/// Canonical JSON encoder shared by `query_json`, `query_typed`, and `explain()`.
/// Propagates `enc` recursively into `Set` elements and `Interval` bounds.
fn encode_value_json(
  v : Value,
  enc : JsonIntEncoding,
  budget? : NodeBudget,
) -> Json raise DatalogError {
  let b = match budget {
    Some(b) => b
    None => new_node_budget(MAX_SET_TREE_NODES)
  }
  encode_value_json_bounded(v, enc, b)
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
fn decode_json_interval_to_value(j : Json) -> Value raise DatalogError {
  match j {
    Object(m) if m.length() == 1 =>
      match m.get("$interval") {
        Some(String(s)) if s == "empty" => IntervalEmpty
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
              match (lo, hi) {
                (Some(a), Some(b)) if a > b => IntervalEmpty
                _ => Interval(lo~, hi~)
              }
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
fn decode_json_interval(j : Json, vt : ValTable) -> ValId raise DatalogError {
  match decode_json_interval_to_value(j) {
    IntervalEmpty => val_interval_empty
    Interval(lo~, hi~) => vt.intern_interval(lo, hi)
    _ =>
      abort("unreachable: decode_json_interval_to_value returned non-interval")
  }
}

///|
fn decode_json_custom_parts(j : Json) -> (Int32, Bytes) raise DatalogError {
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
          (tag64.to_int(), payload)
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
fn decode_json_custom(j : Json, vt : ValTable) -> ValId raise DatalogError {
  let (tag, payload) = decode_json_custom_parts(j)
  vt.intern_custom(tag, payload)
}

///|
fn is_json_top_sentinel(j : Json) -> Bool {
  match j {
    Object(m) if m.length() == 1 => m.get("$top") is Some(True)
    _ => false
  }
}

///|
/// Iterative decoder for `Set` (nested JSON arrays up to `MAX_SET_JSON_DEPTH = 64`
/// and bounded expanded tree node count).
fn decode_json_set_iter(root : Json, vt : ValTable) -> ValId raise DatalogError {
  guard root is Array(root_elems) else {
    raise DatalogError::make(InvalidJson, "expected JSON array for Set column")
  }
  if root_elems.length() == 0 {
    return val_empty_set
  }
  let budget = new_node_budget(vt.set_tree_node_limit())
  budget.charge(1, "JSON Set")
  let frames : Array[(Array[Json], Int32, Array[ValId])] = [
    (root_elems, 0, Array(capacity=bounded_cap(root_elems.length(), budget))),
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
          budget.charge(1, "JSON Set")
          frames.push(
            (sub, 0, Array(capacity=bounded_cap(sub.length(), budget))),
          )
        }
        other => {
          budget.charge(1, "JSON Set")
          acc.push(decode_json_any_scalar(other, vt))
        }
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
      if cf == cf.trunc() {
        if cf < MIN_SAFE_JSON_F64 || cf > MAX_SAFE_JSON_F64 {
          raise DatalogError::make(
            JsonPrecisionError,
            "pre-parsed JSON number \{cf} outside safe integer range ±(2^53 - 1)",
            hint="Use `load_json_str_*` / `@json.parse(..., preserve_number_repr=true)`, or pass `Json::number(d, repr=...)` with explicit decimal/exponent syntax for floats.",
          )
        }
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
    let allowed : Map[String, Int32] = Map([])
    let names : Array[String] = Array(capacity=total_cols)
    for p in sch.key_cols {
      allowed[p.0] = 1
      names.push(p.0)
    }
    if sch.lattice is Some((vn, _)) {
      allowed[vn] = 1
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
/// Iterative read-only `Set` JSON decoder (zero `ValTable` mutation, capped at
/// `MAX_SET_JSON_DEPTH` and `MAX_SET_TREE_NODES`).
fn decode_json_set_to_value_iter(root : Json) -> Value raise DatalogError {
  guard root is Array(root_elems) else {
    raise DatalogError::make(InvalidJson, "expected JSON array for Set column")
  }
  if root_elems.length() == 0 {
    return Set([])
  }
  let budget = new_node_budget(MAX_SET_TREE_NODES)
  budget.charge(1, "JSON Set")
  let frames : Array[(Array[Json], Int32, Array[Value])] = [
    (root_elems, 0, Array(capacity=bounded_cap(root_elems.length(), budget))),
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
          budget.charge(1, "JSON Set")
          frames.push(
            (sub, 0, Array(capacity=bounded_cap(sub.length(), budget))),
          )
        }
        other => {
          budget.charge(1, "JSON Set")
          acc.push(decode_json_any_scalar_to_value(other))
        }
      }
    } else {
      let sv = Value::Set(acc)
      ignore(frames.pop())
      if frames.length() == 0 {
        return sv
      }
      frames[frames.length() - 1].2.push(sv)
    }
  }
  Set([])
}

///|
/// Read-only `Any` JSON decoder matching `decode_json_any_scalar` with zero `ValTable` mutation.
fn decode_json_any_scalar_to_value(j : Json) -> Value raise DatalogError {
  match j {
    Null =>
      raise DatalogError::make(
        InvalidJson,
        "JSON `null` is not allowed in relational columns",
        hint="Use `load_json_doc(...)` for lossless null/container graphs or `ShredRule(optional=true)` to skip null fields.",
      )
    True => Bool(true)
    False => Bool(false)
    String(s) => Str(s)
    Number(d, repr=Some(raw)) =>
      if raw_has_frac_or_exp(raw) {
        Float(canon_float(d))
      } else {
        Int(parse_rfc8259_exact_i64(raw))
      }
    Number(d, repr=None) => {
      let cf = canon_float(d)
      if cf == cf.trunc() {
        if cf < MIN_SAFE_JSON_F64 || cf > MAX_SAFE_JSON_F64 {
          raise DatalogError::make(
            JsonPrecisionError,
            "pre-parsed JSON number \{cf} outside safe integer range ±(2^53 - 1)",
            hint="Use `explain_json_str` / `retract_key_json_str` / `@json.parse(..., preserve_number_repr=true)`, or pass `Json::number(d, repr=...)` with explicit decimal/exponent syntax for floats.",
          )
        }
        Int(cf.to_int64())
      } else {
        Float(cf)
      }
    }
    Array(_) => decode_json_set_to_value_iter(j)
    Object(m) =>
      if m.length() == 1 && m.get("$top") is Some(True) {
        Top
      } else if m.length() == 1 && m.contains("$interval") {
        decode_json_interval_to_value(j)
      } else if m.length() == 2 &&
        m.contains("$custom") &&
        m.contains("payload") {
        let (tag, payload) = decode_json_custom_parts(j)
        Custom(tag~, payload~)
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
/// Read-only JSON column decoder producing public `Value`s with zero `ValTable` mutation.
fn decode_json_col_to_value(ty : ColType, j : Json) -> Value raise DatalogError {
  match ty {
    Any => decode_json_any_scalar_to_value(j)
    Int => Int(decode_json_int(j))
    Float => Float(decode_json_float(j))
    Bool =>
      match j {
        True => Bool(true)
        False => Bool(false)
        _ => raise DatalogError::make(InvalidJson, "expected Bool JSON value")
      }
    Str =>
      match j {
        String(s) => Str(s)
        _ => raise DatalogError::make(InvalidJson, "expected Str JSON value")
      }
    Set => decode_json_set_to_value_iter(j)
    Interval => decode_json_interval_to_value(j)
  }
}

///|
/// Decodes a primary key for `sch` from either a positional JSON array (`[...]`)
/// or a named JSON object (`{"col": ...}`) without mutating `ValTable`.
///
/// When `strict_keys` is `false` (default), extra fields in named objects (such as
/// lattice value columns from `query_json` rows) are ignored; when `true`, any field
/// outside `sch.key_cols` raises `InvalidJson` with an actionable hint.
fn decode_json_key_to_values(
  sch : RelSchema,
  j : Json,
  strict_keys : Bool,
) -> Array[Value] raise DatalogError {
  let klen = sch.key_cols.length()
  match j {
    Array(arr) => {
      if arr.length() != klen {
        raise DatalogError::type_mismatch(
          "key arity mismatch for `\{sch.name}`: expected \{klen}, got \{arr.length()}",
        )
      }
      let out : Array[Value] = Array(capacity=klen)
      for c = 0; c < klen; c = c + 1 {
        out.push(decode_json_col_to_value(sch.key_cols[c].1, arr[c]))
      }
      out
    }
    Object(obj) => {
      if strict_keys {
        let allowed : Map[String, Int32] = Map([])
        let names : Array[String] = Array(capacity=klen)
        for p in sch.key_cols {
          allowed[p.0] = 1
          names.push(p.0)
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
          let hint = match sch.lattice {
            Some((vn, _)) if bk == vn =>
              Some(
                "lattice value column `\{vn}` is not a primary key; pass `strict_keys=false` (default) to ignore non-key fields",
              )
            _ =>
              match suggest_closest(bk, names) {
                Some(sug) => Some("did you mean `\{sug}`?")
                None => None
              }
          }
          raise DatalogError::make(
            InvalidJson,
            "unknown JSON key `\{bk}` for primary key of `\{sch.name}`",
            hint?,
          )
        }
      }
      let out : Array[Value] = Array(capacity=klen)
      for c = 0; c < klen; c = c + 1 {
        let (cname, cty) = sch.key_cols[c]
        match obj.get(cname) {
          Some(v) => out.push(decode_json_col_to_value(cty, v))
          None =>
            raise DatalogError::make(
              InvalidJson,
              "missing required JSON key `\{cname}` for primary key of `\{sch.name}`",
            )
        }
      }
      out
    }
    _ =>
      raise DatalogError::make(
        InvalidJson,
        "expected JSON array or object for primary key of `\{sch.name}`",
      )
  }
}

///|
/// Lexicographically sorts a string array via `Array[Int32]::sort_by` so the
/// core avoids monomorphizing `Array[String]::sort_by` and `Array::makei[String]`.
fn sort_strings_lex(keys : Array[String]) -> Array[String] {
  let n = keys.length()
  if n <= 1 {
    return keys
  }
  let idx : Array[Int32] = Array(capacity=n)
  for i = 0; i < n; i = i + 1 {
    idx.push(i)
  }
  idx.sort_by((a, b) => keys[a].lexical_compare(keys[b]))
  let out : Array[String] = Array(capacity=n)
  for i = 0; i < n; i = i + 1 {
    out.push(keys[idx[i]])
  }
  out
}
