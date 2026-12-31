///|
/// Machine-readable error categories returned by `latticelog`.
#non_exhaustive
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) enum ErrorKind {
  /// Lexer or parser syntax error in a Datalog program.
  Syntax
  /// A head, negated, or filter variable is not positively bound (Range Restriction).
  UnboundVariable
  /// Negative or aggregate cycle detected during Tarjan SCC stratification.
  StratificationCycle
  /// Non-monotone lattice read inside the same SCC (E006).
  NonMonotoneLatticeRead
  /// Relation arity, column type, or lattice type mismatch.
  TypeMismatch
  /// Reference to an undeclared relation or lattice.
  UnknownRelation
  /// Reference to an unregistered lattice name.
  UnknownLattice
  /// Reference to an unregistered function name.
  UnknownFunction
  /// Duplicate relation, lattice, or custom registration.
  DuplicateDeclaration
  /// Integer or floating-point division/modulo by zero.
  DivisionByZero
  /// Checked 64-bit signed integer overflow (including `MIN_VALUE / -1` and `% -1`).
  IntegerOverflow
  /// Floating-point computation or input produced `NaN` or `±Infinity`.
  FloatNonFinite
  /// Invalid JSON input or JSON type mismatch during ingestion.
  InvalidJson
  /// Lossy or out-of-range integer conversion from JSON.
  JsonPrecisionError
  /// Typed row or `@json.FromJson` decoding error.
  DecodeError
  /// Custom lattice or function violated engine invariants.
  InvalidLatticeResult
  /// One of the 6 Wasm32 memory/iteration hard budgets was exceeded.
  ResourceLimitExceeded
  /// Engine is locked after a runtime error; call `clear_derived()` or `reset()`.
  EngineAborted
  /// `explain()` was called on an engine constructed without `enable_provenance=true`.
  ProvenanceDisabled
}

///|
/// Source span in a Datalog program or bounded JSON excerpt.
///
/// - `offset` and `length` are UTF-16 code-unit offsets (matching `StringView`).
/// - `line` and `column` are 1-based Unicode codepoint positions.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) struct Span {
  offset : Int32
  length : Int32
  line : Int32
  column : Int32
}

///|
/// Structured error raised by all `latticelog` APIs.
///
/// Read-only `pub suberror` preserves SemVer compatibility while remaining
/// matchable and serializable to JSON via `Json(err)`.
#derive(Eq, @debug.Debug, @json.ToJson)
pub suberror DatalogError {
  DatalogError(
    kind~ : ErrorKind,
    code~ : String,
    message~ : String,
    span~ : Span?,
    source~ : String?,
    hint~ : String?,
  )
}

///|
/// Returns the error category.
pub fn DatalogError::kind(self : DatalogError) -> ErrorKind {
  let DatalogError(kind~, ..) = self
  kind
}

///|
/// Returns the stable diagnostic code (e.g. `"E001"`, `"E006"`).
pub fn DatalogError::code(self : DatalogError) -> String {
  let DatalogError(code~, ..) = self
  code
}

///|
/// Returns the human-readable error message.
pub fn DatalogError::message(self : DatalogError) -> String {
  let DatalogError(message~, ..) = self
  message
}

///|
/// Returns the optional source span.
pub fn DatalogError::span(self : DatalogError) -> Span? {
  let DatalogError(span~, ..) = self
  span
}

///|
/// Returns the optional source snippet (bounded for large JSON inputs).
pub fn DatalogError::source(self : DatalogError) -> String? {
  let DatalogError(source~, ..) = self
  source
}

///|
/// Returns the optional actionable fix suggestion.
pub fn DatalogError::hint(self : DatalogError) -> String? {
  let DatalogError(hint~, ..) = self
  hint
}

///|
fn default_code(kind : ErrorKind) -> String {
  match kind {
    Syntax => "E001"
    UnboundVariable => "E002"
    StratificationCycle => "E003"
    TypeMismatch => "E004"
    UnknownRelation => "E005"
    NonMonotoneLatticeRead => "E006"
    UnknownLattice => "E007"
    UnknownFunction => "E008"
    DuplicateDeclaration => "E009"
    DivisionByZero => "E010"
    IntegerOverflow => "E011"
    FloatNonFinite => "E012"
    InvalidJson => "E013"
    JsonPrecisionError => "E014"
    DecodeError => "E015"
    InvalidLatticeResult => "E016"
    ResourceLimitExceeded => "E017"
    EngineAborted => "E018"
    ProvenanceDisabled => "E019"
  }
}

