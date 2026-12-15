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
    KwSet => {
      ignore(self.bump())
      Set
    }
    Ident(name) => {
      ignore(self.bump())
      match name {
        "Int" => Int
        "Float" => Float
        "Bool" => Bool
        "Str" | "String" => Str
        "Set" => Set
        "Interval" => Interval
        "Any" => Any
        _ =>
          raise self.syntax_err(
            "unknown column type `\{name}`",
            tok.span,
            hint="valid column types are Int, Float, Bool, Str, Set, Interval, Any",
          )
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
        "Min" => {
          ignore(self.expect(Lt, "`<` after `Min`"))
          let inner = self.parse_col_type()
          ignore(self.expect(Gt, "`>` after `Min<...>`"))
          match inner {
            Int => MinInt
            Float => MinFloat
            _ =>
              raise self.syntax_err(
                "`Min` lattice only supports `Int` or `Float`",
                tok.span,
                hint="use `Min<Int>` or `Min<Float>`",
              )
          }
        }
        "Max" => {
          ignore(self.expect(Lt, "`<` after `Max`"))
          let inner = self.parse_col_type()
          ignore(self.expect(Gt, "`>` after `Max<...>`"))
          match inner {
            Int => MaxInt
            Float => MaxFloat
            _ =>
              raise self.syntax_err(
                "`Max` lattice only supports `Int` or `Float`",
                tok.span,
                hint="use `Max<Int>` or `Max<Float>`",
              )
          }
        }
        "Flat" =>
          if self.peek().kind == Lt {
            ignore(self.bump())
            let inner = self.parse_col_type()
            ignore(self.expect(Gt, "`>` after `Flat<...>`"))
            Flat(inner)
          } else {
            Flat(Any)
          }
        "MinInt" => MinInt
        "MaxInt" => MaxInt
        "MinFloat" => MinFloat
        "MaxFloat" => MaxFloat
        "BoolOr" => BoolOr
        "BoolAnd" => BoolAnd
        "SetUnion" | "Set" => SetUnion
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
    let (name, _) = self.expect_ident("column name")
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
  let (name, _) = self.expect_ident("relation name")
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
  Rel({ name, cols, span: merge_span(kw.span, dot.span), })
}

///|
fn Parser::parse_lat_decl(self : Parser) -> Stmt raise DatalogError {
  let kw = self.bump() // 'lat'
  let (name, _) = self.expect_ident("lattice relation name")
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
    let (vn, _) = self.expect_ident("lattice value column name")
    val_name = vn
    ignore(self.bump()) // ':'
  }
  let lattice = self.parse_lattice_kind()
  if self.peek().kind == Comma {
    raise self.syntax_err(
      "v0.1 supports exactly one lattice value column after `;`",
      self.peek().span,
    )
  }
  ignore(self.expect(RParen, "`)` after lattice column"))
  let dot = self.expect(Dot, "`.` at end of lattice declaration")
  Lat({
    name,
    key_cols,
    val_name,
    lattice,
    span: merge_span(kw.span, dot.span),
  })
}

///|
fn Parser::parse_expr(self : Parser) -> Expr raise DatalogError {
  if self.depth >= MAX_PARSE_DEPTH {
    raise self.syntax_err(
      "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
      self.peek().span,
    )
  }
  self.depth += 1
  let res = self.parse_or()
  self.depth -= 1
  res
}

///|
fn Parser::parse_or(self : Parser) -> Expr raise DatalogError {
  let mut lhs = self.parse_and()
  while self.peek().kind == PipePipe {
    ignore(self.bump())
    let rhs = self.parse_and()
    let sp = merge_span(lhs.span(), rhs.span())
    lhs = Binary(Or, lhs, rhs, sp)
  }
  lhs
}

///|
fn Parser::parse_and(self : Parser) -> Expr raise DatalogError {
  let mut lhs = self.parse_cmp()
  while self.peek().kind == AmpAmp {
    ignore(self.bump())
    let rhs = self.parse_cmp()
    let sp = merge_span(lhs.span(), rhs.span())
    lhs = Binary(And, lhs, rhs, sp)
  }
  lhs
}

///|
fn Parser::parse_cmp(self : Parser) -> Expr raise DatalogError {
  let lhs = self.parse_add()
  let op : BinOp? = match self.peek().kind {
    EqEq => Some(Eq)
    BangEq => Some(Ne)
    Lt => Some(Lt)
    Le => Some(Le)
    Gt => Some(Gt)
    Ge => Some(Ge)
    KwIn => Some(In)
    KwNot =>
      if self.peek_at(1).kind == KwIn {
        ignore(self.bump()) // consume 'not'
        Some(NotIn)
      } else {
        None
      }
    _ => None
  }
  match op {
    Some(bop) => {
      ignore(self.bump())
      let rhs = self.parse_add()
      Binary(bop, lhs, rhs, merge_span(lhs.span(), rhs.span()))
    }
    None => lhs
  }
}

