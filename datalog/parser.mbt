///|
priv struct Parser {
  tokens : Array[Token]
  src : String
  mut pos : Int32
  mut depth : Int32
}

///|
const MAX_PARSE_DEPTH : Int32 = 256

///|
fn new_parser(tokens : Array[Token], src : String) -> Parser {
  { tokens, src, pos: 0, depth: 0, }
}

///|
fn Parser::peek(self : Parser) -> Token {
  self.tokens[self.pos]
}

///|
fn Parser::peek_at(self : Parser, delta : Int32) -> Token {
  let idx = self.pos + delta
  if idx < self.tokens.length() {
    self.tokens[idx]
  } else {
    self.tokens[self.tokens.length() - 1]
  }
}

///|
fn Parser::bump(self : Parser) -> Token {
  let tok = self.tokens[self.pos]
  if self.pos + 1 < self.tokens.length() {
    self.pos += 1
  }
  tok
}

///|
fn Parser::syntax_err(
  self : Parser,
  msg : String,
  sp : Span,
  hint? : String,
) -> DatalogError {
  DatalogError::make(Syntax, msg, span=sp, source=self.src, hint?)
}

///|
fn merge_span(a : Span, b : Span) -> Span {
  let end = b.offset + b.length
  let len = if end > a.offset { end - a.offset } else { a.length }
  { offset: a.offset, length: len, line: a.line, column: a.column, }
}

///|
fn Parser::expect(
  self : Parser,
  expected : TokenKind,
  desc : String,
) -> Token raise DatalogError {
  let tok = self.peek()
  if tok.kind == expected {
    self.bump()
  } else {
    raise self.syntax_err("expected \{desc}", tok.span)
  }
}

///|
fn Parser::expect_ident(
  self : Parser,
  desc : String,
) -> (String, Span) raise DatalogError {
  let tok = self.peek()
  match tok.kind {
    Ident(name) => {
      ignore(self.bump())
      (name, tok.span)
    }
    _ => raise self.syntax_err("expected \{desc}", tok.span)
  }
}

///|
fn Parser::parse_col_type(self : Parser) -> ColType raise DatalogError {
  let tok = self.peek()
  match tok.kind {
    Ident(name) => {
      ignore(self.bump())
      match name {
        "Int" => Int
        "Float" => Float
        "Bool" => Bool
        "Str" => Str
        "Set" => Set
        "Interval" => Interval
        "Any" => Any
        _ => {
          let alias_target = match name {
            "String" => "Str"
            "Boolean" => "Bool"
            "Int64" => "Int"
            _ => ""
          }
          let hint = if alias_target != "" {
            "use `\{alias_target}` instead of `\{name}`"
          } else {
            "valid column types are Int, Float, Bool, Str, Set, Interval, Any"
          }
          raise self.syntax_err(
            "unknown column type `\{name}`",
            tok.span,
            hint~,
          )
        }
      }
    }
    _ =>
      raise self.syntax_err(
        "expected column type",
        tok.span,
        hint="valid column types are Int, Float, Bool, Str, Set, Interval, Any",
      )
  }
}

///|
fn Parser::parse_lattice_kind(self : Parser) -> LatticeKind raise DatalogError {
  let tok = self.peek()
  match tok.kind {
    Ident(name) => {
      ignore(self.bump())
      match name {
        "Min" | "Max" => {
          ignore(self.expect(Lt, "`<` after `\{name}`"))
          let inner = self.parse_col_type()
          ignore(self.expect(Gt, "`>` after `\{name}<...>`"))
          match (name, inner) {
            ("Min", Int) => MinInt
            ("Min", Float) => MinFloat
            ("Max", Int) => MaxInt
            ("Max", Float) => MaxFloat
            _ =>
              raise self.syntax_err(
                "`\{name}` lattice only supports `Int` or `Float`",
                tok.span,
                hint="use `\{name}<Int>` or `\{name}<Float>`",
              )
          }
        }
        "Flat" => {
          ignore(self.expect(Lt, "`<` after `Flat`"))
          let inner = self.parse_col_type()
          ignore(self.expect(Gt, "`>` after `Flat<...>`"))
          Flat(inner)
        }
        "BoolOr" => BoolOr
        "BoolAnd" => BoolAnd
        "SetUnion" => SetUnion
        "Interval" => Interval
        _ => Custom(name)
      }
    }
    _ =>
      raise self.syntax_err(
        "expected lattice type",
        tok.span,
        hint="use Min<Int>, Max<Int>, Min<Float>, Max<Float>, BoolOr, BoolAnd, SetUnion, Flat<T>, Interval, or a registered custom lattice name",
      )
  }
}

