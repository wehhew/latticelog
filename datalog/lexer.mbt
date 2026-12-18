///|
#derive(Eq)
priv enum TokenKind {
  // Keywords
  KwRel
  KwLat
  KwNot
  KwLet
  KwAgg
  KwOver
  KwIn
  KwSet
  KwTrue
  KwFalse
  KwTop
  KwIntervalEmpty
  // Identifiers & literals
  Ident(String)
  IntLit(Int64)
  MinIntMagnitude // 9223372036854775808, legal only immediately after unary '-'
  FloatLit(Double)
  StrLit(String)
  // Punctuation
  LParen
  RParen
  LBracket
  RBracket
  Comma
  Semicolon
  Colon
  ColonDash // :-
  Dot
  Eq // =
  // Operators
  EqEq // ==
  BangEq // !=
  Lt // <
  Le // <=
  Gt // >
  Ge // >=
  Plus
  Minus
  Star
  Slash
  Percent
  Bang // !
  AmpAmp // &&
  PipePipe // ||
  Eof
}

///|
priv struct Token {
  kind : TokenKind
  span : Span
}

///|
priv struct Lexer {
  src : String
  len : Int32
  mut pos : Int32
  mut line : Int32
  mut col : Int32
}

///|
fn new_lexer(src : String) -> Lexer {
  { src, len: src.length(), pos: 0, line: 1, col: 1, }
}

///|
fn Lexer::eof(self : Lexer) -> Bool {
  self.pos >= self.len
}

///|
fn Lexer::peek_u16(self : Lexer) -> UInt16 {
  self.src.unsafe_get(self.pos)
}

///|
fn Lexer::peek_u16_at(self : Lexer, delta : Int32) -> UInt16? {
  let idx = self.pos + delta
  if idx < self.len {
    Some(self.src.unsafe_get(idx))
  } else {
    None
  }
}

///|
fn Lexer::advance_ascii(self : Lexer) -> UInt16 {
  let u = self.src.unsafe_get(self.pos)
  self.pos += 1
  if u == '\n' {
    self.line += 1
    self.col = 1
  } else {
    self.col += 1
  }
  u
}

///|
fn Lexer::advance_char(self : Lexer) -> Unit {
  let u = self.src.unsafe_get(self.pos)
  self.pos += 1
  if u == '\r' {
    if self.pos < self.len && self.src.unsafe_get(self.pos) == '\n' {
      self.pos += 1
    }
    self.line += 1
    self.col = 1
  } else if u == '\n' {
    self.line += 1
    self.col = 1
  } else if u >= 0xD800 && u <= 0xDBFF && self.pos < self.len {
    let low = self.src.unsafe_get(self.pos)
    if low >= 0xDC00 && low <= 0xDFFF {
      self.pos += 1
    }
    self.col += 1
  } else {
    self.col += 1
  }
}

///|
fn is_ident_start(u : UInt16) -> Bool {
  (u >= 'a' && u <= 'z') || (u >= 'A' && u <= 'Z') || u == '_'
}

///|
fn is_ident_cont(u : UInt16) -> Bool {
  is_ident_start(u) || (u >= '0' && u <= '9')
}

///|
fn is_digit(u : UInt16) -> Bool {
  u >= '0' && u <= '9'
}

///|
fn Lexer::skip_ws_and_comments(self : Lexer) -> Unit raise DatalogError {
  while !self.eof() {
    let u = self.peek_u16()
    if u == ' ' || u == '\t' {
      ignore(self.advance_ascii())
    } else if u == '\r' || u == '\n' {
      self.advance_char()
    } else if u == '/' && self.peek_u16_at(1) == Some('/') {
      while !self.eof() && self.peek_u16() != '\n' && self.peek_u16() != '\r' {
        self.advance_char()
      }
    } else if u == '/' && self.peek_u16_at(1) == Some('*') {
      let start_pos = self.pos
      let start_line = self.line
      let start_col = self.col
      ignore(self.advance_ascii())
      ignore(self.advance_ascii())
      let mut closed = false
      while !self.eof() {
        if self.peek_u16() == '*' && self.peek_u16_at(1) == Some('/') {
          ignore(self.advance_ascii())
          ignore(self.advance_ascii())
          closed = true
          break
        }
        self.advance_char()
      }
      if !closed {
        raise DatalogError::make(
          Syntax,
          "unterminated block comment",
          span={
            offset: start_pos,
            length: 2,
            line: start_line,
            column: start_col,
          },
          source=self.src,
          hint="close the block comment with `*/`",
        )
      }
    } else {
      break
    }
  }
}