///|
/// Constructs a `DatalogError` with a standard diagnostic code.
pub fn DatalogError::make(
  kind : ErrorKind,
  message : String,
  span? : Span,
  source? : String,
  hint? : String,
) -> DatalogError {
  DatalogError(kind~, code=default_code(kind), message~, span~, source~, hint~)
}

///|
/// Constructs an error for custom function or lattice callbacks.
pub fn DatalogError::type_mismatch(
  message : String,
  hint? : String,
) -> DatalogError {
  DatalogError::make(TypeMismatch, message, hint?)
}

///|
/// Constructs a division-by-zero runtime error.
pub fn DatalogError::division_by_zero(message : String) -> DatalogError {
  DatalogError::make(
    DivisionByZero,
    message,
    hint="Guard divisor with `d != 0` or `d != 0.0` in the rule body.",
  )
}

///|
/// Constructs a checked integer overflow error.
pub fn DatalogError::integer_overflow(message : String) -> DatalogError {
  DatalogError::make(
    IntegerOverflow,
    message,
    hint="Checked Int64 arithmetic aborted to protect lattice monotonicity; call `clear_derived()` to recover after removing bad facts.",
  )
}

///|
/// Constructs a non-finite floating-point error (`NaN` or `±Infinity`).
pub fn DatalogError::float_non_finite(message : String) -> DatalogError {
  DatalogError::make(
    FloatNonFinite,
    message,
    hint="Ensure all floating-point inputs and intermediate results remain finite.",
  )
}

///|
/// Constructs a resource-limit error when one of the Wasm32 budgets trips.
pub fn DatalogError::resource_limit(
  budget_name : String,
  limit : Int32,
) -> DatalogError {
  DatalogError::make(
    ResourceLimitExceeded,
    "Resource budget `\{budget_name}` exceeded (limit=\{limit})",
    hint="Raise `EngineConfig::\{budget_name}` or check rules for non-terminating arithmetic recursion.",
  )
}

///|
/// Constructs a resource-limit error for 64-bit budgets (e.g. `max_join_steps`).
pub fn DatalogError::resource_limit_i64(
  budget_name : String,
  limit : Int64,
) -> DatalogError {
  DatalogError::make(
    ResourceLimitExceeded,
    "Resource budget `\{budget_name}` exceeded (limit=\{limit})",
    hint="Raise `EngineConfig::\{budget_name}` via `with_max_join_steps` or tighten join predicates.",
  )
}

///|
/// Constructs an aborted-engine error when calling `run()` after a runtime error.
pub fn DatalogError::engine_aborted() -> DatalogError {
  DatalogError::make(
    EngineAborted,
    "Engine is in aborted state after a runtime error",
    hint="Call `engine.clear_derived()` to clear derived tables while keeping EDB facts, or `engine.reset()` for a full reset.",
  )
}

///|
fn extract_line_info(
  src : String,
  target_line : Int32,
) -> (Int32, Int32, String)? {
  let mut line_no = 1
  let mut start = 0
  let n = src.length()
  let mut i = 0
  while i <= n {
    let at_end = i == n
    let is_lf = !at_end && src.unsafe_get(i) == '\n'
    let is_cr = !at_end && src.unsafe_get(i) == '\r'
    if at_end || is_lf || is_cr {
      if line_no == target_line {
        return Some((start, i, src.clamped_view(start~, end=i).to_owned()))
      }
      if is_cr && i + 1 < n && src.unsafe_get(i + 1) == '\n' {
        i += 1
      }
      line_no += 1
      start = i + 1
    }
    i += 1
  }
  None
}

///|
fn utf16_step(s : String, i : Int32, end : Int32) -> Int32 {
  let u = s.unsafe_get(i)
  if u >= 0xD800 && u <= 0xDBFF && i + 1 < end {
    let lo = s.unsafe_get(i + 1)
    if lo >= 0xDC00 && lo <= 0xDFFF {
      return 2
    }
  }
  1
}