///|
fn Parser::parse_col_spec(
  self : Parser,
  idx : Int32,
) -> ColSpec raise DatalogError {
  // Supports either `name: Type` or unnamed `Type`
  if self.peek_at(1).kind == Colon {
    let (name, name_sp) = self.expect_ident("column name")
    if name == "_" {
      raise self.syntax_err("`_` cannot be used as a column name", name_sp)
    }
    ignore(self.bump()) // ':'
    let ty = self.parse_col_type()
    { name, ty, }
  } else {
    let ty = self.parse_col_type()
    { name: "_\{idx}", ty, }
  }
}

///|
fn Parser::parse_rel_decl(self : Parser) -> Stmt raise DatalogError {
  let kw = self.bump() // 'rel'
  let (name, name_sp) = self.expect_ident("relation name")
  if name == "_" {
    raise self.syntax_err("`_` cannot be used as a relation name", name_sp)
  }
  ignore(self.expect(LParen, "`(` after relation name"))
  let cols : Array[ColSpec] = []
  if self.peek().kind != RParen {
    while true {
      if self.peek().kind == Semicolon {
        raise self.syntax_err(
          "`;` is not allowed in `rel` declaration",
          self.peek().span,
          hint="use `lat Name(keys...; val: Lattice)` to declare a lattice relation",
        )
      }
      cols.push(self.parse_col_spec(cols.length()))
      if self.peek().kind == Comma {
        ignore(self.bump())
        if self.peek().kind == RParen {
          break
        }
      } else {
        break
      }
    }
  }
  ignore(self.expect(RParen, "`)` after relation columns"))
  let dot = self.expect(Dot, "`.` at end of relation declaration")
  Rel({ name, name_span: name_sp, cols, span: merge_span(kw.span, dot.span), })
}

///|
fn Parser::parse_lat_decl(self : Parser) -> Stmt raise DatalogError {
  let kw = self.bump() // 'lat'
  let (name, name_sp) = self.expect_ident("lattice relation name")
  if name == "_" {
    raise self.syntax_err("`_` cannot be used as a relation name", name_sp)
  }
  ignore(self.expect(LParen, "`(` after lattice relation name"))
  let key_cols : Array[ColSpec] = []
  if self.peek().kind != Semicolon {
    while true {
      if self.peek().kind == RParen {
        raise self.syntax_err(
          "missing `;` separating key columns from lattice value column in `lat` declaration",
          self.peek().span,
          hint="example: `lat Dist(src: Str, dst: Str; cost: Min<Int>).` or 0-key `lat Alert(; flag: BoolOr).`",
        )
      }
      key_cols.push(self.parse_col_spec(key_cols.length()))
      if self.peek().kind == Comma {
        ignore(self.bump())
      } else {
        break
      }
    }
  }
  ignore(
    self.expect(Semicolon, "`;` separating key columns from lattice column"),
  )
  let mut val_name = "value"
  if self.peek_at(1).kind == Colon {
    let (vn, vn_sp) = self.expect_ident("lattice value column name")
    if vn == "_" {
      raise self.syntax_err("`_` cannot be used as a column name", vn_sp)
    }
    val_name = vn
    ignore(self.bump()) // ':'
  }
  let lattice = self.parse_lattice_kind()
  if self.peek().kind == Comma {
    raise self.syntax_err(
      "lattice declarations support exactly one value column after `;`",
      self.peek().span,
    )
  }
  ignore(self.expect(RParen, "`)` after lattice column"))
  let dot = self.expect(Dot, "`.` at end of lattice declaration")
  Lat({
    name,
    name_span: name_sp,
    key_cols,
    val_name,
    lattice,
    span: merge_span(kw.span, dot.span),
  })
}