///|
fn hex_val(u : UInt16) -> Int32? {
  if u >= '0' && u <= '9' {
    Some((u - '0').to_int())
  } else if u >= 'a' && u <= 'f' {
    Some((u - 'a').to_int() + 10)
  } else if u >= 'A' && u <= 'F' {
    Some((u - 'A').to_int() + 10)
  } else {
    None
  }
}

///|
fn Lexer::lex_string(self : Lexer) -> Token raise DatalogError {
  let start_pos = self.pos
  let start_line = self.line
  let start_col = self.col
  ignore(self.advance_ascii()) // opening '"'
  let buf = StringBuilder()
  while !self.eof() {
    let u = self.peek_u16()
    if u == '"' {
      ignore(self.advance_ascii())
      let sp : Span = {
        offset: start_pos,
        length: self.pos - start_pos,
        line: start_line,
        column: start_col,
      }
      return { kind: StrLit(buf.to_string()), span: sp, }
    }
    if u == '\n' || u == '\r' {
      raise DatalogError::make(
        Syntax,
        "unterminated string literal",
        span={
          offset: start_pos,
          length: self.pos - start_pos,
          line: start_line,
          column: start_col,
        },
        source=self.src,
        hint="close the string literal with `\"` or escape newlines as `\\n`",
      )
    }
    if u == '\\' {
      let esc_pos = self.pos
      let esc_line = self.line
      let esc_col = self.col
      ignore(self.advance_ascii())
      if self.eof() {
        raise DatalogError::make(
          Syntax,
          "unterminated escape sequence in string literal",
          span={ offset: esc_pos, length: 1, line: esc_line, column: esc_col, },
          source=self.src,
        )
      }
      let e_u16 = self.peek_u16()
      match e_u16 {
        '"' => {
          ignore(self.advance_ascii())
          buf.write_char('"')
        }
        '\\' => {
          ignore(self.advance_ascii())
          buf.write_char('\\')
        }
        'n' => {
          ignore(self.advance_ascii())
          buf.write_char('\n')
        }
        'r' => {
          ignore(self.advance_ascii())
          buf.write_char('\r')
        }
        't' => {
          ignore(self.advance_ascii())
          buf.write_char('\t')
        }
        '0' => {
          ignore(self.advance_ascii())
          buf.write_char('\u{0000}')
        }
        'u' => {
          ignore(self.advance_ascii())
          let read_hex4 = fn() -> Int32 raise DatalogError {
            let mut v = 0
            for _i = 0; _i < 4; _i = _i + 1 {
              if self.eof() {
                raise DatalogError::make(
                  Syntax,
                  "incomplete \\uXXXX escape in string literal",
                  span={
                    offset: esc_pos,
                    length: self.pos - esc_pos,
                    line: esc_line,
                    column: esc_col,
                  },
                  source=self.src,
                )
              }
              match hex_val(self.advance_ascii()) {
                Some(d) => v = (v << 4) | d
                None =>
                  raise DatalogError::make(
                    Syntax,
                    "invalid hex digit in \\uXXXX escape",
                    span={
                      offset: esc_pos,
                      length: self.pos - esc_pos,
                      line: esc_line,
                      column: esc_col,
                    },
                    source=self.src,
                  )
              }
            }
            v
          }
          let code = read_hex4()
          if code >= 0xD800 && code <= 0xDBFF {
            // High surrogate: require immediate \uDC00..\uDFFF low surrogate
            if self.pos + 2 > self.len ||
              self.peek_u16() != '\\' ||
              self.peek_u16_at(1) != Some('u') {
              raise DatalogError::make(
                Syntax,
                "unpaired high surrogate in \\u escape",
                span={
                  offset: esc_pos,
                  length: self.pos - esc_pos,
                  line: esc_line,
                  column: esc_col,
                },
                source=self.src,
              )
            }
            ignore(self.advance_ascii())
            ignore(self.advance_ascii())
            let low = read_hex4()
            if low < 0xDC00 || low > 0xDFFF {
              raise DatalogError::make(
                Syntax,
                "invalid low surrogate in \\u escape pair",
                span={
                  offset: esc_pos,
                  length: self.pos - esc_pos,
                  line: esc_line,
                  column: esc_col,
                },
                source=self.src,
              )
            }
            let cp = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            buf.write_char(Int32::to_char(cp).unwrap())
          } else {
            match Int32::to_char(code) {
              Some(ch) => buf.write_char(ch)
              None =>
                raise DatalogError::make(
                  Syntax,
                  "invalid Unicode scalar value in \\u escape",
                  span={
                    offset: esc_pos,
                    length: self.pos - esc_pos,
                    line: esc_line,
                    column: esc_col,
                  },
                  source=self.src,
                )
            }
          }
        }
        _ => {
          self.advance_char()
          raise DatalogError::make(
            Syntax,
            "unknown string escape sequence",
            span={
              offset: esc_pos,
              length: self.pos - esc_pos,
              line: esc_line,
              column: esc_col,
            },
            source=self.src,
            hint="supported escapes are \\\", \\\\, \\n, \\r, \\t, \\0, \\uXXXX",
          )
        }
      }
    } else {
      // Preserve full Unicode scalar value / surrogate pairs
      let p0 = self.pos
      self.advance_char()
      buf.write_stringview(self.src.clamped_view(start=p0, end=self.pos))
    }
  }
  raise DatalogError::make(
    Syntax,
    "unterminated string literal at end of input",
    span={
      offset: start_pos,
      length: self.pos - start_pos,
      line: start_line,
      column: start_col,
    },
    source=self.src,
  )
}

