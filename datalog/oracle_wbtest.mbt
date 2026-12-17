///|
/// Clean-room, zero-sharing Naive Jacobi reference oracle (`RefOracle`) for
/// `wehhew/latticelog`.
///
/// Isolation guarantee:
/// - Consumes ONLY `parse_program` (`ProgramAst`), public `Value`/`ColType`/
///   `LatticeKind`/`AggOp`/`DatalogError`, `@lattice.*`, and `@bigint.BigInt`.
/// - Shares ZERO runtime code with `ValTable`, `ValId`, `arith.mbt`,
///   `check_program`, or any future Stage 4 `table.mbt`/`plan.mbt`/`engine.mbt`.

///|
priv struct OracleLatticeOps {
  join : (Value, Value) -> Value raise DatalogError
  leq : ((Value, Value) -> Bool raise DatalogError)?
  widen : ((Value, Value) -> Value raise DatalogError)?
  narrow : ((Value, Value) -> Value raise DatalogError)?
}

///|
priv struct OracleStats {
  mut total_rounds : Int32
  mut max_stratum_rounds : Int32
  mut total_facts : Int32
  mut widening_applied : Int32
  mut narrowing_applied : Int32
}

///|
priv enum OracleOutcome {
  Val(Value)
  Skip
}

///|
priv enum OracleExtBound {
  ONegInf
  OFin(@bigint.BigInt)
  OPosInf
}

///|
priv struct OracleRelDecl {
  name : String
  key_cols : Array[(String, ColType)]
  lattice : (String, LatticeKind)?
}

///|
priv struct OracleRelTable {
  // For `rel`: map encoded_key -> tuple (length == key_cols.len())
  // For `lat`: map encoded_key -> (key_tuple, current_val, upgrades)
  rel_rows : Map[String, Array[Value]]
  lat_rows : Map[String, (Array[Value], Value, Int32)]
}

///|
priv struct RefOracle {
  widen_delay : Int32
  narrow_iterations : Int32
  widen_thresholds : Array[Int64]
  max_iterations : Int32
  schemas : Array[OracleRelDecl]
  name_to_idx : Map[String, Int32]
  custom_lattices : Map[String, OracleLatticeOps]
  custom_fns : Map[
    String,
    (Int32, (ArrayView[Value]) -> Value raise DatalogError),
  ]
  // EDB truth: for `rel`, encoded_key -> tuple;
  // for `lat`, encoded_key -> (key_tuple, Map[encoded_val, Value])
  edb_rel : Array[Map[String, Array[Value]]]
  edb_lat : Array[Map[String, (Array[Value], Map[String, Value])]]
  rules : Array[RuleStmt]
  tables : Array[OracleRelTable]
  stats : OracleStats
}

///|
fn oracle_i64_min_big() -> @bigint.BigInt {
  @bigint.BigInt::from_int64(@int64.MIN_VALUE)
}

///|
fn oracle_i64_max_big() -> @bigint.BigInt {
  @bigint.BigInt::from_int64(@int64.MAX_VALUE)
}

///|
fn oracle_big_to_i64(
  n : @bigint.BigInt,
  ctx : String,
) -> Int64 raise DatalogError {
  if n < oracle_i64_min_big() || n > oracle_i64_max_big() {
    raise DatalogError::integer_overflow("Int64 overflow in \{ctx}: \{n}")
  }
  n.to_int64()
}

///|
fn oracle_canon_float(d : Double) -> Double raise DatalogError {
  if !d.is_finite() {
    raise DatalogError::float_non_finite("Non-finite float in RefOracle")
  }
  if d == 0.0 {
    0.0
  } else {
    d
  }
}

///|
fn oracle_value_rank(v : Value) -> Int32 {
  match v {
    Int(_) => 1
    Float(_) => 2
    Bool(_) => 3
    Str(_) => 4
    Set(_) => 5
    IntervalEmpty => 6
    Interval(_) => 7
    Top => 8
    Custom(_) => 9
  }
}

///|
fn oracle_compare_opt_i64(a : Int64?, b : Int64?, none_is_low : Bool) -> Int32 {
  match (a, b) {
    (None, None) => 0
    (None, Some(_)) => if none_is_low { -1 } else { 1 }
    (Some(_), None) => if none_is_low { 1 } else { -1 }
    (Some(x), Some(y)) => x.compare(y)
  }
}

///|
fn oracle_compare_value(a : Value, b : Value) -> Int32 {
  let ra = oracle_value_rank(a)
  let rb = oracle_value_rank(b)
  if ra != rb {
    return ra.compare(rb)
  }
  match (a, b) {
    (Int(x), Int(y)) => x.compare(y)
    (Float(x), Float(y)) => x.total_compare(y)
    (Bool(x), Bool(y)) => x.compare(y)
    (Str(x), Str(y)) => x.lexical_compare(y)
    (Set(xs), Set(ys)) => oracle_compare_tuple(xs, ys)
    (IntervalEmpty, IntervalEmpty) | (Top, Top) => 0
    (Interval(lo=l1, hi=h1), Interval(lo=l2, hi=h2)) => {
      let c = oracle_compare_opt_i64(l1, l2, true)
      if c != 0 {
        c
      } else {
        oracle_compare_opt_i64(h1, h2, false)
      }
    }
    (Custom(tag=t1, payload=p1), Custom(tag=t2, payload=p2)) => {
      let ct = t1.compare(t2)
      if ct != 0 {
        return ct
      }
      let n = if p1.length() < p2.length() { p1.length() } else { p2.length() }
      for i = 0; i < n; i = i + 1 {
        let cb = p1[i].compare(p2[i])
        if cb != 0 {
          return cb
        }
      }
      p1.length().compare(p2.length())
    }
    _ => 0
  }
}

///|
fn oracle_compare_tuple(a : Array[Value], b : Array[Value]) -> Int32 {
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  for i = 0; i < n; i = i + 1 {
    let c = oracle_compare_value(a[i], b[i])
    if c != 0 {
      return c
    }
  }
  a.length().compare(b.length())
}

///|
fn oracle_canon_set(xs : Array[Value]) -> Value {
  if xs.length() == 0 {
    return Set([])
  }
  let cp : Array[Value] = Array(capacity=xs.length())
  for x in xs {
    cp.push(x)
  }
  cp.sort_by(oracle_compare_value)
  let out : Array[Value] = Array(capacity=cp.length())
  for x in cp {
    if out.length() == 0 || oracle_compare_value(out[out.length() - 1], x) != 0 {
      out.push(x)
    }
  }
  Set(out)
}

///|
const ORACLE_MAX_SET_DEPTH : Int32 = 64

///|
fn oracle_check_set_depth(v : Value, depth : Int32) -> Unit raise DatalogError {
  match v {
    Set(xs) => {
      if depth + 1 > ORACLE_MAX_SET_DEPTH {
        raise DatalogError::make(
          ResourceLimitExceeded,
          "nested Set depth exceeds limit \{ORACLE_MAX_SET_DEPTH}",
        )
      }
      for x in xs {
        oracle_check_set_depth(x, depth + 1)
      }
    }
    _ => ()
  }
}

///|
fn oracle_canon_value(v : Value) -> Value raise DatalogError {
  oracle_check_set_depth(v, 0)
  match v {
    Int(_) | Bool(_) | Str(_) | IntervalEmpty | Top | Custom(_) => v
    Float(d) => Float(oracle_canon_float(d))
    Set(xs) => {
      let cs : Array[Value] = Array(capacity=xs.length())
      for x in xs {
        cs.push(oracle_canon_value(x))
      }
      oracle_canon_set(cs)
    }
    Interval(lo~, hi~) =>
      match (lo, hi) {
        (Some(a), Some(b)) if a > b => IntervalEmpty
        _ => Interval(lo~, hi~)
      }
  }
}

///|
fn oracle_encode_value(v : Value, buf : StringBuilder) -> Unit {
  match v {
    Int(i) => {
      buf.write_string("I:")
      buf.write_string(i.to_string())
      buf.write_char(';')
    }
    Float(d) => {
      buf.write_string("F:")
      buf.write_string(d.reinterpret_as_uint64().to_string())
      buf.write_char(';')
    }
    Bool(b) => buf.write_string(if b { "B:1;" } else { "B:0;" })
    Str(s) => {
      buf.write_string("S:")
      buf.write_string(s.length().to_string())
      buf.write_char(':')
      buf.write_string(s)
      buf.write_char(';')
    }
    Set(xs) => {
      buf.write_string("T:")
      buf.write_string(xs.length().to_string())
      buf.write_char('[')
      for x in xs {
        oracle_encode_value(x, buf)
      }
      buf.write_string("];")
    }
    IntervalEmpty => buf.write_string("E;")
    Interval(lo~, hi~) => {
      buf.write_string("V:")
      match lo {
        None => buf.write_char('*')
        Some(a) => buf.write_string(a.to_string())
      }
      buf.write_char(',')
      match hi {
        None => buf.write_char('*')
        Some(b) => buf.write_string(b.to_string())
      }
      buf.write_char(';')
    }
    Top => buf.write_string("P;")
    Custom(tag~, payload~) => {
      buf.write_string("C:")
      buf.write_string(tag.to_string())
      buf.write_char(':')
      buf.write_string(payload.length().to_string())
      buf.write_char(':')
      for i = 0; i < payload.length(); i = i + 1 {
        buf.write_string(payload[i].to_int().to_string())
        buf.write_char(',')
      }
      buf.write_char(';')
    }
  }
}

///|
fn oracle_encode_tuple(xs : Array[Value]) -> String {
  let buf = StringBuilder()
  buf.write_string(xs.length().to_string())
  buf.write_char('|')
  for x in xs {
    oracle_encode_value(x, buf)
  }
  buf.to_string()
}

///|
fn oracle_encode_single(v : Value) -> String {
  let buf = StringBuilder()
  oracle_encode_value(v, buf)
  buf.to_string()
}

///|
fn oracle_check_col_type(
  ty : ColType,
  v : Value,
  ctx : String,
) -> Unit raise DatalogError {
  let ok = match (ty, v) {
    (Any, _) => true
    (Int, Int(_)) => true
    (Float, Float(_)) => true
    (Bool, Bool(_)) => true
    (Str, Str(_)) => true
    (Set, Set(_)) => true
    (Interval, IntervalEmpty | Interval(_)) => true
    _ => false
  }
  if !ok {
    raise DatalogError::type_mismatch("runtime column type mismatch in \{ctx}")
  }
}

///|
fn oracle_check_lattice_val(
  kind : LatticeKind,
  v : Value,
  ctx : String,
) -> Unit raise DatalogError {
  let ok = match (kind, v) {
    (MinInt | MaxInt, Int(_)) => true
    (MinFloat | MaxFloat, Float(_)) => true
    (BoolOr | BoolAnd, Bool(_)) => true
    (SetUnion, Set(_)) => true
    (Interval, IntervalEmpty | Interval(_)) => true
    (Flat(_), Top) => true
    (Flat(inner), _) => {
      oracle_check_col_type(inner, v, ctx)
      true
    }
    (Custom(_), _) => true
    _ => false
  }
  if !ok {
    raise DatalogError::type_mismatch(
      "runtime lattice value mismatch in \{ctx}",
    )
  }
}

///|
fn oracle_to_lattice_interval(
  v : Value,
) -> @lattice.Interval raise DatalogError {
  match v {
    IntervalEmpty => @lattice.Interval::empty()
    Interval(lo~, hi~) => @lattice.Interval::range(lo~, hi~)
    _ => raise DatalogError::type_mismatch("expected Interval value")
  }
}

///|
fn oracle_from_lattice_interval(iv : @lattice.Interval) -> Value {
  if iv.is_bottom() {
    abort("internal invariant violated: unexpected Interval::Bottom in RefOracle")
  }
  if iv.is_empty() {
    IntervalEmpty
  } else {
    Interval(lo=iv.lo(), hi=iv.hi())
  }
}

///|
fn oracle_set_union(a : Array[Value], b : Array[Value]) -> Value {
  let out : Array[Value] = Array(capacity=a.length() + b.length())
  for x in a {
    out.push(x)
  }
  for y in b {
    out.push(y)
  }
  oracle_canon_set(out)
}

///|
fn oracle_set_contains(xs : Array[Value], elem : Value) -> Bool {
  for x in xs {
    if oracle_compare_value(x, elem) == 0 {
      return true
    }
  }
  false
}

///|
fn oracle_set_intersect(a : Array[Value], b : Array[Value]) -> Value {
  let out : Array[Value] = []
  for x in a {
    if oracle_set_contains(b, x) {
      out.push(x)
    }
  }
  oracle_canon_set(out)
}

///|
fn oracle_set_diff(a : Array[Value], b : Array[Value]) -> Value {
  let out : Array[Value] = []
  for x in a {
    if !oracle_set_contains(b, x) {
      out.push(x)
    }
  }
  oracle_canon_set(out)
}