///|
fn Parser::parse_add(self : Parser) -> Expr raise DatalogError {
  let mut lhs = self.parse_mul()
  while true {
    match self.peek().kind {
      Plus => {
        ignore(self.bump())
        let rhs = self.parse_mul()
        lhs = Binary(Add, lhs, rhs, merge_span(lhs.span(), rhs.span()))
      }
      Minus => {
        ignore(self.bump())
        let rhs = self.parse_mul()
        lhs = Binary(Sub, lhs, rhs, merge_span(lhs.span(), rhs.span()))
      }
      _ => break
    }
  }
  lhs
}

///|
fn Parser::parse_mul(self : Parser) -> Expr raise DatalogError {
  let mut lhs = self.parse_unary()
  while true {
    match self.peek().kind {
      Star => {
        ignore(self.bump())
        let rhs = self.parse_unary()
        lhs = Binary(Mul, lhs, rhs, merge_span(lhs.span(), rhs.span()))
      }
      Slash => {
        ignore(self.bump())
        let rhs = self.parse_unary()
        lhs = Binary(Div, lhs, rhs, merge_span(lhs.span(), rhs.span()))
      }
      Percent => {
        ignore(self.bump())
        let rhs = self.parse_unary()
        lhs = Binary(Mod, lhs, rhs, merge_span(lhs.span(), rhs.span()))
      }
      _ => break
    }
  }
  lhs
}