///|
fn max_i32(a : Int32, b : Int32) -> Int32 {
  if a >= b {
    a
  } else {
    b
  }
}

///|
fn Parser::check_expr_depth(
  self : Parser,
  height : Int32,
  sp : Span,
) -> Unit raise DatalogError {
  if self.depth + height > MAX_PARSE_DEPTH {
    raise self.syntax_err(
      "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
      sp,
    )
  }
}

///|
fn Parser::parse_expr_h(self : Parser) -> (Expr, Int32) raise DatalogError {
  if self.depth >= MAX_PARSE_DEPTH {
    raise self.syntax_err(
      "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
      self.peek().span,
    )
  }
  self.depth += 1
  let res = self.parse_binop_h(1)
  self.depth -= 1
  res
}

///|
fn Parser::parse_expr(self : Parser) -> Expr raise DatalogError {
  self.parse_expr_h().0
}

///|
/// Closure-free Pratt precedence climbing loop.
///
/// Precedence: `||` (1) < `&&` (2) < comparisons & `in`/`not in` (3, non-assoc)
/// < `+`/`-` (4) < `*`/`/`/`%` (5).
fn Parser::parse_binop_h(
  self : Parser,
  min_prec : Int32,
) -> (Expr, Int32) raise DatalogError {
  let (init_lhs, init_h) = self.parse_unary_h()
  let mut lhs = init_lhs
  let mut lhs_h = init_h
  let mut seen_cmp = false
  while true {
    let mut prec = 0
    let mut bop : BinOp = Or
    match self.peek().kind {
      PipePipe => {
        bop = Or
        prec = 1
      }
      AmpAmp => {
        bop = And
        prec = 2
      }
      EqEq => {
        bop = Eq
        prec = 3
      }
      BangEq => {
        bop = Ne
        prec = 3
      }
      Lt => {
        bop = Lt
        prec = 3
      }
      Le => {
        bop = Le
        prec = 3
      }
      Gt => {
        bop = Gt
        prec = 3
      }
      Ge => {
        bop = Ge
        prec = 3
      }
      KwIn => {
        bop = In
        prec = 3
      }
      KwNot =>
        if self.peek_at(1).kind == KwIn {
          bop = NotIn
          prec = 3
        }
      Plus => {
        bop = Add
        prec = 4
      }
      Minus => {
        bop = Sub
        prec = 4
      }
      Star => {
        bop = Mul
        prec = 5
      }
      Slash => {
        bop = Div
        prec = 5
      }
      Percent => {
        bop = Mod
        prec = 5
      }
      Eq =>
        raise self.syntax_err(
          "unexpected `=` in expression",
          self.peek().span,
          hint="use `==` for equality, or `let x = ...` to bind",
        )
      _ => ()
    }
    if prec < min_prec {
      break
    }
    if prec == 3 && seen_cmp {
      raise self.syntax_err(
        "chained comparison operators are not allowed",
        self.peek().span,
      )
    }
    let op_sp = self.peek().span
    if bop is NotIn {
      ignore(self.bump()) // consume `not` in `not in`
    }
    ignore(self.bump())
    self.check_expr_depth(lhs_h + 1, op_sp)
    let (rhs, rhs_h) = if prec == 5 {
      self.parse_unary_h()
    } else {
      self.parse_binop_h(prec + 1)
    }
    let next_h = max_i32(lhs_h, rhs_h) + 1
    self.check_expr_depth(next_h, op_sp)
    lhs = Binary(bop, lhs, rhs, merge_span(lhs.span(), rhs.span()))
    lhs_h = next_h
    seen_cmp = prec == 3
  }
  (lhs, lhs_h)
}

///|
fn Parser::wrap_unaries(
  self : Parser,
  op_toks : Array[Int32],
  base : Expr,
) -> Expr {
  let mut expr = base
  for i = op_toks.length() - 1; i >= 0; i = i - 1 {
    let tok = self.tokens[op_toks[i]]
    let uop : UnOp = if tok.kind == Minus { Neg } else { Not }
    expr = Unary(uop, expr, merge_span(tok.span, expr.span()))
  }
  expr
}