///|
/// Formats a human- and LLM-friendly diagnostic message with source line,
/// tab/non-BMP/multiline-safe `^~~~` caret underline, and actionable hint.
pub fn DatalogError::format_diagnostic(self : DatalogError) -> String {
  let buf = StringBuilder()
  let DatalogError(code~, message~, span~, source~, hint~, ..) = self
  buf.write_string("error[")
  buf.write_string(code)
  buf.write_string("]: ")
  buf.write_string(message)
  match span {
    Some(sp) => {
      buf.write_string("\n  --> line ")
      buf.write_string(sp.line.to_string())
      buf.write_string(", column ")
      buf.write_string(sp.column.to_string())
      match source {
        Some(src) =>
          match extract_line_info(src, sp.line) {
            Some((line_start, line_end, line_text)) => {
              let lnum = sp.line.to_string()
              let pad = String::make(lnum.length(), ' ')
              buf.write_char('\n')
              buf.write_string(pad)
              buf.write_string(" |\n")
              buf.write_string(lnum)
              buf.write_string(" | ")
              buf.write_string(line_text)
              let line_len = line_text.length()
              let target_col = if sp.column > 1 { sp.column - 1 } else { 0 }
              // Guard against huge column offsets on bounded JSON excerpts (avoid multi-MB space padding)
              if sp.offset >= line_start &&
                sp.offset <= line_end &&
                target_col <= line_len + 1 {
                buf.write_char('\n')
                buf.write_string(pad)
                buf.write_string(" | ")
                let mut li = 0
                let mut cp_seen = 0
                while cp_seen < target_col && li < line_len {
                  if line_text.unsafe_get(li) == '\t' {
                    buf.write_char('\t')
                  } else {
                    buf.write_char(' ')
                  }
                  li += utf16_step(line_text, li, line_len)
                  cp_seen += 1
                }
                while cp_seen < target_col {
                  buf.write_char(' ')
                  cp_seen += 1
                }
                let raw_end = sp.offset + sp.length
                let span_end = if raw_end > line_end {
                  line_end
                } else if raw_end < sp.offset {
                  sp.offset
                } else {
                  raw_end
                }
                let mut caret_cps = 0
                let mut si = sp.offset
                while si < span_end {
                  si += utf16_step(src, si, span_end)
                  caret_cps += 1
                }
                buf.write_char('^')
                let tildes = if caret_cps > 1 { caret_cps - 1 } else { 0 }
                let capped = if tildes > 40 { 40 } else { tildes }
                for _k = 0; _k < capped; _k = _k + 1 {
                  buf.write_char('~')
                }
              }
            }
            None => {
              buf.write_string("\n  | ")
              buf.write_string(src)
            }
          }
        None => ()
      }
    }
    None => ()
  }
  match hint {
    Some(h) => {
      buf.write_string("\n  = hint: ")
      buf.write_string(h)
    }
    None => ()
  }
  buf.to_string()
}

///|
pub impl Show for DatalogError with fn output(self, logger) {
  logger.write_string(self.format_diagnostic())
}

///|
/// Computes a simple Levenshtein edit distance for `"did you mean ..."` hints.
fn edit_distance(a : String, b : String) -> Int32 {
  let n = a.length()
  let m = b.length()
  if n == 0 {
    return m
  }
  if m == 0 {
    return n
  }
  let prev : Array[Int32] = Array::make(m + 1, 0)
  let curr : Array[Int32] = Array::make(m + 1, 0)
  for j = 0; j <= m; j = j + 1 {
    prev[j] = j
  }
  for i = 1; i <= n; i = i + 1 {
    curr[0] = i
    let ca = a.unsafe_get(i - 1)
    for j = 1; j <= m; j = j + 1 {
      let cost = if ca == b.unsafe_get(j - 1) { 0 } else { 1 }
      let del = prev[j] + 1
      let ins = curr[j - 1] + 1
      let sub = prev[j - 1] + cost
      let mut best = del
      if ins < best {
        best = ins
      }
      if sub < best {
        best = sub
      }
      curr[j] = best
    }
    for j = 0; j <= m; j = j + 1 {
      prev[j] = curr[j]
    }
  }
  prev[m]
}

///|
/// Finds the closest candidate name within edit distance <= 2 for diagnostics.
fn suggest_closest(target : String, candidates : ArrayView[String]) -> String? {
  let mut best_name : String? = None
  let mut best_dist = 3
  for c in candidates {
    if c.length() == 0 {
      continue
    }
    let d = edit_distance(target, c)
    if d < best_dist {
      best_dist = d
      best_name = Some(c)
    }
  }
  best_name
}