///|
fn Parser::parse_unary(self : Parser) -> Expr raise DatalogError {
  let ops : Array[(UnOp, Span)] = []
  while true {
    match self.peek().kind {
      Minus => {
        if self.depth + ops.length() >= MAX_PARSE_DEPTH {
          raise self.syntax_err(
            "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
            self.peek().span,
          )
        }
        let op = self.bump()
        match self.peek().kind {
          MinIntMagnitude => {
            let lit = self.bump()
            let mut expr : Expr = LitInt(
              @int64.MIN_VALUE,
              merge_span(op.span, lit.span),
            )
            for i = ops.length() - 1; i >= 0; i = i - 1 {
              let (uop, osp) = ops[i]
              expr = Unary(uop, expr, merge_span(osp, expr.span()))
            }
            return expr
          }
          IntLit(v) => {
            let lit = self.bump()
            let mut expr : Expr = LitInt(-v, merge_span(op.span, lit.span))
            for i = ops.length() - 1; i >= 0; i = i - 1 {
              let (uop, osp) = ops[i]
              expr = Unary(uop, expr, merge_span(osp, expr.span()))
            }
            return expr
          }
          FloatLit(d) => {
            let lit = self.bump()
            let mut expr : Expr = LitFloat(
              canon_float(-d),
              merge_span(op.span, lit.span),
            )
            for i = ops.length() - 1; i >= 0; i = i - 1 {
              let (uop, osp) = ops[i]
              expr = Unary(uop, expr, merge_span(osp, expr.span()))
            }
            return expr
          }
          _ => ops.push((Neg, op.span))
        }
      }
      Bang => {
        if self.depth + ops.length() >= MAX_PARSE_DEPTH {
          raise self.syntax_err(
            "expression nesting depth exceeded limit (\{MAX_PARSE_DEPTH})",
            self.peek().span,
          )
        }
        let op = self.bump()
        ops.push((Not, op.span))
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
  self.depth += ops.length()
  let mut expr = self.parse_primary()
  self.depth -= ops.length()
  for i = ops.length() - 1; i >= 0; i = i - 1 {
    let (uop, osp) = ops[i]
    expr = Unary(uop, expr, merge_span(osp, expr.span()))
  }
  expr
}

///|
fn Parser::parse_primary(self : Parser) -> Expr raise DatalogError {
  let tok = self.peek()
  match tok.kind {
    IntLit(v) => {
      ignore(self.bump())
      LitInt(v, tok.span)
    }
    MinIntMagnitude =>
      raise DatalogError::make(
        IntegerOverflow,
        "integer literal `9223372036854775808` overflows signed 64-bit integer range",
        span=tok.span,
        source=self.src,
        hint="maximum positive Int64 is 9223372036854775807",
      )
    FloatLit(d) => {
      ignore(self.bump())
      LitFloat(d, tok.span)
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
    KwSet => {
      ignore(self.bump())
      ignore(self.expect(LBracket, "`[` after `set`"))
      let elems : Array[Expr] = []
      if self.peek().kind != RBracket {
        while true {
          elems.push(self.parse_expr())
          if self.peek().kind == Comma {
            ignore(self.bump())
            if self.peek().kind == RBracket {
              break
            }
          } else {
            break
          }
        }
      }
      let rb = self.expect(RBracket, "`]` closing `set[...]`")
      LitSet(elems, merge_span(tok.span, rb.span))
    }
    LParen => {
      ignore(self.bump())
      let inner = self.parse_expr()
      ignore(self.expect(RParen, "`)` closing parenthesized expression"))
      inner
    }
    Ident(name) => {
      ignore(self.bump())
      if self.peek().kind == LParen {
        ignore(self.bump())
        let args : Array[Expr] = []
        if self.peek().kind != RParen {
          while true {
            args.push(self.parse_expr())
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
        let rp = self.expect(RParen, "`)` closing function call `\{name}(...)`")
        Call(name, args, merge_span(tok.span, rp.span))
      } else {
        Var(name, tok.span)
      }
    }
    _ => raise self.syntax_err("expected expression", tok.span)
  }
}

///|
fn Parser::parse_head_atom(self : Parser) -> HeadAtom raise DatalogError {
  let (rel, name_sp) = self.expect_ident("relation name")
  ignore(self.expect(LParen, "`(` after relation name `\{rel}`"))
  let keys : Array[Expr] = []
  let mut lat_val : Expr? = None
  if self.peek().kind != RParen {
    if self.peek().kind == Semicolon {
      ignore(self.bump())
      lat_val = Some(self.parse_expr())
    } else {
      while true {
        keys.push(self.parse_expr())
        if self.peek().kind == Comma {
          ignore(self.bump())
        } else if self.peek().kind == Semicolon {
          ignore(self.bump())
          lat_val = Some(self.parse_expr())
          break
        } else {
          break
        }
      }
    }
  }
  let rp = self.expect(RParen, "`)` closing atom `\{rel}(...)`")
  { rel, keys, lat_val, span: merge_span(name_sp, rp.span), }
}

///|
fn Parser::parse_pattern(self : Parser) -> Pattern raise DatalogError {
  let tok = self.peek()
  match tok.kind {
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
    MinIntMagnitude =>
      raise DatalogError::make(
        IntegerOverflow,
        "integer literal `9223372036854775808` overflows signed 64-bit integer range",
        span=tok.span,
        source=self.src,
        hint="maximum positive Int64 is 9223372036854775807",
      )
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
    _ =>
      raise self.syntax_err(
        "expected variable, `_`, or literal in atom",
        tok.span,
      )
  }
}

///|
fn Parser::parse_atom_pat(self : Parser) -> AtomPat raise DatalogError {
  let (rel, name_sp) = self.expect_ident("relation name")
  ignore(self.expect(LParen, "`(` after relation name `\{rel}`"))
  let keys : Array[Pattern] = []
  let mut lat_val : Pattern? = None
  if self.peek().kind != RParen {
    if self.peek().kind == Semicolon {
      ignore(self.bump())
      lat_val = Some(self.parse_pattern())
    } else {
      while true {
        keys.push(self.parse_pattern())
        if self.peek().kind == Comma {
          ignore(self.bump())
        } else if self.peek().kind == Semicolon {
          ignore(self.bump())
          lat_val = Some(self.parse_pattern())
          break
        } else {
          break
        }
      }
    }
  }
  let rp = self.expect(RParen, "`)` closing atom `\{rel}(...)`")
  { rel, keys, lat_val, span: merge_span(name_sp, rp.span), }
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
          "aggregation operator (`count`, `sum`, `min`, `max`)",
        )
        let op : AggOp = match op_name {
          "count" => Count
          "sum" => Sum
          "min" => Min
          "max" => Max
          _ =>
            raise self.syntax_err(
              "unknown aggregation operator `\{op_name}`",
              op_sp,
              hint="supported aggregation operators are `count()`, `sum(col)`, `min(col)`, `max(col)`",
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
          Sum | Min | Max => {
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
        LetBind(
          target~,
          target_span~,
          expr~,
          span=merge_span(kw.span, expr.span()),
        )
      }
    }
    Ident(_) if self.peek_at(1).kind == LParen && self.has_atom_only_syntax() =>
      PosAtom(self.parse_atom_pat())
    _ => Filter(self.parse_expr())
  }
}

///|
fn Parser::parse_fact_or_rule(self : Parser) -> Stmt raise DatalogError {
  let head = self.parse_head_atom()
  if self.peek().kind == Dot {
    let dot = self.bump()
    Fact({
      rel: head.rel,
      keys: head.keys,
      lat_val: head.lat_val,
      span: merge_span(head.span, dot.span),
    })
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
    Rule({ head, body, span: merge_span(head.span, dot.span), })
  } else {
    raise self.syntax_err(
      "expected `.` (fact) or `:-` (rule) after head atom `\{head.rel}`",
      self.peek().span,
    )
  }
}

///|
/// Parses a complete Datalog program string into a `ProgramAst`.
fn parse_program(src : String) -> ProgramAst raise DatalogError {
  let tokens = tokenize(src)
  let p = new_parser(tokens, src)
  let stmts : Array[Stmt] = []
  while p.peek().kind != Eof {
    let stmt = match p.peek().kind {
      KwRel => p.parse_rel_decl()
      KwLat => p.parse_lat_decl()
      _ => p.parse_fact_or_rule()
    }
    stmts.push(stmt)
  }
  { stmts, source: src, }
}