///|
fn Parser::min_int_overflow_err(self : Parser, sp : Span) -> DatalogError {
  DatalogError::make(
    IntegerOverflow,
    "integer literal `9223372036854775808` overflows signed 64-bit integer range",
    span=sp,
    source=self.src,
    hint="maximum positive Int64 is 9223372036854775807",
  )
}

///|
fn Parser::parse_expr_list(
  self : Parser,
  end_tok : TokenKind,
  end_desc : String,
) -> (Array[Expr], Int32, Span) raise DatalogError {
  let items : Array[Expr] = []
  let mut max_child_h = -1
  if self.peek().kind != end_tok {
    while true {
      let (e, eh) = self.parse_expr_h()
      items.push(e)
      if eh > max_child_h {
        max_child_h = eh
      }
      if self.peek().kind == Comma {
        ignore(self.bump())
        if self.peek().kind == end_tok {
          break
        }
      } else {
        break
      }
    }
  }
  let end_t = self.expect(end_tok, end_desc)
  (items, max_child_h, end_t.span)
}

///|
fn Parser::parse_unary_h(self : Parser) -> (Expr, Int32) raise DatalogError {
  let op_toks : Array[Int32] = []
  while true {
    match self.peek().kind {
      Minus => {
        if self.depth + op_toks.length() >= MAX_PARSE_DEPTH {
          raise self.syntax_err(
            "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
            self.peek().span,
          )
        }
        let op_pos = self.pos
        let op = self.bump()
        match self.peek().kind {
          MinIntMagnitude => {
            let lit = self.bump()
            return (
              self.wrap_unaries(
                op_toks,
                LitInt(@int64.MIN_VALUE, merge_span(op.span, lit.span)),
              ),
              op_toks.length(),
            )
          }
          IntLit(v) => {
            let lit = self.bump()
            return (
              self.wrap_unaries(
                op_toks,
                LitInt(-v, merge_span(op.span, lit.span)),
              ),
              op_toks.length(),
            )
          }
          FloatLit(d) => {
            let lit = self.bump()
            return (
              self.wrap_unaries(
                op_toks,
                LitFloat(canon_float(-d), merge_span(op.span, lit.span)),
              ),
              op_toks.length(),
            )
          }
          _ => op_toks.push(op_pos)
        }
      }
      Bang => {
        if self.depth + op_toks.length() >= MAX_PARSE_DEPTH {
          raise self.syntax_err(
            "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
            self.peek().span,
          )
        }
        let op_pos = self.pos
        ignore(self.bump())
        op_toks.push(op_pos)
      }
      KwNot =>
        raise self.syntax_err(
          "`not` cannot be used inside expressions; use `!expr` for boolean negation",
          self.peek().span,
          hint="`not Atom(...)` is reserved exclusively for stratified relation negation",
        )
      _ => break
    }
  }
  self.depth += op_toks.length()
  let (inner, inner_h) = self.parse_primary_h()
  self.depth -= op_toks.length()
  let total_h = inner_h + op_toks.length()
  if op_toks.length() > 0 {
    self.check_expr_depth(total_h, self.tokens[op_toks[0]].span)
  }
  (self.wrap_unaries(op_toks, inner), total_h)
}