///|
fn Lexer::lex_number(self : Lexer) -> Token raise DatalogError {
  let start_pos = self.pos
  let start_line = self.line
  let start_col = self.col
  while !self.eof() && is_digit(self.peek_u16()) {
    ignore(self.advance_ascii())
  }
  let mut is_float = false
  // Only treat '.' as decimal point when followed by a digit (so `1.` is int + statement dot!)
  if !self.eof() && self.peek_u16() == '.' {
    match self.peek_u16_at(1) {
      Some(d) if is_digit(d) => {
        is_float = true
        ignore(self.advance_ascii())
        while !self.eof() && is_digit(self.peek_u16()) {
          ignore(self.advance_ascii())
        }
      }
      _ => ()
    }
  }
  if !self.eof() && (self.peek_u16() == 'e' || self.peek_u16() == 'E') {
    is_float = true
    ignore(self.advance_ascii())
    if !self.eof() && (self.peek_u16() == '+' || self.peek_u16() == '-') {
      ignore(self.advance_ascii())
    }
    let exp_start = self.pos
    while !self.eof() && is_digit(self.peek_u16()) {
      ignore(self.advance_ascii())
    }
    if self.pos == exp_start {
      raise DatalogError::make(
        Syntax,
        "expected exponent digits in floating-point literal",
        span={
          offset: start_pos,
          length: self.pos - start_pos,
          line: start_line,
          column: start_col,
        },
        source=self.src,
      )
    }
  }
  let sv = self.src.clamped_view(start=start_pos, end=self.pos)
  let sp : Span = {
    offset: start_pos,
    length: self.pos - start_pos,
    line: start_line,
    column: start_col,
  }
  if is_float {
    let parsed = @string.parse_double(sv) catch {
      _ =>
        raise DatalogError::make(
          Syntax,
          "invalid floating-point literal `\{sv}`",
          span=sp,
          source=self.src,
        )
    }
    let c = canon_float(parsed) catch {
      _ =>
        raise DatalogError::make(
          FloatNonFinite,
          "floating-point literal `\{sv}` is not finite",
          span=sp,
          source=self.src,
        )
    }
    { kind: FloatLit(c), span: sp, }
  } else {
    let mut nz_pos = start_pos
    while nz_pos + 1 < self.pos && self.src.unsafe_get(nz_pos) == '0' {
      nz_pos += 1
    }
    let trimmed = self.src.clamped_view(start=nz_pos, end=self.pos)
    if trimmed == "9223372036854775808" {
      return { kind: MinIntMagnitude, span: sp, }
    }
    let parsed = @string.parse_int64(trimmed, radix=10) catch {
      _ =>
        raise DatalogError::make(
          IntegerOverflow,
          "integer literal `\{sv}` overflows signed 64-bit integer range",
          span=sp,
          source=self.src,
          hint="integers must fit within Int64 [-9223372036854775808, 9223372036854775807]",
        )
    }
    { kind: IntLit(parsed), span: sp, }
  }
}