///|
fn oracle_lattice_join(
  kind : LatticeKind,
  a : Value,
  b : Value,
  customs : Map[String, OracleLatticeOps],
) -> Value raise DatalogError {
  match kind {
    MinInt =>
      match (a, b) {
        (Int(x), Int(y)) =>
          match @lattice.Lattice::join(@lattice.MinInt::Val(x), Val(y)) {
            Val(r) => Int(r)
            Bottom => abort("unreachable")
          }
        _ => raise DatalogError::type_mismatch("Min<Int> expects Int")
      }
    MaxInt =>
      match (a, b) {
        (Int(x), Int(y)) =>
          match @lattice.Lattice::join(@lattice.MaxInt::Val(x), Val(y)) {
            Val(r) => Int(r)
            Bottom => abort("unreachable")
          }
        _ => raise DatalogError::type_mismatch("Max<Int> expects Int")
      }
    MinFloat =>
      match (a, b) {
        (Float(x), Float(y)) => {
          let lx = @lattice.MinFloat::from_double(x).unwrap()
          let ly = @lattice.MinFloat::from_double(y).unwrap()
          Float(@lattice.Lattice::join(lx, ly).value().unwrap())
        }
        _ => raise DatalogError::type_mismatch("Min<Float> expects Float")
      }
    MaxFloat =>
      match (a, b) {
        (Float(x), Float(y)) => {
          let lx = @lattice.MaxFloat::from_double(x).unwrap()
          let ly = @lattice.MaxFloat::from_double(y).unwrap()
          Float(@lattice.Lattice::join(lx, ly).value().unwrap())
        }
        _ => raise DatalogError::type_mismatch("Max<Float> expects Float")
      }
    BoolOr =>
      match (a, b) {
        (Bool(x), Bool(y)) =>
          match @lattice.Lattice::join(@lattice.BoolOr::Val(x), Val(y)) {
            Val(r) => Bool(r)
            Bottom => abort("unreachable")
          }
        _ => raise DatalogError::type_mismatch("BoolOr expects Bool")
      }
    BoolAnd =>
      match (a, b) {
        (Bool(x), Bool(y)) =>
          match @lattice.Lattice::join(@lattice.BoolAnd::Val(x), Val(y)) {
            Val(r) => Bool(r)
            Bottom => abort("unreachable")
          }
        _ => raise DatalogError::type_mismatch("BoolAnd expects Bool")
      }
    SetUnion =>
      match (a, b) {
        (Set(xs), Set(ys)) => oracle_set_union(xs, ys)
        _ => raise DatalogError::type_mismatch("SetUnion expects Set")
      }
    Flat(_) =>
      if a == Top || b == Top {
        Top
      } else if oracle_compare_value(a, b) == 0 {
        a
      } else {
        Top
      }
    Interval => {
      let ia = oracle_to_lattice_interval(a)
      let ib = oracle_to_lattice_interval(b)
      oracle_from_lattice_interval(@lattice.Lattice::join(ia, ib))
    }
    Custom(name) =>
      match customs.get(name) {
        Some(ops) => oracle_canon_value((ops.join)(a, b))
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
  }
}

///|
fn oracle_lattice_leq(
  kind : LatticeKind,
  a : Value,
  b : Value,
  customs : Map[String, OracleLatticeOps],
) -> Bool raise DatalogError {
  if kind is Custom(name) {
    match customs.get(name) {
      Some(ops) =>
        match ops.leq {
          Some(f) => return f(a, b)
          None => ()
        }
      None =>
        raise DatalogError::make(
          UnknownLattice,
          "unknown custom lattice `\{name}`",
        )
    }
  }
  let j = oracle_lattice_join(kind, a, b, customs)
  oracle_compare_value(j, b) == 0
}

///|
fn oracle_lattice_has_widen(
  kind : LatticeKind,
  customs : Map[String, OracleLatticeOps],
) -> Bool {
  match kind {
    Interval => true
    Custom(name) =>
      match customs.get(name) {
        Some(ops) => ops.widen is Some(_)
        None => false
      }
    _ => false
  }
}

///|
fn oracle_lattice_has_narrow(
  kind : LatticeKind,
  customs : Map[String, OracleLatticeOps],
) -> Bool {
  match kind {
    Interval => true
    Custom(name) =>
      match customs.get(name) {
        Some(ops) => ops.narrow is Some(_)
        None => false
      }
    _ => false
  }
}

///|
fn oracle_lattice_widen(
  kind : LatticeKind,
  old : Value,
  joined : Value,
  customs : Map[String, OracleLatticeOps],
  widen_thresholds : ArrayView[Int64],
) -> Value? raise DatalogError {
  match kind {
    Interval => {
      let ia = oracle_to_lattice_interval(old)
      let ib = oracle_to_lattice_interval(joined)
      let widened = if widen_thresholds.length() > 0 {
        ia.widen_with_thresholds(ib, widen_thresholds)
      } else {
        @lattice.WideningLattice::widen(ia, ib)
      }
      Some(oracle_from_lattice_interval(widened))
    }
    Custom(name) =>
      match customs.get(name) {
        Some(ops) =>
          match ops.widen {
            Some(wf) => {
              let w = oracle_canon_value(wf(old, joined))
              if !oracle_lattice_leq(kind, old, w, customs) ||
                !oracle_lattice_leq(kind, joined, w, customs) {
                raise DatalogError::make(
                  InvalidLatticeResult,
                  "custom widen for `\{name}` is not extensive",
                )
              }
              Some(w)
            }
            None => None
          }
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
    _ => None
  }
}

///|
fn oracle_lattice_narrow(
  kind : LatticeKind,
  old : Value,
  rhs : Value,
  customs : Map[String, OracleLatticeOps],
) -> Value raise DatalogError {
  match kind {
    Interval => {
      let ia = oracle_to_lattice_interval(old)
      let ib = oracle_to_lattice_interval(rhs)
      oracle_from_lattice_interval(ia.meet(ib))
    }
    Custom(name) =>
      match customs.get(name) {
        Some(ops) =>
          match ops.narrow {
            Some(nf) => {
              let n = oracle_canon_value(nf(old, rhs))
              if !oracle_lattice_leq(kind, rhs, n, customs) ||
                !oracle_lattice_leq(kind, n, old, customs) {
                raise DatalogError::make(
                  InvalidLatticeResult,
                  "custom narrow for `\{name}` violates sandwich law",
                )
              }
              n
            }
            None => old
          }
        None =>
          raise DatalogError::make(
            UnknownLattice,
            "unknown custom lattice `\{name}`",
          )
      }
    _ => old
  }
}

///|
fn oracle_ext_min(a : OracleExtBound, b : OracleExtBound) -> OracleExtBound {
  match (a, b) {
    (ONegInf, _) | (_, ONegInf) => ONegInf
    (OPosInf, x) | (x, OPosInf) => x
    (OFin(x), OFin(y)) => OFin(if x < y { x } else { y })
  }
}

///|
fn oracle_ext_max(a : OracleExtBound, b : OracleExtBound) -> OracleExtBound {
  match (a, b) {
    (OPosInf, _) | (_, OPosInf) => OPosInf
    (ONegInf, x) | (x, ONegInf) => x
    (OFin(x), OFin(y)) => OFin(if x > y { x } else { y })
  }
}

///|
fn oracle_sat_lo(b : OracleExtBound) -> Int64? {
  match b {
    ONegInf => None
    OPosInf => Some(@int64.MAX_VALUE)
    OFin(n) =>
      if n < oracle_i64_min_big() {
        None
      } else if n > oracle_i64_max_big() {
        Some(@int64.MAX_VALUE)
      } else {
        Some(n.to_int64())
      }
  }
}

///|
fn oracle_sat_hi(b : OracleExtBound) -> Int64? {
  match b {
    OPosInf => None
    ONegInf => Some(@int64.MIN_VALUE)
    OFin(n) =>
      if n > oracle_i64_max_big() {
        None
      } else if n < oracle_i64_min_big() {
        Some(@int64.MIN_VALUE)
      } else {
        Some(n.to_int64())
      }
  }
}

///|
fn oracle_ext_mul(a : OracleExtBound, b : OracleExtBound) -> OracleExtBound {
  let z = @bigint.BigInt::from_int(0)
  match (a, b) {
    (OFin(x), _) if x == z => OFin(z)
    (_, OFin(y)) if y == z => OFin(z)
    (OFin(x), OFin(y)) => OFin(x * y)
    (ONegInf, ONegInf) | (OPosInf, OPosInf) => OPosInf
    (ONegInf, OPosInf) | (OPosInf, ONegInf) => ONegInf
    (ONegInf, OFin(y)) | (OFin(y), ONegInf) =>
      if y > z {
        ONegInf
      } else {
        OPosInf
      }
    (OPosInf, OFin(y)) | (OFin(y), OPosInf) =>
      if y > z {
        OPosInf
      } else {
        ONegInf
      }
  }
}

///|
fn oracle_iv_arith(
  op : String,
  a : Value,
  b : Value,
) -> Value raise DatalogError {
  match (a, b) {
    (IntervalEmpty, IntervalEmpty | Interval(_))
    | (Interval(_), IntervalEmpty) => IntervalEmpty
    (Interval(lo=l1, hi=h1), Interval(lo=l2, hi=h2)) => {
      let bl1 = match l1 {
        None => ONegInf
        Some(x) => OFin(@bigint.BigInt::from_int64(x))
      }
      let bh1 = match h1 {
        None => OPosInf
        Some(x) => OFin(@bigint.BigInt::from_int64(x))
      }
      let bl2 = match l2 {
        None => ONegInf
        Some(x) => OFin(@bigint.BigInt::from_int64(x))
      }
      let bh2 = match h2 {
        None => OPosInf
        Some(x) => OFin(@bigint.BigInt::from_int64(x))
      }
      match op {
        "iv_add" => {
          let lo = match (bl1, bl2) {
            (OFin(x), OFin(y)) => oracle_sat_lo(OFin(x + y))
            _ => None
          }
          let hi = match (bh1, bh2) {
            (OFin(x), OFin(y)) => oracle_sat_hi(OFin(x + y))
            _ => None
          }
          Interval(lo~, hi~)
        }
        "iv_sub" => {
          let lo = match (bl1, bh2) {
            (OFin(x), OFin(y)) => oracle_sat_lo(OFin(x - y))
            _ => None
          }
          let hi = match (bh1, bl2) {
            (OFin(x), OFin(y)) => oracle_sat_hi(OFin(x - y))
            _ => None
          }
          Interval(lo~, hi~)
        }
        "iv_mul" => {
          let p1 = oracle_ext_mul(bl1, bl2)
          let p2 = oracle_ext_mul(bl1, bh2)
          let p3 = oracle_ext_mul(bh1, bl2)
          let p4 = oracle_ext_mul(bh1, bh2)
          let min_p = oracle_ext_min(
            oracle_ext_min(p1, p2),
            oracle_ext_min(p3, p4),
          )
          let max_p = oracle_ext_max(
            oracle_ext_max(p1, p2),
            oracle_ext_max(p3, p4),
          )
          Interval(lo=oracle_sat_lo(min_p), hi=oracle_sat_hi(max_p))
        }
        _ => abort("unreachable")
      }
    }
    _ => raise DatalogError::type_mismatch("`\{op}` expects Interval arguments")
  }
}

///|
fn new_ref_oracle(
  widen_delay~ : Int32 = 3,
  narrow_iterations~ : Int32 = 0,
  widen_thresholds~ : ArrayView[Int64] = [],
  max_iterations~ : Int32 = 10_000,
) -> RefOracle {
  let clamp = fn(x : Int32) -> Int32 { if x < 0 { 0 } else { x } }
  let ts : Array[Int64] = Array(capacity=widen_thresholds.length())
  for t in widen_thresholds {
    ts.push(t)
  }
  {
    widen_delay: clamp(widen_delay),
    narrow_iterations: clamp(narrow_iterations),
    widen_thresholds: ts,
    max_iterations: clamp(max_iterations),
    schemas: [],
    name_to_idx: Map([]),
    custom_lattices: Map([]),
    custom_fns: Map([]),
    edb_rel: [],
    edb_lat: [],
    rules: [],
    tables: [],
    stats: {
      total_rounds: 0,
      max_stratum_rounds: 0,
      total_facts: 0,
      widening_applied: 0,
      narrowing_applied: 0,
    },
  }
}

///|
fn RefOracle::register_lattice(
  self : RefOracle,
  name : String,
  ops : OracleLatticeOps,
) -> Unit {
  self.custom_lattices[name] = ops
}

///|
fn RefOracle::register_fn(
  self : RefOracle,
  name : String,
  arity : Int32,
  f : (ArrayView[Value]) -> Value raise DatalogError,
) -> Unit {
  self.custom_fns[name] = (arity, f)
}

///|
fn RefOracle::declare_rel_raw(
  self : RefOracle,
  name : String,
  key_cols : Array[(String, ColType)],
  lattice : (String, LatticeKind)?,
) -> Unit raise DatalogError {
  if self.name_to_idx.contains(name) {
    raise DatalogError::make(
      DuplicateDeclaration,
      "duplicate relation `\{name}`",
    )
  }
  let idx = self.schemas.length()
  self.schemas.push({ name, key_cols, lattice, })
  self.name_to_idx[name] = idx
  self.edb_rel.push(Map([]))
  self.edb_lat.push(Map([]))
  self.tables.push({ rel_rows: Map([]), lat_rows: Map([]), })
}

///|
fn RefOracle::eval_expr(
  self : RefOracle,
  expr : Expr,
  env : Map[String, Value],
) -> OracleOutcome raise DatalogError {
  match expr {
    LitInt(i, _) => Val(Int(i))
    LitFloat(d, _) => Val(Float(oracle_canon_float(d)))
    LitBool(b, _) => Val(Bool(b))
    LitStr(s, _) => Val(Str(s))
    LitTop(_) => Val(Top)
    LitIntervalEmpty(_) => Val(IntervalEmpty)
    LitSet(elems, _) => {
      let vals : Array[Value] = Array(capacity=elems.length())
      for e in elems {
        match self.eval_expr(e, env) {
          Skip => return Skip
          Val(v) => vals.push(v)
        }
      }
      let s = oracle_canon_set(vals)
      oracle_check_set_depth(s, 0)
      Val(s)
    }
    Var(name, _) =>
      match env.get(name) {
        Some(v) => Val(v)
        None =>
          raise DatalogError::make(UnboundVariable, "unbound var `\{name}`")
      }
    Unary(Neg, inner, _) =>
      match self.eval_expr(inner, env) {
        Skip => Skip
        Val(Int(i)) => {
          let neg = -@bigint.BigInt::from_int64(i)
          Val(Int(oracle_big_to_i64(neg, "unary -")))
        }
        Val(Float(d)) => Val(Float(oracle_canon_float(-d)))
        _ => raise DatalogError::type_mismatch("unary `-` expects numeric")
      }
    Unary(Not, inner, _) =>
      match self.eval_expr(inner, env) {
        Skip => Skip
        Val(Bool(b)) => Val(Bool(!b))
        _ => raise DatalogError::type_mismatch("unary `!` expects Bool")
      }
    Binary(And, l, r, _) =>
      // Kleene 3VL with left-to-right short-circuit
      match self.eval_expr(l, env) {
        Val(Bool(false)) => Val(Bool(false))
        Val(Bool(true)) =>
          match self.eval_expr(r, env) {
            Skip => Skip
            Val(Bool(b)) => Val(Bool(b))
            _ => raise DatalogError::type_mismatch("`&&` expects Bool")
          }
        Skip =>
          match self.eval_expr(r, env) {
            Val(Bool(false)) => Val(Bool(false))
            Val(Bool(true)) | Skip => Skip
            _ => raise DatalogError::type_mismatch("`&&` expects Bool")
          }
        _ => raise DatalogError::type_mismatch("`&&` expects Bool")
      }
    Binary(Or, l, r, _) =>
      // Kleene 3VL with left-to-right short-circuit
      match self.eval_expr(l, env) {
        Val(Bool(true)) => Val(Bool(true))
        Val(Bool(false)) =>
          match self.eval_expr(r, env) {
            Skip => Skip
            Val(Bool(b)) => Val(Bool(b))
            _ => raise DatalogError::type_mismatch("`||` expects Bool")
          }
        Skip =>
          match self.eval_expr(r, env) {
            Val(Bool(true)) => Val(Bool(true))
            Val(Bool(false)) | Skip => Skip
            _ => raise DatalogError::type_mismatch("`||` expects Bool")
          }
        _ => raise DatalogError::type_mismatch("`||` expects Bool")
      }
    Binary(op, l, r, _) => {
      let lv = match self.eval_expr(l, env) {
        Skip => return Skip
        Val(v) => v
      }
      let rv = match self.eval_expr(r, env) {
        Skip => return Skip
        Val(v) => v
      }
      match op {
        Eq => Val(Bool(oracle_compare_value(lv, rv) == 0))
        Ne => Val(Bool(oracle_compare_value(lv, rv) != 0))
        Lt | Le | Gt | Ge => {
          let cmp = match (lv, rv) {
            (Int(a), Int(b)) => a.compare(b)
            (Float(a), Float(b)) => a.total_compare(b)
            (Str(a), Str(b)) => a.lexical_compare(b)
            _ =>
              raise DatalogError::type_mismatch("ordered comparison mismatch")
          }
          let res = match op {
            Lt => cmp < 0
            Le => cmp <= 0
            Gt => cmp > 0
            Ge => cmp >= 0
            _ => false
          }
          Val(Bool(res))
        }
        In =>
          match rv {
            Set(xs) => Val(Bool(oracle_set_contains(xs, lv)))
            _ => raise DatalogError::type_mismatch("`in` expects Set")
          }
        NotIn =>
          match rv {
            Set(xs) => Val(Bool(!oracle_set_contains(xs, lv)))
            _ => raise DatalogError::type_mismatch("`not in` expects Set")
          }
        Add =>
          match (lv, rv) {
            (Int(a), Int(b)) => {
              let s = @bigint.BigInt::from_int64(a) +
                @bigint.BigInt::from_int64(b)
              Val(Int(oracle_big_to_i64(s, "add")))
            }
            (Float(a), Float(b)) => Val(Float(oracle_canon_float(a + b)))
            _ => raise DatalogError::type_mismatch("`+` type mismatch")
          }
        Sub =>
          match (lv, rv) {
            (Int(a), Int(b)) => {
              let d = @bigint.BigInt::from_int64(a) -
                @bigint.BigInt::from_int64(b)
              Val(Int(oracle_big_to_i64(d, "sub")))
            }
            (Float(a), Float(b)) => Val(Float(oracle_canon_float(a - b)))
            _ => raise DatalogError::type_mismatch("`-` type mismatch")
          }
        Mul =>
          match (lv, rv) {
            (Int(a), Int(b)) => {
              let p = @bigint.BigInt::from_int64(a) *
                @bigint.BigInt::from_int64(b)
              Val(Int(oracle_big_to_i64(p, "mul")))
            }
            (Float(a), Float(b)) => Val(Float(oracle_canon_float(a * b)))
            _ => raise DatalogError::type_mismatch("`*` type mismatch")
          }
        Div =>
          match (lv, rv) {
            (Int(a), Int(b)) => {
              if b == 0L {
                raise DatalogError::division_by_zero("Int64 division by zero")
              }
              let q = @bigint.BigInt::from_int64(a) /
                @bigint.BigInt::from_int64(b)
              Val(Int(oracle_big_to_i64(q, "div")))
            }
            (Float(a), Float(b)) => {
              if b == 0.0 {
                raise DatalogError::division_by_zero("Float division by zero")
              }
              Val(Float(oracle_canon_float(a / b)))
            }
            _ => raise DatalogError::type_mismatch("`/` type mismatch")
          }
        Mod =>
          match (lv, rv) {
            (Int(a), Int(b)) => {
              if b == 0L {
                raise DatalogError::division_by_zero("Int64 modulo by zero")
              }
              if a == @int64.MIN_VALUE && b == -1L {
                raise DatalogError::integer_overflow(
                  "Int64 modulo overflow: MIN_VALUE % -1",
                )
              }
              let rem = @bigint.BigInt::from_int64(a) %
                @bigint.BigInt::from_int64(b)
              Val(Int(oracle_big_to_i64(rem, "mod")))
            }
            _ => raise DatalogError::type_mismatch("`%` expects Int")
          }
        _ => abort("unreachable")
      }
    }
    Call(name, args, _) => {
      let vals : Array[Value] = Array(capacity=args.length())
      for a in args {
        match self.eval_expr(a, env) {
          Skip => return Skip
          Val(v) => vals.push(v)
        }
      }
      self.eval_call(name, vals)
    }
  }
}

///|
fn oracle_str_ends_with(s : String, suf : String) -> Bool {
  let n = s.length()
  let m = suf.length()
  if m > n {
    return false
  }
  let off = n - m
  for i = 0; i < m; i = i + 1 {
    if s.unsafe_get(off + i) != suf.unsafe_get(i) {
      return false
    }
  }
  true
}

///|
fn oracle_str_ascii_case(s : String, to_upper : Bool) -> String {
  let n = s.length()
  let buf = StringBuilder(capacity=n)
  let mut run = 0
  for i = 0; i < n; i = i + 1 {
    let u = s.unsafe_get(i)
    let mapped : UInt16 = if to_upper {
      if u >= 'a' && u <= 'z' {
        (u.to_int() - 32).to_uint16()
      } else {
        u
      }
    } else if u >= 'A' && u <= 'Z' {
      (u.to_int() + 32).to_uint16()
    } else {
      u
    }
    if mapped != u {
      if i > run {
        buf.write_view(s.unsafe_view(start=run, end=i))
      }
      buf.write_char(mapped.to_int().unsafe_to_char())
      run = i + 1
    }
  }
  if run < n {
    buf.write_view(s.unsafe_view(start=run, end=n))
  }
  buf.to_string()
}

///|
fn oracle_str_trim(s : String) -> String {
  let n = s.length()
  let is_ws = fn(u : UInt16) -> Bool {
    u == ' ' || u == '\t' || u == '\n' || u == '\r'
  }
  let mut lo = 0
  while lo < n && is_ws(s.unsafe_get(lo)) {
    lo += 1
  }
  let mut hi = n
  while hi > lo && is_ws(s.unsafe_get(hi - 1)) {
    hi -= 1
  }
  s.unsafe_view(start=lo, end=hi).to_owned()
}

///|
fn oracle_str_find_from(s : String, sub : String, start : Int32) -> Int32 {
  let n = s.length()
  let m = sub.length()
  if m == 0 {
    return if start <= n { start } else { -1 }
  }
  if start < 0 || start + m > n {
    return -1
  }
  let last = n - m
  for i = start; i <= last; i = i + 1 {
    let mut ok = true
    for j = 0; j < m; j = j + 1 {
      if s.unsafe_get(i + j) != sub.unsafe_get(j) {
        ok = false
        break
      }
    }
    if ok {
      return i
    }
  }
  -1
}

///|
fn oracle_str_last_index_of(s : String, sub : String) -> Int64 {
  let n = s.length()
  let m = sub.length()
  if m == 0 {
    return n.to_int64()
  }
  if m > n {
    return -1L
  }
  for i = n - m; i >= 0; i = i - 1 {
    let mut ok = true
    for j = 0; j < m; j = j + 1 {
      if s.unsafe_get(i + j) != sub.unsafe_get(j) {
        ok = false
        break
      }
    }
    if ok {
      return i.to_int64()
    }
  }
  -1L
}

///|
fn oracle_str_slice(s : String, start : Int64, end : Int64) -> String {
  let n = s.length()
  let n64 = n.to_int64()
  let lo = if start <= 0L {
    0
  } else if start >= n64 {
    n
  } else {
    start.to_int()
  }
  let hi = if end <= 0L {
    0
  } else if end >= n64 {
    n
  } else {
    end.to_int()
  }
  if lo >= hi {
    ""
  } else {
    s.unsafe_view(start=lo, end=hi).to_owned()
  }
}

///|
fn oracle_str_split_set(s : String, sep : String) -> Value {
  let n = s.length()
  let m = sep.length()
  let parts : Array[Value] = []
  if m == 0 {
    let mut i = 0
    while i < n {
      let u = s.unsafe_get(i)
      let step = if u >= 0xD800 && u <= 0xDBFF && i + 1 < n {
        let lo = s.unsafe_get(i + 1)
        if lo >= 0xDC00 && lo <= 0xDFFF {
          2
        } else {
          1
        }
      } else {
        1
      }
      parts.push(Str(s.unsafe_view(start=i, end=i + step).to_owned()))
      i += step
    }
    return oracle_canon_set(parts)
  }
  let mut cur = 0
  while cur <= n {
    let hit = oracle_str_find_from(s, sep, cur)
    if hit < 0 {
      parts.push(Str(s.unsafe_view(start=cur, end=n).to_owned()))
      break
    }
    parts.push(Str(s.unsafe_view(start=cur, end=hit).to_owned()))
    cur = hit + m
  }
  oracle_canon_set(parts)
}

///|
fn oracle_parse_int_ascii(s : String) -> Int64? {
  let n = s.length()
  if n == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  let c0 = s.unsafe_get(0)
  if c0 == '-' {
    neg = true
    i = 1
  } else if c0 == '+' {
    i = 1
  }
  if i >= n {
    return None
  }
  for p = i; p < n; p = p + 1 {
    let u = s.unsafe_get(p)
    if u < '0' || u > '9' {
      return None
    }
  }
  while i < n && s.unsafe_get(i) == '0' {
    i += 1
  }
  if i == n {
    return Some(0L)
  }
  if n - i > 19 {
    return None
  }
  let ten = @bigint.BigInt::from_int(10)
  let mut acc = @bigint.BigInt::from_int(0)
  for p = i; p < n; p = p + 1 {
    let d = s.unsafe_get(p).to_int() - 48
    acc = acc * ten + @bigint.BigInt::from_int(d)
  }
  let signed = if neg { -acc } else { acc }
  if signed < oracle_i64_min_big() || signed > oracle_i64_max_big() {
    None
  } else {
    Some(signed.to_int64())
  }
}

///|
fn RefOracle::eval_call(
  self : RefOracle,
  name : String,
  args : Array[Value],
) -> OracleOutcome raise DatalogError {
  let expected_arity = match name {
    "iv_empty" | "iv_top" => 0
    "iv_point"
    | "iv_le"
    | "iv_ge"
    | "iv_lt"
    | "iv_gt"
    | "iv_is_empty"
    | "iv_not_empty"
    | "iv_is_bounded"
    | "iv_lo"
    | "iv_hi"
    | "size"
    | "is_top"
    | "flat"
    | "flat_unwrap"
    | "to_float"
    | "to_int"
    | "abs"
    | "str_len"
    | "str_lower"
    | "str_upper"
    | "str_trim"
    | "to_str"
    | "parse_int" => 1
    "iv"
    | "iv_meet"
    | "iv_join"
    | "iv_lo_le"
    | "iv_hi_ge"
    | "iv_contains"
    | "iv_add"
    | "iv_sub"
    | "iv_mul"
    | "union"
    | "intersect"
    | "diff"
    | "is_subset"
    | "flat_add"
    | "flat_sub"
    | "flat_mul"
    | "min_val"
    | "max_val"
    | "str_concat"
    | "str_contains"
    | "str_starts_with"
    | "str_ends_with"
    | "str_index_of"
    | "str_last_index_of"
    | "str_split_set" => 2
    "str_slice" => 3
    _ => -1
  }
  if expected_arity >= 0 && args.length() != expected_arity {
    raise DatalogError::type_mismatch(
      "built-in `\{name}` expects \{expected_arity} arg(s), got \{args.length()}",
    )
  }
  match name {
    "iv" =>
      match (args[0], args[1]) {
        (Int(lo), Int(hi)) =>
          Val(
            if lo > hi {
              IntervalEmpty
            } else {
              Interval(lo=Some(lo), hi=Some(hi))
            },
          )
        _ => raise DatalogError::type_mismatch("`iv` expects (Int, Int)")
      }
    "iv_point" =>
      match args[0] {
        Int(x) => Val(Interval(lo=Some(x), hi=Some(x)))
        _ => raise DatalogError::type_mismatch("`iv_point` expects Int")
      }
    "iv_empty" => Val(IntervalEmpty)
    "iv_top" => Val(Interval(lo=None, hi=None))
    "iv_le" =>
      match args[0] {
        Int(k) => Val(oracle_from_lattice_interval(@lattice.Interval::le(k)))
        _ => raise DatalogError::type_mismatch("`iv_le` expects Int")
      }
    "iv_ge" =>
      match args[0] {
        Int(k) => Val(oracle_from_lattice_interval(@lattice.Interval::ge(k)))
        _ => raise DatalogError::type_mismatch("`iv_ge` expects Int")
      }
    "iv_lt" =>
      match args[0] {
        Int(k) => Val(oracle_from_lattice_interval(@lattice.Interval::lt(k)))
        _ => raise DatalogError::type_mismatch("`iv_lt` expects Int")
      }
    "iv_gt" =>
      match args[0] {
        Int(k) => Val(oracle_from_lattice_interval(@lattice.Interval::gt(k)))
        _ => raise DatalogError::type_mismatch("`iv_gt` expects Int")
      }
    "iv_meet" => {
      let ia = oracle_to_lattice_interval(args[0])
      let ib = oracle_to_lattice_interval(args[1])
      Val(oracle_from_lattice_interval(ia.meet(ib)))
    }
    "iv_join" => {
      let ia = oracle_to_lattice_interval(args[0])
      let ib = oracle_to_lattice_interval(args[1])
      Val(oracle_from_lattice_interval(@lattice.Lattice::join(ia, ib)))
    }
    "iv_is_empty" =>
      match args[0] {
        IntervalEmpty => Val(Bool(true))
        Interval(_) => Val(Bool(false))
        _ => raise DatalogError::type_mismatch("`iv_is_empty` expects Interval")
      }
    "iv_not_empty" =>
      match args[0] {
        IntervalEmpty => Val(Bool(false))
        Interval(_) => Val(Bool(true))
        _ =>
          raise DatalogError::type_mismatch("`iv_not_empty` expects Interval")
      }
    "iv_is_bounded" =>
      match args[0] {
        Interval(lo=Some(_), hi=Some(_)) => Val(Bool(true))
        IntervalEmpty | Interval(_) => Val(Bool(false))
        _ =>
          raise DatalogError::type_mismatch("`iv_is_bounded` expects Interval")
      }
    "iv_lo" =>
      match args[0] {
        Interval(lo=Some(a), ..) => Val(Int(a))
        IntervalEmpty | Interval(lo=None, ..) => Skip
        _ => raise DatalogError::type_mismatch("`iv_lo` expects Interval")
      }
    "iv_hi" =>
      match args[0] {
        Interval(hi=Some(b), ..) => Val(Int(b))
        IntervalEmpty | Interval(hi=None, ..) => Skip
        _ => raise DatalogError::type_mismatch("`iv_hi` expects Interval")
      }
    "iv_lo_le" =>
      match (args[0], args[1]) {
        (IntervalEmpty, Int(_)) => Val(Bool(false))
        (Interval(lo=None, ..), Int(_)) => Val(Bool(true))
        (Interval(lo=Some(a), ..), Int(k)) => Val(Bool(a <= k))
        _ =>
          raise DatalogError::type_mismatch(
            "`iv_lo_le` expects (Interval, Int)",
          )
      }
    "iv_hi_ge" =>
      match (args[0], args[1]) {
        (IntervalEmpty, Int(_)) => Val(Bool(false))
        (Interval(hi=None, ..), Int(_)) => Val(Bool(true))
        (Interval(hi=Some(b), ..), Int(k)) => Val(Bool(b >= k))
        _ =>
          raise DatalogError::type_mismatch(
            "`iv_hi_ge` expects (Interval, Int)",
          )
      }
    "iv_contains" =>
      match (args[0], args[1]) {
        (IntervalEmpty, Int(_)) => Val(Bool(false))
        (Interval(lo~, hi~), Int(x)) => {
          let ok_lo = match lo {
            None => true
            Some(a) => x >= a
          }
          let ok_hi = match hi {
            None => true
            Some(b) => x <= b
          }
          Val(Bool(ok_lo && ok_hi))
        }
        _ =>
          raise DatalogError::type_mismatch(
            "`iv_contains` expects (Interval, Int)",
          )
      }
    "iv_add" | "iv_sub" | "iv_mul" =>
      Val(oracle_iv_arith(name, args[0], args[1]))
    "union" =>
      match (args[0], args[1]) {
        (Set(a), Set(b)) => Val(oracle_set_union(a, b))
        _ => raise DatalogError::type_mismatch("`union` expects (Set, Set)")
      }
    "intersect" =>
      match (args[0], args[1]) {
        (Set(a), Set(b)) => Val(oracle_set_intersect(a, b))
        _ => raise DatalogError::type_mismatch("`intersect` expects (Set, Set)")
      }
    "diff" =>
      match (args[0], args[1]) {
        (Set(a), Set(b)) => Val(oracle_set_diff(a, b))
        _ => raise DatalogError::type_mismatch("`diff` expects (Set, Set)")
      }
    "is_subset" =>
      match (args[0], args[1]) {
        (Set(a), Set(b)) => {
          let mut ok = true
          for x in a {
            if !oracle_set_contains(b, x) {
              ok = false
              break
            }
          }
          Val(Bool(ok))
        }
        _ => raise DatalogError::type_mismatch("`is_subset` expects (Set, Set)")
      }
    "size" =>
      match args[0] {
        Set(xs) => Val(Int(xs.length().to_int64()))
        _ => raise DatalogError::type_mismatch("`size` expects Set")
      }
    "is_top" => Val(Bool(args[0] == Top))
    "flat" => Val(args[0])
    "flat_unwrap" => if args[0] == Top { Skip } else { Val(args[0]) }
    "flat_add" | "flat_sub" | "flat_mul" => {
      let a = args[0]
      let b = args[1]
      // Validate BOTH operands BEFORE zero absorption (`flat_mul("oops", 0)` MUST raise TypeMismatch)
      let a_ok = a is (Top | Int(_) | Float(_))
      let b_ok = b is (Top | Int(_) | Float(_))
      if !a_ok || !b_ok {
        raise DatalogError::type_mismatch("`\{name}` expects numeric or Top")
      }
      if name == "flat_mul" {
        match (a, b) {
          (Top, Int(0L)) | (Int(0L), Top) => return Val(Int(0L))
          (Top, Float(d)) | (Float(d), Top) if d == 0.0 =>
            return Val(Float(0.0))
          _ => ()
        }
      }
      if a == Top || b == Top {
        return Val(Top)
      }
      match (name, a, b) {
        ("flat_add", Int(x), Int(y)) =>
          Val(
            Int(
              oracle_big_to_i64(
                @bigint.BigInt::from_int64(x) + @bigint.BigInt::from_int64(y),
                "flat_add",
              ),
            ),
          )
        ("flat_sub", Int(x), Int(y)) =>
          Val(
            Int(
              oracle_big_to_i64(
                @bigint.BigInt::from_int64(x) - @bigint.BigInt::from_int64(y),
                "flat_sub",
              ),
            ),
          )
        ("flat_mul", Int(x), Int(y)) =>
          Val(
            Int(
              oracle_big_to_i64(
                @bigint.BigInt::from_int64(x) * @bigint.BigInt::from_int64(y),
                "flat_mul",
              ),
            ),
          )
        ("flat_add", Float(x), Float(y)) =>
          Val(Float(oracle_canon_float(x + y)))
        ("flat_sub", Float(x), Float(y)) =>
          Val(Float(oracle_canon_float(x - y)))
        ("flat_mul", Float(x), Float(y)) =>
          Val(Float(oracle_canon_float(x * y)))
        _ =>
          raise DatalogError::type_mismatch(
            "`\{name}` cannot mix Int and Float",
          )
      }
    }
    "to_float" =>
      match args[0] {
        Int(i) => Val(Float(oracle_canon_float(i.to_double())))
        _ => raise DatalogError::type_mismatch("`to_float` expects Int")
      }
    "to_int" =>
      match args[0] {
        Float(d) => {
          let c = oracle_canon_float(d)
          if c < -9223372036854775808.0 || c >= 9223372036854775808.0 {
            raise DatalogError::integer_overflow(
              "`to_int` out of Int64 range: \{c}",
            )
          }
          Val(Int(c.trunc().to_int64()))
        }
        _ => raise DatalogError::type_mismatch("`to_int` expects Float")
      }
    "abs" =>
      match args[0] {
        Int(i) =>
          Val(
            Int(oracle_big_to_i64(@bigint.BigInt::from_int64(i).abs(), "abs")),
          )
        Float(d) => Val(Float(oracle_canon_float(if d < 0.0 { -d } else { d })))
        _ => raise DatalogError::type_mismatch("`abs` expects numeric")
      }
    "min_val" =>
      match (args[0], args[1]) {
        (Int(a), Int(b)) => Val(Int(if a < b { a } else { b }))
        (Float(a), Float(b)) => Val(Float(if a < b { a } else { b }))
        _ =>
          raise DatalogError::type_mismatch(
            "`min_val` expects matching numerics",
          )
      }
    "max_val" =>
      match (args[0], args[1]) {
        (Int(a), Int(b)) => Val(Int(if a > b { a } else { b }))
        (Float(a), Float(b)) => Val(Float(if a > b { a } else { b }))
        _ =>
          raise DatalogError::type_mismatch(
            "`max_val` expects matching numerics",
          )
      }
    "str_len" =>
      // UTF-16 code units (O(1), lone-surrogate safe; matches MoonBit `String::length()`)
      match args[0] {
        Str(s) => Val(Int(s.length().to_int64()))
        _ => raise DatalogError::type_mismatch("`str_len` expects Str")
      }
    "str_concat" =>
      match (args[0], args[1]) {
        (Str(a), Str(b)) => Val(Str(a + b))
        _ =>
          raise DatalogError::type_mismatch("`str_concat` expects (Str, Str)")
      }
    "str_contains" =>
      match (args[0], args[1]) {
        (Str(a), Str(b)) => Val(Bool(a.contains(b)))
        _ =>
          raise DatalogError::type_mismatch("`str_contains` expects (Str, Str)")
      }
    "str_starts_with" =>
      match (args[0], args[1]) {
        (Str(a), Str(b)) => Val(Bool(a.has_prefix(b)))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_starts_with` expects (Str, Str)",
          )
      }
    "str_ends_with" =>
      match (args[0], args[1]) {
        (Str(a), Str(b)) => Val(Bool(oracle_str_ends_with(a, b)))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_ends_with` expects (Str, Str)",
          )
      }
    "str_lower" =>
      match args[0] {
        Str(s) => Val(Str(oracle_str_ascii_case(s, false)))
        _ => raise DatalogError::type_mismatch("`str_lower` expects Str")
      }
    "str_upper" =>
      match args[0] {
        Str(s) => Val(Str(oracle_str_ascii_case(s, true)))
        _ => raise DatalogError::type_mismatch("`str_upper` expects Str")
      }
    "str_trim" =>
      match args[0] {
        Str(s) => Val(Str(oracle_str_trim(s)))
        _ => raise DatalogError::type_mismatch("`str_trim` expects Str")
      }
    "str_index_of" =>
      match (args[0], args[1]) {
        (Str(a), Str(b)) => Val(Int(oracle_str_find_from(a, b, 0).to_int64()))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_index_of` expects (Str, Str)",
          )
      }
    "str_last_index_of" =>
      match (args[0], args[1]) {
        (Str(a), Str(b)) => Val(Int(oracle_str_last_index_of(a, b)))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_last_index_of` expects (Str, Str)",
          )
      }
    "str_slice" =>
      match (args[0], args[1], args[2]) {
        (Str(s), Int(st), Int(en)) => Val(Str(oracle_str_slice(s, st, en)))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_slice` expects (Str, Int, Int)",
          )
      }
    "str_split_set" =>
      match (args[0], args[1]) {
        (Str(s), Str(sep)) => Val(oracle_str_split_set(s, sep))
        _ =>
          raise DatalogError::type_mismatch(
            "`str_split_set` expects (Str, Str)",
          )
      }
    "to_str" =>
      match args[0] {
        Str(s) => Val(Str(s))
        other => Val(Str(oracle_format_val(other)))
      }
    "parse_int" =>
      match args[0] {
        Str(s) =>
          match oracle_parse_int_ascii(s) {
            Some(i) => Val(Int(i))
            None => Skip
          }
        _ => raise DatalogError::type_mismatch("`parse_int` expects Str")
      }
    _ =>
      match self.custom_fns.get(name) {
        Some((arity, f)) => {
          if arity >= 0 && args.length() != arity {
            raise DatalogError::type_mismatch(
              "custom fn `\{name}` arity mismatch",
            )
          }
          Val(oracle_canon_value(f(args)))
        }
        None =>
          raise DatalogError::make(
            UnknownFunction,
            "unknown function `\{name}`",
          )
      }
  }
}

///|
fn oracle_resolve_body(
  body : Array[BodyItem],
  name_to_idx : Map[String, Int32],
) -> Array[BodyItem] raise DatalogError {
  let out : Array[BodyItem] = Array(capacity=body.length())
  for item in body {
    match item {
      Filter(Call(name, args, sp)) if name_to_idx.contains(name) => {
        let pats : Array[Pattern] = Array(capacity=args.length())
        for a in args {
          match a {
            Var(v, s) => pats.push(Var(v, s))
            LitInt(i, s) => pats.push(LitInt(i, s))
            LitFloat(d, s) => pats.push(LitFloat(d, s))
            LitBool(b, s) => pats.push(LitBool(b, s))
            LitStr(st, s) => pats.push(LitStr(st, s))
            LitTop(s) => pats.push(LitTop(s))
            LitIntervalEmpty(s) => pats.push(LitIntervalEmpty(s))
            _ =>
              raise DatalogError::make(
                Syntax,
                "complex expr inside body atom `\{name}`",
              )
          }
        }
        out.push(PosAtom({ rel: name, keys: pats, lat_val: None, span: sp, }))
      }
      _ => out.push(item)
    }
  }
  out
}

///|
/// Atomically loads declarations, rules, and ground facts into `RefOracle`.
/// On any failure (including runtime arithmetic errors in ground facts),
/// zero declarations, rules, or facts are committed.
fn RefOracle::load_program(
  self : RefOracle,
  source : String,
) -> Unit raise DatalogError {
  let ast = parse_program(source)
  // Stage declarations into temporary lookup map
  let tmp_name_to_idx : Map[String, Int32] = Map([])
  self.name_to_idx.each(fn(k, v) { tmp_name_to_idx[k] = v })
  let tmp_schemas : Array[OracleRelDecl] = []
  for s in self.schemas {
    tmp_schemas.push(s)
  }
  let new_decls : Array[OracleRelDecl] = []
  let new_facts : Array[FactStmt] = []
  let raw_rules : Array[RuleStmt] = []
  for stmt in ast.stmts {
    match stmt {
      Rel(d) => {
        if tmp_name_to_idx.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate `\{d.name}`",
          )
        }
        let cols : Array[(String, ColType)] = []
        for c in d.cols {
          cols.push((c.name, c.ty))
        }
        let decl : OracleRelDecl = {
          name: d.name,
          key_cols: cols,
          lattice: None,
        }
        tmp_name_to_idx[d.name] = tmp_schemas.length()
        tmp_schemas.push(decl)
        new_decls.push(decl)
      }
      Lat(d) => {
        if tmp_name_to_idx.contains(d.name) {
          raise DatalogError::make(
            DuplicateDeclaration,
            "duplicate `\{d.name}`",
          )
        }
        let cols : Array[(String, ColType)] = []
        for c in d.key_cols {
          cols.push((c.name, c.ty))
        }
        let decl : OracleRelDecl = {
          name: d.name,
          key_cols: cols,
          lattice: Some((d.val_name, d.lattice)),
        }
        tmp_name_to_idx[d.name] = tmp_schemas.length()
        tmp_schemas.push(decl)
        new_decls.push(decl)
      }
      Fact(f) => new_facts.push(f)
      Rule(r) => raw_rules.push(r)
    }
  }
  // Resolve new rules purely and validate atom arities/relation existence
  let resolved_rules : Array[RuleStmt] = []
  for r in raw_rules {
    let body = oracle_resolve_body(r.body, tmp_name_to_idx)
    let hid = match tmp_name_to_idx.get(r.head.rel) {
      Some(id) => id
      None =>
        raise DatalogError::make(UnknownRelation, "unknown `\{r.head.rel}`")
    }
    let hsch = tmp_schemas[hid]
    if r.head.keys.length() != hsch.key_cols.length() ||
      (r.head.lat_val is Some(_)) != (hsch.lattice is Some(_)) {
      raise DatalogError::type_mismatch(
        "arity mismatch on head `\{r.head.rel}`",
      )
    }
    for item in body {
      match item {
        PosAtom(a) | NegAtom(a, _) | AggBind(atom=a, ..) => {
          let aid = match tmp_name_to_idx.get(a.rel) {
            Some(id) => id
            None =>
              raise DatalogError::make(UnknownRelation, "unknown `\{a.rel}`")
          }
          let asch = tmp_schemas[aid]
          if a.keys.length() != asch.key_cols.length() ||
            (a.lat_val is Some(_)) != (asch.lattice is Some(_)) {
            raise DatalogError::type_mismatch(
              "arity mismatch on body atom `\{a.rel}`",
            )
          }
        }
        _ => ()
      }
    }
    resolved_rules.push({ head: r.head, body, span: r.span, })
  }
  // Stage ground facts (FactStmt `Skip` silently skipped; hard error aborts commit!)
  let empty_env : Map[String, Value] = Map([])
  let staged_facts : Array[(Int32, Array[Value], Value?)] = []
  for f in new_facts {
    let rid = match tmp_name_to_idx.get(f.rel) {
      Some(id) => id
      None => raise DatalogError::make(UnknownRelation, "unknown `\{f.rel}`")
    }
    let sch = tmp_schemas[rid]
    if f.keys.length() != sch.key_cols.length() ||
      (f.lat_val is Some(_)) != (sch.lattice is Some(_)) {
      raise DatalogError::type_mismatch("arity mismatch on fact `\{f.rel}`")
    }
    let keys : Array[Value] = []
    let mut skipped = false
    for ci = 0; ci < f.keys.length(); ci = ci + 1 {
      match self.eval_expr(f.keys[ci], empty_env) {
        Skip => {
          skipped = true
          break
        }
        Val(v) => {
          let cv = oracle_canon_value(v)
          oracle_check_col_type(sch.key_cols[ci].1, cv, f.rel)
          keys.push(cv)
        }
      }
    }
    if skipped {
      continue
    }
    let lval : Value? = match (sch.lattice, f.lat_val) {
      (Some((_, lk)), Some(ve)) =>
        match self.eval_expr(ve, empty_env) {
          Skip => continue
          Val(v) => {
            let cv = oracle_canon_value(v)
            oracle_check_lattice_val(lk, cv, f.rel)
            Some(cv)
          }
        }
      _ => None
    }
    staged_facts.push((rid, keys, lval))
  }
  // Commit atomically
  for d in new_decls {
    self.declare_rel_raw(d.name, d.key_cols, d.lattice)
  }
  for r in resolved_rules {
    self.rules.push(r)
  }
  for sf in staged_facts {
    let (rid, keys, lval) = sf
    ignore(self.insert_edb_raw(rid, keys, lval))
  }
}

///|
fn RefOracle::insert_edb_raw(
  self : RefOracle,
  rid : Int32,
  keys : Array[Value],
  lval : Value?,
) -> Bool {
  let k_enc = oracle_encode_tuple(keys)
  match lval {
    None =>
      if self.edb_rel[rid].contains(k_enc) {
        false
      } else {
        self.edb_rel[rid][k_enc] = keys
        true
      }
    Some(v) => {
      let v_enc = oracle_encode_single(v)
      match self.edb_lat[rid].get(k_enc) {
        Some((_, vmap)) =>
          if vmap.contains(v_enc) {
            false
          } else {
            vmap[v_enc] = v
            true
          }
        None => {
          let vmap : Map[String, Value] = Map([])
          vmap[v_enc] = v
          self.edb_lat[rid][k_enc] = (keys, vmap)
          true
        }
      }
    }
  }
}

///|
fn RefOracle::add_fact(
  self : RefOracle,
  rel : String,
  tuple : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = match self.name_to_idx.get(rel) {
    Some(id) => id
    None => raise DatalogError::make(UnknownRelation, "unknown `\{rel}`")
  }
  let sch = self.schemas[rid]
  match sch.lattice {
    None => {
      if tuple.length() != sch.key_cols.length() {
        raise DatalogError::type_mismatch("arity mismatch on `\{rel}`")
      }
      let keys : Array[Value] = []
      for i = 0; i < tuple.length(); i = i + 1 {
        let cv = oracle_canon_value(tuple[i])
        oracle_check_col_type(sch.key_cols[i].1, cv, rel)
        keys.push(cv)
      }
      self.insert_edb_raw(rid, keys, None)
    }
    Some((_, lk)) => {
      let klen = sch.key_cols.length()
      if tuple.length() != klen + 1 {
        raise DatalogError::type_mismatch("arity mismatch on `\{rel}`")
      }
      let keys : Array[Value] = []
      for i = 0; i < klen; i = i + 1 {
        let cv = oracle_canon_value(tuple[i])
        oracle_check_col_type(sch.key_cols[i].1, cv, rel)
        keys.push(cv)
      }
      let lv = oracle_canon_value(tuple[klen])
      oracle_check_lattice_val(lk, lv, rel)
      self.insert_edb_raw(rid, keys, Some(lv))
    }
  }
}

///|
fn RefOracle::retract(
  self : RefOracle,
  rel : String,
  tuple : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = match self.name_to_idx.get(rel) {
    Some(id) => id
    None => raise DatalogError::make(UnknownRelation, "unknown `\{rel}`")
  }
  let sch = self.schemas[rid]
  match sch.lattice {
    None => {
      if tuple.length() != sch.key_cols.length() {
        raise DatalogError::type_mismatch("arity mismatch on retract `\{rel}`")
      }
      let keys : Array[Value] = []
      for x in tuple {
        keys.push(oracle_canon_value(x))
      }
      let k_enc = oracle_encode_tuple(keys)
      if self.edb_rel[rid].contains(k_enc) {
        self.edb_rel[rid].remove(k_enc)
        true
      } else {
        false
      }
    }
    Some(_) => {
      let klen = sch.key_cols.length()
      if tuple.length() != klen + 1 {
        raise DatalogError::type_mismatch("arity mismatch on retract `\{rel}`")
      }
      let keys : Array[Value] = []
      for i = 0; i < klen; i = i + 1 {
        keys.push(oracle_canon_value(tuple[i]))
      }
      let lv = oracle_canon_value(tuple[klen])
      let k_enc = oracle_encode_tuple(keys)
      let v_enc = oracle_encode_single(lv)
      match self.edb_lat[rid].get(k_enc) {
        Some((_, vmap)) =>
          if vmap.contains(v_enc) {
            vmap.remove(v_enc)
            if vmap.length() == 0 {
              self.edb_lat[rid].remove(k_enc)
            }
            true
          } else {
            false
          }
        None => false
      }
    }
  }
}

///|
fn RefOracle::retract_key(
  self : RefOracle,
  rel : String,
  key : ArrayView[Value],
) -> Bool raise DatalogError {
  let rid = match self.name_to_idx.get(rel) {
    Some(id) => id
    None => raise DatalogError::make(UnknownRelation, "unknown `\{rel}`")
  }
  let sch = self.schemas[rid]
  if key.length() != sch.key_cols.length() {
    raise DatalogError::type_mismatch(
      "key arity mismatch on retract_key `\{rel}`",
    )
  }
  let keys : Array[Value] = []
  for x in key {
    keys.push(oracle_canon_value(x))
  }
  let k_enc = oracle_encode_tuple(keys)
  match sch.lattice {
    None =>
      if self.edb_rel[rid].contains(k_enc) {
        self.edb_rel[rid].remove(k_enc)
        true
      } else {
        false
      }
    Some(_) =>
      if self.edb_lat[rid].contains(k_enc) {
        self.edb_lat[rid].remove(k_enc)
        true
      } else {
        false
      }
  }
}

///|
/// Independent Kosaraju SCC stratification over `self.rules` (leaf strata first).
fn RefOracle::compute_strata(
  self : RefOracle,
) -> (Array[Array[Int32]], Array[Int32]) {
  let n = self.schemas.length()
  // Directed edge `u -> v` means `v` depends on `u` (so `u` must be evaluated before `v`).
  let fwd : Array[Array[Int32]] = Array::makei(n, fn(_) { [] })
  let rev : Array[Array[Int32]] = Array::makei(n, fn(_) { [] })
  for r in self.rules {
    let to_id = self.name_to_idx[r.head.rel]
    for item in r.body {
      let from_name : String? = match item {
        PosAtom(a) | NegAtom(a, _) | AggBind(atom=a, ..) => Some(a.rel)
        _ => None
      }
      if from_name is Some(fnm) {
        let from_id = self.name_to_idx[fnm]
        fwd[from_id].push(to_id)
        rev[to_id].push(from_id)
      }
    }
  }
  let visited = Array::make(n, false)
  let finish : Array[Int32] = []
  fn dfs1(u : Int32) -> Unit {
    visited[u] = true
    for v in fwd[u] {
      if !visited[v] {
        dfs1(v)
      }
    }
    finish.push(u)
  }
  for i = 0; i < n; i = i + 1 {
    if !visited[i] {
      dfs1(i)
    }
  }
  let comp_of = Array::make(n, -1)
  let sccs : Array[Array[Int32]] = []
  fn dfs2(u : Int32, cid : Int32, bucket : Array[Int32]) -> Unit {
    comp_of[u] = cid
    bucket.push(u)
    for v in rev[u] {
      if comp_of[v] == -1 {
        dfs2(v, cid, bucket)
      }
    }
  }
  // Reverse finish order visits source (leaf dependency) SCCs first!
  for i = finish.length() - 1; i >= 0; i = i - 1 {
    let u = finish[i]
    if comp_of[u] == -1 {
      let bucket : Array[Int32] = []
      dfs2(u, sccs.length(), bucket)
      bucket.sort()
      sccs.push(bucket)
    }
  }
  (sccs, comp_of)
}

///|
fn oracle_match_pattern(
  pat : Pattern,
  val : Value,
  env : Map[String, Value],
) -> Bool raise DatalogError {
  match pat {
    Wildcard(_) => true
    Var(name, _) =>
      match env.get(name) {
        Some(prev) => oracle_compare_value(prev, val) == 0
        None => {
          env[name] = val
          true
        }
      }
    LitInt(i, _) => oracle_compare_value(Int(i), val) == 0
    LitFloat(d, _) =>
      oracle_compare_value(Float(oracle_canon_float(d)), val) == 0
    LitBool(b, _) => oracle_compare_value(Bool(b), val) == 0
    LitStr(s, _) => oracle_compare_value(Str(s), val) == 0
    LitTop(_) => val == Top
    LitIntervalEmpty(_) => val == IntervalEmpty
  }
}

///|
fn RefOracle::table_rows_snapshot(
  self : RefOracle,
  rid : Int32,
) -> Array[(Array[Value], Value?)] {
  let sch = self.schemas[rid]
  let out : Array[(Array[Value], Value?)] = []
  match sch.lattice {
    None => self.tables[rid].rel_rows.each(fn(_, row) { out.push((row, None)) })
    Some(_) =>
      self.tables[rid].lat_rows.each(fn(_, entry) {
        out.push((entry.0, Some(entry.1)))
      })
  }
  out.sort_by(fn(a, b) {
    let c = oracle_compare_tuple(a.0, b.0)
    if c != 0 {
      c
    } else {
      match (a.1, b.1) {
        (Some(va), Some(vb)) => oracle_compare_value(va, vb)
        _ => 0
      }
    }
  })
  out
}

///|
fn oracle_copy_env(env : Map[String, Value]) -> Map[String, Value] {
  let cp : Map[String, Value] = Map([])
  env.each(fn(k, v) { cp[k] = v })
  cp
}

///|
/// Local expression variable collector (keeps `RefOracle` 100% decoupled from `check.mbt`).
fn oracle_collect_expr_vars(expr : Expr, out : Array[String]) -> Unit {
  match expr {
    Var(v, _) => out.push(v)
    LitInt(_)
    | LitFloat(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_) => ()
    LitSet(xs, _) =>
      for x in xs {
        oracle_collect_expr_vars(x, out)
      }
    Unary(_, inner, _) => oracle_collect_expr_vars(inner, out)
    Binary(_, l, r, _) => {
      oracle_collect_expr_vars(l, out)
      oracle_collect_expr_vars(r, out)
    }
    Call(_, args, _) =>
      for a in args {
        oracle_collect_expr_vars(a, out)
      }
  }
}

///|
/// Returns true iff `expr` is guaranteed to evaluate to `Bool` (or `Skip`)
/// without raising any `DatalogError`, even when variables have `ColType::Any`.
fn oracle_expr_is_guaranteed_bool(expr : Expr) -> Bool {
  match expr {
    LitBool(_) => true
    Binary(Eq | Ne, l, r, _) =>
      !oracle_expr_can_error(l) && !oracle_expr_can_error(r)
    Call("is_top", args, _) if args.length() == 1 =>
      !oracle_expr_can_error(args[0])
    Unary(Not, inner, _) => oracle_expr_is_guaranteed_bool(inner)
    Binary(And | Or, l, r, _) =>
      oracle_expr_is_guaranteed_bool(l) && oracle_expr_is_guaranteed_bool(r)
    _ => false
  }
}

///|
/// Conservative runtime-error check (sound even on `ColType::Any`):
/// only pure literals, vars, `==`/`!=`, `is_top`/`flat`/`flat_unwrap`/`iv_empty`/`iv_top`,
/// and boolean combinations thereof are guaranteed error-free.
fn oracle_expr_can_error(expr : Expr) -> Bool {
  match expr {
    LitInt(_)
    | LitBool(_)
    | LitStr(_)
    | LitTop(_)
    | LitIntervalEmpty(_)
    | Var(_) => false
    LitFloat(d, _) => !d.is_finite()
    LitSet(xs, _) => {
      for x in xs {
        if oracle_expr_can_error(x) {
          return true
        }
      }
      false
    }
    Unary(Not, inner, _) => !oracle_expr_is_guaranteed_bool(inner)
    Unary(Neg, _, _) => true
    Binary(Eq | Ne, l, r, _) =>
      oracle_expr_can_error(l) || oracle_expr_can_error(r)
    Binary(And | Or, l, r, _) =>
      !(oracle_expr_is_guaranteed_bool(l) && oracle_expr_is_guaranteed_bool(r))
    Binary(_, _, _, _) => true
    Call(name, args, _) =>
      match name {
        "iv_empty" | "iv_top" if args.length() == 0 => false
        "is_top" | "flat" | "flat_unwrap" if args.length() == 1 =>
          oracle_expr_can_error(args[0])
        _ => true
      }
  }
}

///|
fn oracle_item_can_error(item : BodyItem) -> Bool {
  match item {
    NegAtom(_) => false
    Filter(e) => !oracle_expr_is_guaranteed_bool(e)
    LetBind(expr~, ..) => oracle_expr_can_error(expr)
    AggBind(op~, ..) => op != Count && op != CountDistinct
    PosAtom(_) => false
  }
}

///|
fn oracle_item_is_ready(
  item : BodyItem,
  env : Map[String, Value],
  pending_bind_targets : Map[String, Bool],
) -> Bool {
  match item {
    NegAtom(a, _) => {
      for kp in a.keys {
        if kp is Var(v, _) && !env.contains(v) {
          return false
        }
      }
      match a.lat_val {
        Some(Var(v, _)) => env.contains(v)
        _ => true
      }
    }
    Filter(e) | LetBind(expr=e, ..) => {
      let vs : Array[String] = []
      oracle_collect_expr_vars(e, vs)
      for v in vs {
        if !env.contains(v) {
          return false
        }
      }
      true
    }
    AggBind(target~, atom~, ..) => {
      for kp in atom.keys {
        if kp is Var(v, _) &&
          v != target &&
          pending_bind_targets.contains(v) &&
          !env.contains(v) {
          return false
        }
      }
      match atom.lat_val {
        Some(Var(v, _)) if v != target &&
          pending_bind_targets.contains(v) &&
          !env.contains(v) => false
        _ => true
      }
    }
    PosAtom(_) => true
  }
}

///|
fn RefOracle::eval_agg(
  self : RefOracle,
  op : AggOp,
  col : String?,
  atom : AtomPat,
  outer_env : Map[String, Value],
) -> OracleOutcome raise DatalogError {
  let rid = self.name_to_idx[atom.rel]
  let sch = self.schemas[rid]
  let rows = self.table_rows_snapshot(rid)
  // Determine declared column type of `col` for empty-group `sum`
  // (unifies concrete types across repeated columns + outer group-by bindings)
  let mut col_decl_ty : ColType = Any
  if col is Some(cname) {
    let merge_decl = fn(next : ColType) -> Unit raise DatalogError {
      if next == Any {
        return
      }
      if col_decl_ty == Any {
        col_decl_ty = next
      } else if col_decl_ty != next {
        raise DatalogError::type_mismatch(
          "conflicting column types for `\{cname}` in `agg`",
        )
      }
    }
    for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
      if atom.keys[ci] is Var(v, _) && v == cname {
        merge_decl(sch.key_cols[ci].1)
      }
    }
    if atom.lat_val is Some(Var(v, _)) && v == cname {
      match sch.lattice {
        Some((_, MinInt | MaxInt)) => merge_decl(Int)
        Some((_, MinFloat | MaxFloat)) => merge_decl(Float)
        _ => ()
      }
    }
    if col_decl_ty == Any {
      match outer_env.get(cname) {
        Some(Float(_)) => col_decl_ty = Float
        Some(Int(_)) => col_decl_ty = Int
        _ => ()
      }
    }
  }
  let matched_vals : Array[Value] = []
  let mut count = 0L
  for row_pair in rows {
    let (keys, lval) = row_pair
    let local_env = oracle_copy_env(outer_env)
    let mut ok = true
    for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
      if !oracle_match_pattern(atom.keys[ci], keys[ci], local_env) {
        ok = false
        break
      }
    }
    if ok {
      match (atom.lat_val, lval) {
        (Some(vp), Some(lv)) =>
          if !oracle_match_pattern(vp, lv, local_env) {
            ok = false
          }
        _ => ()
      }
    }
    if ok {
      count += 1L
      if col is Some(cname) {
        matched_vals.push(local_env[cname])
      }
    }
  }
  match op {
    Count => Val(Int(count))
    CountDistinct =>
      if matched_vals.length() == 0 {
        Val(Int(0L))
      } else {
        match oracle_canon_set(matched_vals) {
          Set(uniq) => Val(Int(uniq.length().to_int64()))
          _ => abort("unreachable")
        }
      }
    CollectSet => {
      let s = oracle_canon_set(matched_vals)
      oracle_check_set_depth(s, 0)
      Val(s)
    }
    Sum => {
      if matched_vals.length() == 0 {
        return match col_decl_ty {
          Float => Val(Float(0.0))
          _ => Val(Int(0L))
        }
      }
      match matched_vals[0] {
        Int(_) => {
          let mut acc = @bigint.BigInt::from_int(0)
          for v in matched_vals {
            match v {
              Int(i) => acc = acc + @bigint.BigInt::from_int64(i)
              _ =>
                raise DatalogError::type_mismatch("mixed/non-Int in `agg sum`")
            }
          }
          Val(Int(oracle_big_to_i64(acc, "agg sum")))
        }
        Float(_) => {
          // Strict left-fold in canonical logical primary-key order (already sorted by `table_rows_snapshot`).
          let mut acc = 0.0
          for v in matched_vals {
            match v {
              Float(d) => acc = oracle_canon_float(acc + d)
              _ =>
                raise DatalogError::type_mismatch(
                  "mixed/non-Float in `agg sum`",
                )
            }
          }
          Val(Float(acc))
        }
        _ =>
          raise DatalogError::type_mismatch("non-numeric column in `agg sum`")
      }
    }
    Min | Max => {
      if matched_vals.length() == 0 {
        return Skip
      }
      match matched_vals[0] {
        Int(first) => {
          let mut best = first
          for i = 1; i < matched_vals.length(); i = i + 1 {
            match matched_vals[i] {
              Int(x) =>
                if (op == Min && x < best) || (op == Max && x > best) {
                  best = x
                }
              _ =>
                raise DatalogError::type_mismatch(
                  "mixed/non-Int in `agg min/max`",
                )
            }
          }
          Val(Int(best))
        }
        Float(first) => {
          let mut best = first
          for i = 1; i < matched_vals.length(); i = i + 1 {
            match matched_vals[i] {
              Float(x) =>
                if (op == Min && x < best) || (op == Max && x > best) {
                  best = x
                }
              _ =>
                raise DatalogError::type_mismatch(
                  "mixed/non-Float in `agg min/max`",
                )
            }
          }
          Val(Float(best))
        }
        _ =>
          raise DatalogError::type_mismatch(
            "non-numeric column in `agg min/max`",
          )
      }
    }
  }
}

///|
fn RefOracle::eval_rule_into_pending(
  self : RefOracle,
  rule : RuleStmt,
  pending_rel : Array[Map[String, Array[Value]]],
  pending_lat : Array[Map[String, (Array[Value], Value)]],
) -> Unit raise DatalogError {
  let pos_atoms : Array[AtomPat] = []
  let rest_items : Array[BodyItem] = []
  let pos_vars : Map[String, Bool] = Map([])
  for item in rule.body {
    match item {
      PosAtom(a) => {
        pos_atoms.push(a)
        for kp in a.keys {
          if kp is Var(v, _) {
            pos_vars[v] = true
          }
        }
        if a.lat_val is Some(Var(v, _)) {
          pos_vars[v] = true
        }
      }
      _ => rest_items.push(item)
    }
  }
  let pending_bind_targets : Map[String, Bool] = Map([])
  for item in rest_items {
    match item {
      LetBind(target~, ..) =>
        if !pos_vars.contains(target) {
          pending_bind_targets[target] = true
        }
      AggBind(target~, ..) => pending_bind_targets[target] = true
      _ => ()
    }
  }
  // Step 1: Enumerate all matching environments across `PosAtom`s
  let mut envs : Array[Map[String, Value]] = [Map([])]
  for atom in pos_atoms {
    let rid = self.name_to_idx[atom.rel]
    let rows = self.table_rows_snapshot(rid)
    let next_envs : Array[Map[String, Value]] = []
    for env in envs {
      for row_pair in rows {
        let (keys, lval) = row_pair
        let cand = oracle_copy_env(env)
        let mut ok = true
        for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
          if !oracle_match_pattern(atom.keys[ci], keys[ci], cand) {
            ok = false
            break
          }
        }
        if ok {
          match (atom.lat_val, lval) {
            (Some(vp), Some(lv)) =>
              if !oracle_match_pattern(vp, lv, cand) {
                ok = false
              }
            _ => ()
          }
        }
        if ok {
          next_envs.push(cand)
        }
      }
    }
    envs = next_envs
    if envs.length() == 0 {
      return
    }
  }
  // Step 2: Ready-item two-tier scheduler:
  //   Tier 0: always drain truly infallible ready guards/binds (`NegAtom`, pure `==`/`!=`, `flat_unwrap`, `agg count`).
  //   Tier 1: execute the first ready fallible item in source order (preserving guard barriers such as
  //           `x - 1 != 0, let q = 10 / (x - 1)` and `CheckLetEq` guards).
  let head_id = self.name_to_idx[rule.head.rel]
  let head_sch = self.schemas[head_id]
  let m = rest_items.length()
  for env in envs {
    let done = Array::make(m, false)
    let mut remaining = m
    let mut alive = true
    while remaining > 0 && alive {
      let mut picked = -1
      // Tier 0: first ready infallible item
      for idx = 0; idx < m; idx = idx + 1 {
        if !done[idx] &&
          !oracle_item_can_error(rest_items[idx]) &&
          oracle_item_is_ready(rest_items[idx], env, pending_bind_targets) {
          picked = idx
          break
        }
      }
      // Tier 1: first ready fallible item in source order
      if picked < 0 {
        for idx = 0; idx < m; idx = idx + 1 {
          if !done[idx] &&
            oracle_item_is_ready(rest_items[idx], env, pending_bind_targets) {
            picked = idx
            break
          }
        }
      }
      if picked < 0 {
        raise DatalogError::make(
          UnboundVariable,
          "unresolvable body item in rule `\{rule.head.rel}`",
        )
      }
      done[picked] = true
      remaining -= 1
      match rest_items[picked] {
        NegAtom(na, _) =>
          if self.neg_atom_matches_any(na, env) {
            alive = false
          }
        Filter(fe) =>
          match self.eval_expr(fe, env) {
            Val(Bool(true)) => ()
            Val(Bool(false)) | Skip => alive = false
            _ => raise DatalogError::type_mismatch("filter expects Bool")
          }
        LetBind(target~, expr~, ..) =>
          match self.eval_expr(expr, env) {
            Skip => alive = false
            Val(v) => {
              let cv = oracle_canon_value(v)
              match env.get(target) {
                Some(prev) =>
                  if oracle_compare_value(prev, cv) != 0 {
                    alive = false
                  }
                None => env[target] = cv
              }
            }
          }
        AggBind(target~, op~, col~, atom~, ..) =>
          match self.eval_agg(op, col, atom, env) {
            Skip => alive = false
            Val(v) => env[target] = oracle_canon_value(v)
          }
        PosAtom(_) => ()
      }
    }
    if !alive {
      continue
    }
    // Evaluate HeadAtom
    let hkeys : Array[Value] = Array(capacity=rule.head.keys.length())
    let mut head_skip = false
    for ci = 0; ci < rule.head.keys.length(); ci = ci + 1 {
      match self.eval_expr(rule.head.keys[ci], env) {
        Skip => {
          head_skip = true
          break
        }
        Val(v) => {
          let cv = oracle_canon_value(v)
          oracle_check_col_type(head_sch.key_cols[ci].1, cv, rule.head.rel)
          hkeys.push(cv)
        }
      }
    }
    if head_skip {
      continue
    }
    let k_enc = oracle_encode_tuple(hkeys)
    match (head_sch.lattice, rule.head.lat_val) {
      (None, None) => pending_rel[head_id][k_enc] = hkeys
      (Some((_, lk)), Some(ve)) =>
        match self.eval_expr(ve, env) {
          Skip => continue
          Val(v) => {
            let cv = oracle_canon_value(v)
            oracle_check_lattice_val(lk, cv, rule.head.rel)
            match pending_lat[head_id].get(k_enc) {
              Some((_, prev)) => {
                let merged = oracle_lattice_join(
                  lk,
                  prev,
                  cv,
                  self.custom_lattices,
                )
                pending_lat[head_id][k_enc] = (hkeys, merged)
              }
              None => pending_lat[head_id][k_enc] = (hkeys, cv)
            }
          }
        }
      _ => abort("unreachable")
    }
  }
}

///|
fn RefOracle::neg_atom_matches_any(
  self : RefOracle,
  atom : AtomPat,
  outer_env : Map[String, Value],
) -> Bool raise DatalogError {
  let rid = self.name_to_idx[atom.rel]
  let rows = self.table_rows_snapshot(rid)
  for row_pair in rows {
    let (keys, lval) = row_pair
    let local_env = oracle_copy_env(outer_env)
    let mut ok = true
    for ci = 0; ci < atom.keys.length(); ci = ci + 1 {
      if !oracle_match_pattern(atom.keys[ci], keys[ci], local_env) {
        ok = false
        break
      }
    }
    if ok {
      match (atom.lat_val, lval) {
        (Some(vp), Some(lv)) =>
          if !oracle_match_pattern(vp, lv, local_env) {
            ok = false
          }
        _ => ()
      }
    }
    if ok {
      return true
    }
  }
  false
}

///|
/// Runs full clean-room Naive Jacobi fixpoint from scratch over `edb_raw` + `rules`.
fn RefOracle::run(self : RefOracle) -> OracleStats raise DatalogError {
  let n = self.schemas.length()
  // Reset all derived tables and seed from `edb_raw` (`upgrades = 0`)
  for rid = 0; rid < n; rid = rid + 1 {
    self.tables[rid].rel_rows.clear()
    self.tables[rid].lat_rows.clear()
    match self.schemas[rid].lattice {
      None =>
        self.edb_rel[rid].each(fn(k_enc, row) {
          self.tables[rid].rel_rows[k_enc] = row
        })
      Some((_, lk)) => {
        let entries : Array[(String, Array[Value], Map[String, Value])] = []
        self.edb_lat[rid].each(fn(k_enc, pair) {
          entries.push((k_enc, pair.0, pair.1))
        })
        for ent in entries {
          let (k_enc, keys, vmap) = ent
          let vals : Array[Value] = []
          vmap.each(fn(_, v) { vals.push(v) })
          vals.sort_by(oracle_compare_value)
          let mut acc = vals[0]
          for i = 1; i < vals.length(); i = i + 1 {
            acc = oracle_lattice_join(lk, acc, vals[i], self.custom_lattices)
          }
          self.tables[rid].lat_rows[k_enc] = (keys, acc, 0)
        }
      }
    }
  }
  self.stats.total_rounds = 0
  self.stats.max_stratum_rounds = 0
  self.stats.total_facts = 0
  self.stats.widening_applied = 0
  self.stats.narrowing_applied = 0

  let (sccs, comp_of) = self.compute_strata()
  let n_strata = sccs.length()
  let stratum_rules : Array[Array[RuleStmt]] = Array::makei(n_strata, fn(_) {
    []
  })
  let stratum_rec = Array::make(n_strata, false)
  for r in self.rules {
    let hid = self.name_to_idx[r.head.rel]
    let s = comp_of[hid]
    stratum_rules[s].push(r)
    for item in r.body {
      if item is PosAtom(a) && comp_of[self.name_to_idx[a.rel]] == s {
        stratum_rec[s] = true
      }
    }
  }

  for s = 0; s < n_strata; s = s + 1 {
    let rules_s = stratum_rules[s]
    if rules_s.length() == 0 {
      continue
    }
    let is_rec = stratum_rec[s]
    let mut s_rounds = 0
    let mut stratum_widened = 0
    while true {
      s_rounds += 1
      self.stats.total_rounds += 1
      if self.stats.total_rounds > self.max_iterations {
        raise DatalogError::resource_limit(
          "max_iterations",
          self.max_iterations,
        )
      }
      let pending_rel : Array[Map[String, Array[Value]]] = Array::makei(n, fn(
        _,
      ) {
        Map([])
      })
      let pending_lat : Array[Map[String, (Array[Value], Value)]] = Array::makei(
        n,
        fn(_) { Map([]) },
      )
      // Unified Round 1 & Jacobi rounds: evaluate ALL rules in stratum `s` against frozen I_{r-1}
      for r in rules_s {
        self.eval_rule_into_pending(r, pending_rel, pending_lat)
      }
      // Single round-barrier commit
      let mut changed = false
      for rid in sccs[s] {
        match self.schemas[rid].lattice {
          None =>
            pending_rel[rid].each(fn(k_enc, row) {
              if !self.tables[rid].rel_rows.contains(k_enc) {
                self.tables[rid].rel_rows[k_enc] = row
                changed = true
              }
            })
          Some((_, lk)) => {
            let p_entries : Array[(String, Array[Value], Value)] = []
            pending_lat[rid].each(fn(k_enc, pair) {
              p_entries.push((k_enc, pair.0, pair.1))
            })
            for ent in p_entries {
              let (k_enc, keys, pend_val) = ent
              match self.tables[rid].lat_rows.get(k_enc) {
                None => {
                  // Bottom -> v: initial insertion sets upgrades = 0 (never widens Bottom)
                  self.tables[rid].lat_rows[k_enc] = (keys, pend_val, 0)
                  changed = true
                }
                Some((_, old_val, old_upgrades)) => {
                  let joined = oracle_lattice_join(
                    lk,
                    old_val,
                    pend_val,
                    self.custom_lattices,
                  )
                  if oracle_compare_value(joined, old_val) != 0 {
                    let next_up = if old_upgrades <= self.widen_delay {
                      old_upgrades + 1
                    } else {
                      old_upgrades
                    }
                    let next_val = if is_rec &&
                      next_up > self.widen_delay &&
                      oracle_lattice_has_widen(lk, self.custom_lattices) {
                      match
                        oracle_lattice_widen(
                          lk,
                          old_val,
                          joined,
                          self.custom_lattices,
                          self.widen_thresholds,
                        ) {
                        Some(w) => {
                          self.stats.widening_applied += 1
                          w
                        }
                        None => joined
                      }
                    } else {
                      joined
                    }
                    if oracle_compare_value(next_val, joined) != 0 {
                      stratum_widened += 1
                    }
                    self.tables[rid].lat_rows[k_enc] = (keys, next_val, next_up)
                    changed = true
                  }
                }
              }
            }
          }
        }
      }
      if !changed || !is_rec {
        break
      }
    }
    // Optional bounded descending narrowing phase (isolated E ⊔ T_P(X^(k)))
    if is_rec && self.narrow_iterations > 0 && stratum_widened > 0 {
      let narrow_rel = Array::make(n, false)
      let mut any_narrowable = false
      for rid in sccs[s] {
        if self.schemas[rid].lattice is Some((_, lk)) &&
          oracle_lattice_has_narrow(lk, self.custom_lattices) {
          narrow_rel[rid] = true
          any_narrowable = true
        }
      }
      if any_narrowable {
        for _step = 1; _step <= self.narrow_iterations; _step = _step + 1 {
          s_rounds += 1
          self.stats.total_rounds += 1
          if self.stats.total_rounds > self.max_iterations {
            raise DatalogError::resource_limit(
              "max_iterations",
              self.max_iterations,
            )
          }
          let dummy_rel : Array[Map[String, Array[Value]]] = Array::makei(n, fn(
            _,
          ) {
            Map([])
          })
          let rhs_lat : Array[Map[String, (Array[Value], Value)]] = Array::makei(
            n,
            fn(_) { Map([]) },
          )
          // Seed rhs_lat from EDB first (E ⊔ T_P(X^(k)))
          for rid in sccs[s] {
            if !narrow_rel[rid] {
              continue
            }
            let lk = self.schemas[rid].lattice.unwrap().1
            let entries : Array[(String, Array[Value], Map[String, Value])] = []
            self.edb_lat[rid].each(fn(k_enc, pair) {
              entries.push((k_enc, pair.0, pair.1))
            })
            for ent in entries {
              let (k_enc, keys, vmap) = ent
              let vals : Array[Value] = []
              vmap.each(fn(_, v) { vals.push(v) })
              vals.sort_by(oracle_compare_value)
              let mut acc = vals[0]
              for i = 1; i < vals.length(); i = i + 1 {
                acc = oracle_lattice_join(
                  lk,
                  acc,
                  vals[i],
                  self.custom_lattices,
                )
              }
              rhs_lat[rid][k_enc] = (keys, acc)
            }
          }
          for r in rules_s {
            let hid = self.name_to_idx[r.head.rel]
            if narrow_rel[hid] {
              self.eval_rule_into_pending(r, dummy_rel, rhs_lat)
            }
          }
          let mut step_changed = false
          for rid in sccs[s] {
            if !narrow_rel[rid] {
              continue
            }
            let lk = self.schemas[rid].lattice.unwrap().1
            let p_entries : Array[(String, Array[Value], Value)] = []
            rhs_lat[rid].each(fn(k_enc, pair) {
              p_entries.push((k_enc, pair.0, pair.1))
            })
            for ent in p_entries {
              let (k_enc, keys, rhs_val) = ent
              match self.tables[rid].lat_rows.get(k_enc) {
                None => ()
                Some((_, old_val, _)) =>
                  if oracle_compare_value(old_val, rhs_val) != 0 &&
                    oracle_lattice_leq(
                      lk,
                      rhs_val,
                      old_val,
                      self.custom_lattices,
                    ) {
                    let nv = oracle_lattice_narrow(
                      lk,
                      old_val,
                      rhs_val,
                      self.custom_lattices,
                    )
                    if oracle_compare_value(nv, old_val) != 0 {
                      self.tables[rid].lat_rows[k_enc] = (keys, nv, 0)
                      self.stats.narrowing_applied += 1
                      step_changed = true
                    }
                  }
              }
            }
          }
          if !step_changed {
            break
          }
        }
      }
    }
    if s_rounds > self.stats.max_stratum_rounds {
      self.stats.max_stratum_rounds = s_rounds
    }
  }
  let mut facts = 0
  for rid = 0; rid < n; rid = rid + 1 {
    facts += self.tables[rid].rel_rows.length() +
      self.tables[rid].lat_rows.length()
  }
  self.stats.total_facts = facts
  self.stats
}

///|
/// Non-aborting bounded Kleene iteration (ZERO widening, ZERO narrowing) capped at
/// `max_stratum_rounds` per stratum for Tier-2 lower-bound verification (`I_Kleene,M <= I*_narrow`).
fn RefOracle::run_bounded_kleene(
  self : RefOracle,
  max_stratum_rounds : Int32,
) -> Unit raise DatalogError {
  let n = self.schemas.length()
  for rid = 0; rid < n; rid = rid + 1 {
    self.tables[rid].rel_rows.clear()
    self.tables[rid].lat_rows.clear()
    match self.schemas[rid].lattice {
      None =>
        self.edb_rel[rid].each(fn(k_enc, row) {
          self.tables[rid].rel_rows[k_enc] = row
        })
      Some((_, lk)) => {
        let entries : Array[(String, Array[Value], Map[String, Value])] = []
        self.edb_lat[rid].each(fn(k_enc, pair) {
          entries.push((k_enc, pair.0, pair.1))
        })
        for ent in entries {
          let (k_enc, keys, vmap) = ent
          let vals : Array[Value] = []
          vmap.each(fn(_, v) { vals.push(v) })
          vals.sort_by(oracle_compare_value)
          let mut acc = vals[0]
          for i = 1; i < vals.length(); i = i + 1 {
            acc = oracle_lattice_join(lk, acc, vals[i], self.custom_lattices)
          }
          self.tables[rid].lat_rows[k_enc] = (keys, acc, 0)
        }
      }
    }
  }
  let (sccs, comp_of) = self.compute_strata()
  let n_strata = sccs.length()
  let stratum_rules : Array[Array[RuleStmt]] = Array::makei(n_strata, fn(_) {
    []
  })
  let stratum_rec = Array::make(n_strata, false)
  for r in self.rules {
    let hid = self.name_to_idx[r.head.rel]
    let s = comp_of[hid]
    stratum_rules[s].push(r)
    for item in r.body {
      if item is PosAtom(a) && comp_of[self.name_to_idx[a.rel]] == s {
        stratum_rec[s] = true
      }
    }
  }
  for s = 0; s < n_strata; s = s + 1 {
    let rules_s = stratum_rules[s]
    if rules_s.length() == 0 {
      continue
    }
    let is_rec = stratum_rec[s]
    let cap = if is_rec { max_stratum_rounds } else { 1 }
    for _rd = 0; _rd < cap; _rd = _rd + 1 {
      let pending_rel : Array[Map[String, Array[Value]]] = Array::makei(n, fn(
        _,
      ) {
        Map([])
      })
      let pending_lat : Array[Map[String, (Array[Value], Value)]] = Array::makei(
        n,
        fn(_) { Map([]) },
      )
      for r in rules_s {
        self.eval_rule_into_pending(r, pending_rel, pending_lat)
      }
      let mut changed = false
      for rid in sccs[s] {
        match self.schemas[rid].lattice {
          None =>
            pending_rel[rid].each(fn(k_enc, row) {
              if !self.tables[rid].rel_rows.contains(k_enc) {
                self.tables[rid].rel_rows[k_enc] = row
                changed = true
              }
            })
          Some((_, lk)) => {
            let p_entries : Array[(String, Array[Value], Value)] = []
            pending_lat[rid].each(fn(k_enc, pair) {
              p_entries.push((k_enc, pair.0, pair.1))
            })
            for ent in p_entries {
              let (k_enc, keys, pend_val) = ent
              match self.tables[rid].lat_rows.get(k_enc) {
                None => {
                  self.tables[rid].lat_rows[k_enc] = (keys, pend_val, 0)
                  changed = true
                }
                Some((_, old_val, _)) => {
                  let joined = oracle_lattice_join(
                    lk,
                    old_val,
                    pend_val,
                    self.custom_lattices,
                  )
                  if oracle_compare_value(joined, old_val) != 0 {
                    self.tables[rid].lat_rows[k_enc] = (keys, joined, 0)
                    changed = true
                  }
                }
              }
            }
          }
        }
      }
      if !changed || !is_rec {
        break
      }
    }
  }
}

///|
/// Fixpoint closure self-check (Layer 2):
/// 1. Every EDB fact is present/subsumed (`E <= I*`).
/// 2. One extra Jacobi operator application satisfies `T_P(I*) <= I*` (0 new rows,
///    0 strict lattice upgrades).
fn RefOracle::verify_fixpoint_closure(
  self : RefOracle,
) -> Bool raise DatalogError {
  let n = self.schemas.length()
  // 1. EDB subsumption check
  for rid = 0; rid < n; rid = rid + 1 {
    match self.schemas[rid].lattice {
      None => {
        let mut ok = true
        self.edb_rel[rid].each(fn(k_enc, _) {
          if !self.tables[rid].rel_rows.contains(k_enc) {
            ok = false
          }
        })
        if !ok {
          return false
        }
      }
      Some((_, lk)) => {
        let edb_list : Array[(String, Map[String, Value])] = []
        self.edb_lat[rid].each(fn(k_enc, pair) {
          edb_list.push((k_enc, pair.1))
        })
        for item in edb_list {
          let (k_enc, vmap) = item
          match self.tables[rid].lat_rows.get(k_enc) {
            None => return false
            Some((_, cur_v, _)) => {
              let vs : Array[Value] = []
              vmap.each(fn(_, v) { vs.push(v) })
              for v in vs {
                if !oracle_lattice_leq(lk, v, cur_v, self.custom_lattices) {
                  return false
                }
              }
            }
          }
        }
      }
    }
  }
  // 2. T_P(I*) <= I* across ALL rules
  let pending_rel : Array[Map[String, Array[Value]]] = Array::makei(n, fn(_) {
    Map([])
  })
  let pending_lat : Array[Map[String, (Array[Value], Value)]] = Array::makei(
    n,
    fn(_) { Map([]) },
  )
  for r in self.rules {
    self.eval_rule_into_pending(r, pending_rel, pending_lat)
  }
  for rid = 0; rid < n; rid = rid + 1 {
    match self.schemas[rid].lattice {
      None => {
        let mut ok = true
        pending_rel[rid].each(fn(k_enc, _) {
          if !self.tables[rid].rel_rows.contains(k_enc) {
            ok = false
          }
        })
        if !ok {
          return false
        }
      }
      Some((_, lk)) => {
        let plist : Array[(String, Value)] = []
        pending_lat[rid].each(fn(k_enc, pair) { plist.push((k_enc, pair.1)) })
        for item in plist {
          let (k_enc, cand_v) = item
          match self.tables[rid].lat_rows.get(k_enc) {
            None => return false
            Some((_, cur_v, _)) =>
              if !oracle_lattice_leq(lk, cand_v, cur_v, self.custom_lattices) {
                return false
              }
          }
        }
      }
    }
  }
  true
}

///|
/// Returns canonically sorted rows for `rel` (for `lat`, returns `key ++ [val]`).
fn RefOracle::query(
  self : RefOracle,
  rel : String,
) -> Array[Array[Value]] raise DatalogError {
  let rid = match self.name_to_idx.get(rel) {
    Some(id) => id
    None => raise DatalogError::make(UnknownRelation, "unknown `\{rel}`")
  }
  let out : Array[Array[Value]] = []
  match self.schemas[rid].lattice {
    None => self.tables[rid].rel_rows.each(fn(_, row) { out.push(row) })
    Some(_) =>
      self.tables[rid].lat_rows.each(fn(_, entry) {
        let full : Array[Value] = Array(capacity=entry.0.length() + 1)
        for k in entry.0 {
          full.push(k)
        }
        full.push(entry.1)
        out.push(full)
      })
  }
  out.sort_by(oracle_compare_tuple)
  out
}

///|
fn oracle_hex_digit(n : Int32) -> Char {
  if n < 10 {
    (48 + n).unsafe_to_char()
  } else {
    (87 + n).unsafe_to_char()
  }
}

///|
/// Raw UTF-16 JSON string escaper for `RefOracle` (lone-surrogate safe; never panics).
fn oracle_write_json_escaped_str(s : String, buf : StringBuilder) -> Unit {
  buf.write_char('"')
  let n = s.length()
  let mut run = 0
  for i = 0; i < n; i = i + 1 {
    let u = s.unsafe_get(i)
    if u == '"' || u == '\\' || u < 0x20 {
      if i > run {
        buf.write_view(s.unsafe_view(start=run, end=i))
      }
      match u {
        '"' => buf.write_string("\\\"")
        '\\' => buf.write_string("\\\\")
        '\b' => buf.write_string("\\b")
        0x0C => buf.write_string("\\f")
        '\n' => buf.write_string("\\n")
        '\r' => buf.write_string("\\r")
        '\t' => buf.write_string("\\t")
        _ => {
          let code = u.to_int()
          buf.write_string("\\u00")
          buf.write_char(oracle_hex_digit((code >> 4) & 0xF))
          buf.write_char(oracle_hex_digit(code & 0xF))
        }
      }
      run = i + 1
    }
  }
  if run < n {
    buf.write_view(s.unsafe_view(start=run, end=n))
  }
  buf.write_char('"')
}

///|
fn oracle_format_val(v : Value) -> String {
  match v {
    Int(i) => i.to_string()
    Float(d) => if d == 0.0 { "0" } else { d.to_string() }
    Bool(b) => b.to_string()
    Str(s) => {
      let buf = StringBuilder()
      oracle_write_json_escaped_str(s, buf)
      buf.to_string()
    }
    Set(xs) => {
      let buf = StringBuilder()
      buf.write_string("set[")
      for i = 0; i < xs.length(); i = i + 1 {
        if i > 0 {
          buf.write_string(", ")
        }
        buf.write_string(oracle_format_val(xs[i]))
      }
      buf.write_char(']')
      buf.to_string()
    }
    IntervalEmpty => "IntervalEmpty"
    Interval(lo~, hi~) => {
      let lo_s = match lo {
        None => "-inf"
        Some(a) => a.to_string()
      }
      let hi_s = match hi {
        None => "+inf"
        Some(b) => b.to_string()
      }
      "[\{lo_s}, \{hi_s}]"
    }
    Top => "Top"
    Custom(tag~, payload~) => "Custom(\{tag}, len=\{payload.length()})"
  }
}

///|
fn oracle_format_rows(rel : String, rows : Array[Array[Value]]) -> String {
  let buf = StringBuilder()
  buf.write_string(rel)
  buf.write_string(" (")
  buf.write_string(rows.length().to_string())
  buf.write_string(" rows):\n")
  for row in rows {
    buf.write_string("  (")
    for i = 0; i < row.length(); i = i + 1 {
      if i > 0 {
        buf.write_string(", ")
      }
      buf.write_string(oracle_format_val(row[i]))
    }
    buf.write_string(")\n")
  }
  buf.to_string()
}