///|
fn Parser::parse_primary_h(self : Parser) -> (Expr, Int32) raise DatalogError {
  let tok = self.peek()
  match tok.kind {
    IntLit(v) => {
      ignore(self.bump())
      (LitInt(v, tok.span), 0)
    }
    MinIntMagnitude => raise self.min_int_overflow_err(tok.span)
    FloatLit(d) => {
      ignore(self.bump())
      (LitFloat(d, tok.span), 0)
    }
    KwTrue => {
      ignore(self.bump())
      (LitBool(true, tok.span), 0)
    }
    KwFalse => {
      ignore(self.bump())
      (LitBool(false, tok.span), 0)
    }
    StrLit(s) => {
      ignore(self.bump())
      (LitStr(s, tok.span), 0)
    }
    KwTop => {
      ignore(self.bump())
      (LitTop(tok.span), 0)
    }
    KwIntervalEmpty => {
      ignore(self.bump())
      (LitIntervalEmpty(tok.span), 0)
    }
    KwSet => {
      ignore(self.bump())
      ignore(self.expect(LBracket, "`[` after `set`"))
      let (elems, max_child_h, rb_sp) = self.parse_expr_list(
        RBracket,
        "`]` closing `set[...]`",
      )
      let h = max_child_h + 1
      self.check_expr_depth(h, tok.span)
      (LitSet(elems, merge_span(tok.span, rb_sp)), h)
    }
    LParen => {
      ignore(self.bump())
      let inner = self.parse_expr_h()
      ignore(self.expect(RParen, "`)` closing parenthesized expression"))
      inner
    }
    Ident(name) => {
      ignore(self.bump())
      if self.peek().kind == LParen {
        ignore(self.bump())
        let (args, max_child_h, rp_sp) = self.parse_expr_list(
          RParen,
          "`)` closing function call `\{name}(...)`",
        )
        let h = max_child_h + 1
        self.check_expr_depth(h, tok.span)
        (Call(name, args, merge_span(tok.span, rp_sp)), h)
      } else {
        (Var(name, tok.span), 0)
      }
    }
    _ => raise self.syntax_err("expected expression", tok.span)
  }
}

///|
fn[T] Parser::parse_atom_generic(
  self : Parser,
  parse_item : () -> T raise DatalogError,
) -> (String, Array[T], T?, Span) raise DatalogError {
  let (rel, name_sp) = self.expect_ident("relation name")
  if rel == "_" {
    raise self.syntax_err("`_` cannot be used as a relation name", name_sp)
  }
  ignore(self.expect(LParen, "`(` after relation name `\{rel}`"))
  let keys : Array[T] = []
  let mut lat_val : T? = None
  if self.peek().kind != RParen {
    if self.peek().kind == Semicolon {
      ignore(self.bump())
      lat_val = Some(parse_item())
    } else {
      while true {
        keys.push(parse_item())
        if self.peek().kind == Comma {
          ignore(self.bump())
        } else if self.peek().kind == Semicolon {
          ignore(self.bump())
          lat_val = Some(parse_item())
          break
        } else {
          break
        }
      }
    }
  }
  let rp = self.expect(RParen, "`)` closing atom `\{rel}(...)`")
  (rel, keys, lat_val, merge_span(name_sp, rp.span))
}

///|
fn Parser::parse_head_atom(self : Parser) -> HeadAtom raise DatalogError {
  let (rel, keys, lat_val, span) = self.parse_atom_generic(() => {
    self.parse_expr()
  })
  { rel, keys, lat_val, span, }
}

///|
fn Parser::body_atom_expr_err(self : Parser, sp : Span) -> DatalogError {
  self.syntax_err(
    "expressions are not allowed in body atoms",
    sp,
    hint="bind with `let v = ...` or use a filter",
  )
}

