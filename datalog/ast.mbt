///|
/// Column scalar/value type in a relation or lattice schema declaration.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) enum ColType {
  /// 64-bit signed integer.
  Int
  /// Canonical finite 64-bit float.
  Float
  /// Boolean.
  Bool
  /// UTF-16 string.
  Str
  /// Finite value set (`SetUnion`).
  Set
  /// Integer interval (`Interval`).
  Interval
  /// Dynamic / untyped column (useful for heterogeneous JSON shredding).
  Any
}

///|
/// Built-in or user-registered lattice family attached to a `lat` value column.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) enum LatticeKind {
  /// Minimum integer (`Bottom < Val(x)`, smaller is higher).
  MinInt
  /// Maximum integer (`Bottom < Val(x)`, larger is higher).
  MaxInt
  /// Minimum canonical finite float.
  MinFloat
  /// Maximum canonical finite float.
  MaxFloat
  /// Lifted boolean OR (`Bottom < false < true`).
  BoolOr
  /// Lifted boolean AND (`Bottom < true < false`).
  BoolAnd
  /// Lifted set union (`Bottom < set[] < ...`).
  SetUnion
  /// Flat constant propagation (`Bottom < Const(v) < Top`).
  Flat(ColType)
  /// Lifted integer interval with Cousot widening (`Bottom < Empty < [lo, hi]`).
  Interval
  /// User-registered custom lattice by name.
  Custom(String)
}

///|
/// Aggregation operator allowed in `let n = agg op(...) over Atom(...)`.
#derive(Eq, @debug.Debug, @json.ToJson)
pub(all) enum AggOp {
  Count
  Sum
  Min
  Max
}

///|
#derive(Eq, @debug.Debug)
priv enum UnOp {
  Neg
  Not
}

///|
#derive(Eq, @debug.Debug)
priv enum BinOp {
  Or
  And
  Eq
  Ne
  Lt
  Le
  Gt
  Ge
  In
  NotIn
  Add
  Sub
  Mul
  Div
  Mod
}

///|
#derive(Eq, @debug.Debug)
priv enum Expr {
  LitInt(Int64, Span)
  LitFloat(Double, Span)
  LitBool(Bool, Span)
  LitStr(String, Span)
  LitTop(Span)
  LitIntervalEmpty(Span)
  LitSet(Array[Expr], Span)
  Var(String, Span)
  Unary(UnOp, Expr, Span)
  Binary(BinOp, Expr, Expr, Span)
  Call(String, Array[Expr], Span)
}

///|
fn Expr::span(self : Expr) -> Span {
  match self {
    LitInt(_, s)
    | LitFloat(_, s)
    | LitBool(_, s)
    | LitStr(_, s)
    | LitTop(s)
    | LitIntervalEmpty(s)
    | LitSet(_, s)
    | Var(_, s)
    | Unary(_, _, s)
    | Binary(_, _, _, s)
    | Call(_, _, s) => s
  }
}

///|
#derive(Eq, @debug.Debug)
priv enum Pattern {
  Wildcard(Span)
  Var(String, Span)
  LitInt(Int64, Span)
  LitFloat(Double, Span)
  LitBool(Bool, Span)
  LitStr(String, Span)
  LitTop(Span)
  LitIntervalEmpty(Span)
}

///|
fn Pattern::span(self : Pattern) -> Span {
  match self {
    Wildcard(s)
    | Var(_, s)
    | LitInt(_, s)
    | LitFloat(_, s)
    | LitBool(_, s)
    | LitStr(_, s)
    | LitTop(s)
    | LitIntervalEmpty(s) => s
  }
}

///|
#derive(Eq, @debug.Debug)
priv struct AtomPat {
  rel : String
  keys : Array[Pattern]
  lat_val : Pattern?
  span : Span
}

///|
#derive(Eq, @debug.Debug)
priv struct HeadAtom {
  rel : String
  keys : Array[Expr]
  lat_val : Expr?
  span : Span
}

///|
#derive(Eq, @debug.Debug)
priv enum BodyItem {
  PosAtom(AtomPat)
  NegAtom(AtomPat, Span)
  AggBind(
    target~ : String,
    target_span~ : Span,
    op~ : AggOp,
    col~ : String?,
    col_span~ : Span?,
    atom~ : AtomPat,
    span~ : Span,
  )
  LetBind(target~ : String, target_span~ : Span, expr~ : Expr, span~ : Span)
  Filter(Expr)
}

///|
#derive(Eq, @debug.Debug)
priv struct ColSpec {
  name : String
  ty : ColType
}

///|
#derive(Eq, @debug.Debug)
priv struct RelDecl {
  name : String
  cols : Array[ColSpec]
  span : Span
}

///|
#derive(Eq, @debug.Debug)
priv struct LatDecl {
  name : String
  key_cols : Array[ColSpec]
  val_name : String
  lattice : LatticeKind
  span : Span
}

///|
#derive(Eq, @debug.Debug)
priv struct FactStmt {
  rel : String
  keys : Array[Expr]
  lat_val : Expr?
  span : Span
}

///|
#derive(Eq, @debug.Debug)
priv struct RuleStmt {
  head : HeadAtom
  body : Array[BodyItem]
  span : Span
}

///|
#derive(Eq, @debug.Debug)
priv enum Stmt {
  Rel(RelDecl)
  Lat(LatDecl)
  Fact(FactStmt)
  Rule(RuleStmt)
}

///|
#derive(Eq, @debug.Debug)
priv struct ProgramAst {
  stmts : Array[Stmt]
  source : String
}