///|
fn Lexer::lex_ident_or_kw(self : Lexer) -> Token {
  let start_pos = self.pos
  let start_line = self.line
  let start_col = self.col
  while !self.eof() && is_ident_cont(self.peek_u16()) {
    ignore(self.advance_ascii())
  }
  let text = self.src.clamped_view(start=start_pos, end=self.pos).to_owned()
  let sp : Span = {
    offset: start_pos,
    length: self.pos - start_pos,
    line: start_line,
    column: start_col,
  }
  let kind = match text {
    "rel" => KwRel
    "lat" => KwLat
    "not" => KwNot
    "let" => KwLet
    "agg" => KwAgg
    "over" => KwOver
    "in" => KwIn
    "set" => KwSet
    "true" => KwTrue
    "false" => KwFalse
    "Top" => KwTop
    "IntervalEmpty" => KwIntervalEmpty
    _ => Ident(text)
  }
  { kind, span: sp, }
}

///|
/// Tokenizes a full Datalog source string into a flat token array ending with `Eof`.
fn tokenize(src : String) -> Array[Token] raise DatalogError {
  let lex = new_lexer(src)
  let out : Array[Token] = []
  while true {
    lex.skip_ws_and_comments()
    if lex.eof() {
      out.push({
        kind: Eof,
        span: { offset: lex.pos, length: 0, line: lex.line, column: lex.col, },
      })
      break
    }
    let start_pos = lex.pos
    let start_line = lex.line
    let start_col = lex.col
    let u = lex.peek_u16()
    if u == '"' {
      out.push(lex.lex_string())
    } else if is_digit(u) {
      out.push(lex.lex_number())
    } else if is_ident_start(u) {
      out.push(lex.lex_ident_or_kw())
    } else {
      let next = lex.peek_u16_at(1)
      let two : TokenKind? = match (u, next) {
        (':', Some('-')) => Some(ColonDash)
        ('=', Some('=')) => Some(EqEq)
        ('!', Some('=')) => Some(BangEq)
        ('<', Some('=')) => Some(Le)
        ('>', Some('=')) => Some(Ge)
        ('&', Some('&')) => Some(AmpAmp)
        ('|', Some('|')) => Some(PipePipe)
        _ => None
      }
      match two {
        Some(k) => {
          ignore(lex.advance_ascii())
          ignore(lex.advance_ascii())
          out.push({
            kind: k,
            span: {
              offset: start_pos,
              length: 2,
              line: start_line,
              column: start_col,
            },
          })
        }
        None => {
          let one : TokenKind? = match u {
            '(' => Some(LParen)
            ')' => Some(RParen)
            '[' => Some(LBracket)
            ']' => Some(RBracket)
            ',' => Some(Comma)
            ';' => Some(Semicolon)
            ':' => Some(Colon)
            '.' => Some(Dot)
            '=' => Some(Eq)
            '<' => Some(Lt)
            '>' => Some(Gt)
            '+' => Some(Plus)
            '-' => Some(Minus)
            '*' => Some(Star)
            '/' => Some(Slash)
            '%' => Some(Percent)
            '!' => Some(Bang)
            _ => None
          }
          match one {
            Some(k) => {
              ignore(lex.advance_ascii())
              out.push({
                kind: k,
                span: {
                  offset: start_pos,
                  length: 1,
                  line: start_line,
                  column: start_col,
                },
              })
            }
            None =>
              if u == '~' {
                raise DatalogError::make(
                  Syntax,
                  "operator `~` is not supported in latticelog v0.1",
                  span={
                    offset: start_pos,
                    length: 1,
                    line: start_line,
                    column: start_col,
                  },
                  source=src,
                  hint="use `not Atom(...)` for stratified negation or `!expr` for boolean negation",
                )
              } else if u == '?' {
                raise DatalogError::make(
                  Syntax,
                  "nullable types (`T?`) are not supported in latticelog v0.1",
                  span={
                    offset: start_pos,
                    length: 1,
                    line: start_line,
                    column: start_col,
                  },
                  source=src,
                  hint="relations hold non-null tuples; use a lifted lattice (`Flat<T>`, `Min<Int>`, etc.) for optional/absent values",
                )
              } else {
                lex.advance_char()
                raise DatalogError::make(
                  Syntax,
                  "unexpected character in Datalog source",
                  span={
                    offset: start_pos,
                    length: lex.pos - start_pos,
                    line: start_line,
                    column: start_col,
                  },
                  source=src,
                )
              }
          }
        }
      }
    }
  }
  out
}