///|
fn Parser::parse_pattern(self : Parser) -> Pattern raise DatalogError {
  let tok = self.peek()
  let pat : Pattern = match tok.kind {
    Ident("_") => {
      ignore(self.bump())
      Wildcard(tok.span)
    }
    Ident(name) => {
      ignore(self.bump())
      Var(name, tok.span)
    }
    IntLit(v) => {
      ignore(self.bump())
      LitInt(v, tok.span)
    }
    FloatLit(d) => {
      ignore(self.bump())
      LitFloat(d, tok.span)
    }
    MinIntMagnitude => raise self.min_int_overflow_err(tok.span)
    Minus => {
      let op = self.bump()
      match self.peek().kind {
        MinIntMagnitude => {
          let lit = self.bump()
          LitInt(@int64.MIN_VALUE, merge_span(op.span, lit.span))
        }
        IntLit(v) => {
          let lit = self.bump()
          LitInt(-v, merge_span(op.span, lit.span))
        }
        FloatLit(d) => {
          let lit = self.bump()
          LitFloat(canon_float(-d), merge_span(op.span, lit.span))
        }
        Ident(_) | LParen => raise self.body_atom_expr_err(op.span)
        _ =>
          raise self.syntax_err(
            "expected numeric literal after `-` in atom pattern",
            self.peek().span,
          )
      }
    }
    KwTrue => {
      ignore(self.bump())
      LitBool(true, tok.span)
    }
    KwFalse => {
      ignore(self.bump())
      LitBool(false, tok.span)
    }
    StrLit(s) => {
      ignore(self.bump())
      LitStr(s, tok.span)
    }
    KwTop => {
      ignore(self.bump())
      LitTop(tok.span)
    }
    KwIntervalEmpty => {
      ignore(self.bump())
      LitIntervalEmpty(tok.span)
    }
    LParen | Bang | KwSet => raise self.body_atom_expr_err(tok.span)
    _ =>
      raise self.syntax_err(
        "expected variable, `_`, or literal in atom",
        tok.span,
      )
  }
  let next = self.peek()
  let is_expr_cont = match next.kind {
    Plus
    | Minus
    | Star
    | Slash
    | Percent
    | LParen
    | PipePipe
    | AmpAmp
    | EqEq
    | BangEq
    | Lt
    | Le
    | Gt
    | Ge
    | KwIn => true
    KwNot => self.peek_at(1).kind == KwIn
    _ => false
  }
  if is_expr_cont {
    raise self.body_atom_expr_err(next.span)
  }
  pat
}

///|
fn Parser::parse_atom_pat(self : Parser) -> AtomPat raise DatalogError {
  let (rel, keys, lat_val, span) = self.parse_atom_generic(() => {
    self.parse_pattern()
  })
  { rel, keys, lat_val, span, }
}

///|
/// Returns true if the `Ident(...)` starting at `self.pos` contains atom-only
/// syntax (`;` or `_`) at top-level inside its parentheses.
fn Parser::has_atom_only_syntax(self : Parser) -> Bool {
  let mut i = self.pos + 2 // right after `Ident` and `(`
  let mut depth = 1
  while i < self.tokens.length() && depth > 0 {
    match self.tokens[i].kind {
      LParen | LBracket => depth += 1
      RParen | RBracket => depth -= 1
      Semicolon if depth == 1 => return true
      Ident("_") if depth == 1 => return true
      Eof => return false
      _ => ()
    }
    i += 1
  }
  false
}

///|
fn Parser::parse_body_item(self : Parser) -> BodyItem raise DatalogError {
  match self.peek().kind {
    KwNot => {
      let kw = self.bump()
      if self.peek().kind == LParen {
        raise self.syntax_err(
          "`not (...)` is not valid boolean negation; use `!(...)`",
          kw.span,
          hint="`not Atom(...)` is reserved for stratified relation negation",
        )
      }
      let atom = self.parse_atom_pat()
      NegAtom(atom, merge_span(kw.span, atom.span))
    }
    KwLet => {
      let kw = self.bump()
      let (target, target_span) = self.expect_ident("variable name after `let`")
      if target == "_" {
        raise self.syntax_err(
          "`_` cannot be used as a `let` binding target", target_span,
        )
      }
      ignore(self.expect(Eq, "`=` after `let \{target}`"))
      if self.peek().kind == KwAgg {
        ignore(self.bump())
        let (op_name, op_sp) = self.expect_ident(
          "aggregation operator (`count`, `count_distinct`, `sum`, `min`, `max`, `collect_set`)",
        )
        let op : AggOp = match op_name {
          "count" => Count
          "count_distinct" => CountDistinct
          "sum" => Sum
          "min" => Min
          "max" => Max
          "collect_set" => CollectSet
          _ =>
            raise self.syntax_err(
              "unknown aggregation operator `\{op_name}`",
              op_sp,
              hint="supported aggregation operators are `count()`, `count_distinct(col)`, `sum(col)`, `min(col)`, `max(col)`, `collect_set(col)`",
            )
        }
        ignore(
          self.expect(LParen, "`(` after aggregation operator `\{op_name}`"),
        )
        let mut col : String? = None
        let mut col_span : Span? = None
        match op {
          Count =>
            if self.peek().kind != RParen {
              raise self.syntax_err(
                "`agg count()` takes no column argument",
                self.peek().span,
                hint="use `let n = agg count() over Atom(...)` for tuple count",
              )
            }
          CountDistinct | Sum | Min | Max | CollectSet => {
            let (c, cs) = self.expect_ident(
              "column variable inside `agg \{op_name}(col)`",
            )
            col = Some(c)
            col_span = Some(cs)
          }
        }
        ignore(self.expect(RParen, "`)` closing aggregation operator"))
        ignore(self.expect(KwOver, "`over` keyword in aggregation"))
        let atom = self.parse_atom_pat()
        AggBind(
          target~,
          target_span~,
          op~,
          col~,
          col_span~,
          atom~,
          span=merge_span(kw.span, atom.span),
        )
      } else {
        let expr = self.parse_expr()
        LetBind(target~, target_span~, expr~)
      }
    }
    Ident(_) if self.peek_at(1).kind == LParen && self.has_atom_only_syntax() =>
      PosAtom(self.parse_atom_pat())
    _ => Filter(self.parse_expr())
  }
}

///|
fn Parser::parse_rule_attr(self : Parser) -> (String, Span) raise DatalogError {
  let at_tok = self.bump() // '@'
  let (attr_name, attr_sp) = self.expect_ident("attribute name after `@`")
  if attr_name != "rule" {
    raise self.syntax_err(
      "unknown attribute `@\{attr_name}`",
      merge_span(at_tok.span, attr_sp),
      hint="only `@rule(\"stable_id\")` is supported before a rule",
    )
  }
  ignore(self.expect(LParen, "`(` after `@rule`"))
  let id_tok = self.peek()
  let id = match id_tok.kind {
    StrLit(s) => {
      ignore(self.bump())
      if s.length() == 0 {
        raise self.syntax_err(
          "rule id in `@rule(...)` must not be empty",
          id_tok.span,
          hint="provide a non-empty identifier string such as `@rule(\"sbom.cve.reachable\")`",
        )
      }
      s
    }
    _ =>
      raise self.syntax_err(
        "expected string literal rule id inside `@rule(...)`",
        id_tok.span,
        hint="example: `@rule(\"sbom.cve.reachable\")`",
      )
  }
  let rparen = self.expect(RParen, "`)` closing `@rule(...)`")
  (id, merge_span(at_tok.span, rparen.span))
}

///|
fn Parser::parse_fact_or_rule(
  self : Parser,
  rule_attr~ : (String, Span)? = None,
) -> Stmt raise DatalogError {
  let head = self.parse_head_atom()
  if self.peek().kind == Dot {
    match rule_attr {
      Some((_, attr_sp)) =>
        raise self.syntax_err(
          "`@rule(...)` cannot annotate a ground fact; rules require `:- body.`",
          attr_sp,
          hint="remove `@rule(...)` from ground facts or add a `:- body.` clause",
        )
      None => {
        let dot = self.bump()
        Fact({
          rel: head.rel,
          keys: head.keys,
          lat_val: head.lat_val,
          span: merge_span(head.span, dot.span),
        })
      }
    }
  } else if self.peek().kind == ColonDash {
    ignore(self.bump())
    let body : Array[BodyItem] = []
    if self.peek().kind == Dot {
      raise self.syntax_err(
        "rule body cannot be empty after `:-`",
        self.peek().span,
        hint="write a ground fact `Head(...).` without `:-`, or add at least one body atom",
      )
    }
    while true {
      body.push(self.parse_body_item())
      if self.peek().kind == Comma {
        ignore(self.bump())
      } else {
        break
      }
    }
    let dot = self.expect(Dot, "`.` terminating rule")
    let (rname, rspan) = match rule_attr {
      Some((id, asp)) => (Some(id), merge_span(asp, dot.span))
      None => (None, merge_span(head.span, dot.span))
    }
    Rule({ name: rname, head, body, span: rspan, })
  } else {
    raise self.syntax_err(
      "expected `.` (fact) or `:-` (rule) after head atom `\{head.rel}`",
      self.peek().span,
    )
  }
}

///|
fn Parser::parse_stmt(self : Parser) -> Stmt raise DatalogError {
  match self.peek().kind {
    KwRel => self.parse_rel_decl()
    KwLat => self.parse_lat_decl()
    At => {
      let attr = self.parse_rule_attr()
      match self.peek().kind {
        KwRel | KwLat =>
          raise self.syntax_err(
            "`@rule(...)` attribute can only precede a rule, not a declaration",
            attr.1,
          )
        At =>
          raise self.syntax_err(
            "duplicate `@rule(...)` attribute on the same rule",
            self.peek().span,
          )
        Eof =>
          raise self.syntax_err(
            "expected a rule after `@rule(\"\{attr.0}\")`",
            attr.1,
          )
        _ => self.parse_fact_or_rule(rule_attr=Some(attr))
      }
    }
    _ => self.parse_fact_or_rule()
  }
}

///|
fn is_body_continuation_tok(k : TokenKind) -> Bool {
  match k {
    Comma
    | ColonDash
    | KwNot
    | KwOver
    | Eq
    | LParen
    | LBracket
    | Plus
    | Minus
    | Star
    | Slash
    | Percent
    | AmpAmp
    | PipePipe
    | EqEq
    | BangEq
    | Lt
    | Le
    | Gt
    | Ge
    | Bang
    | KwIn => true
    _ => false
  }
}

///|
fn Parser::looks_like_stmt_start(self : Parser) -> Bool {
  let tok = self.peek()
  match tok.kind {
    KwRel | KwLat | At => true
    Ident(_) if self.peek_at(1).kind == LParen => {
      // Scan balanced `(...)` (bounded to avoid quadratic DoS on pathological inputs)
      let mut i = self.pos + 2
      let mut depth = 1
      let mut steps = 0
      let n = self.tokens.length()
      while i < n && depth > 0 && steps < 256 {
        match self.tokens[i].kind {
          LParen | LBracket => depth += 1
          RParen | RBracket => depth -= 1
          Eof => return false
          _ => ()
        }
        i += 1
        steps += 1
      }
      if depth != 0 || i >= n {
        return false
      }
      let after = self.tokens[i].kind
      if after == ColonDash {
        // `Ident(...) :-` is unambiguously a top-level rule head
        return true
      }
      if after == Dot && self.pos > 0 {
        let prev = self.tokens[self.pos - 1]
        if !is_body_continuation_tok(prev.kind) &&
          (tok.span.line > prev.span.line || prev.kind == RParen) {
          return true
        }
      }
      false
    }
    _ => false
  }
}

///|
fn Parser::sync_to_next_stmt(self : Parser, start_pos : Int32) -> Unit {
  if self.pos == start_pos && self.peek().kind != Eof {
    if self.bump().kind == Dot {
      return
    }
  }
  while self.peek().kind != Eof {
    if self.looks_like_stmt_start() {
      break
    }
    if self.peek().kind == Dot {
      ignore(self.bump())
      break
    }
    ignore(self.bump())
  }
}

///|
/// Parses a complete Datalog program string into a `ProgramAst`.
fn parse_program(src : String) -> ProgramAst raise DatalogError {
  let tokens = tokenize(src)
  let p = new_parser(tokens, src)
  let stmts : Array[Stmt] = []
  while p.peek().kind != Eof {
    stmts.push(p.parse_stmt())
  }
  { stmts, source: src, }
}

///|
/// Parses a Datalog program while recovering at statement boundaries (`.` or
/// next `rel`/`lat`/`@rule`) so multiple syntax errors are reported in one pass.
fn parse_program_recovering(
  src : String,
  errs : Array[DatalogError],
) -> ProgramAst {
  let tokens = tokenize_recovering(src, errs)
  let p = new_parser(tokens, src)
  let stmts : Array[Stmt] = []
  while p.peek().kind != Eof {
    let start_pos = p.pos
    p.depth = 0
    try stmts.push(p.parse_stmt()) catch {
      err => {
        errs.push(err)
        p.sync_to_next_stmt(start_pos)
      }
    }
  }
  { stmts, source: src, }
}
