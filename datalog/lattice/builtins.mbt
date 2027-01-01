///|
/// Uniformly lifted minimum-integer lattice (`Bottom < Val(a)` where smaller
/// integers are higher in the lattice order: `Val(a) <= Val(b)` iff `a >= b`).
#derive(Eq, @debug.Debug)
pub(all) enum MinInt {
  Bottom
  Val(Int64)
}

///|
#proof_pure
fn MinInt::join_values(self : MinInt, other : MinInt) -> MinInt {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => if a < b { Val(a) } else { Val(b) }
  }
}

///|
#proof_pure
fn MinInt::eq_values(self : MinInt, other : MinInt) -> Bool {
  match (self, other) {
    (Bottom, Bottom) => true
    (Val(a), Val(b)) => a == b
    _ => false
  }
}

///|
#proof_pure
fn MinInt::leq_values(self : MinInt, other : MinInt) -> Bool {
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a >= b
  }
}

///|
pub impl Lattice for MinInt with fn bottom() {
  Bottom
}

///|
pub impl Lattice for MinInt with fn join(self, other) {
  self.join_values(other)
}

///|
pub impl Lattice for MinInt with fn leq(self, other) {
  self.leq_values(other)
}

///|
/// Uniformly lifted maximum-integer lattice (`Bottom < Val(a)` where larger
/// integers are higher in the lattice order: `Val(a) <= Val(b)` iff `a <= b`).
#derive(Eq, @debug.Debug)
pub(all) enum MaxInt {
  Bottom
  Val(Int64)
}

///|
#proof_pure
fn MaxInt::join_values(self : MaxInt, other : MaxInt) -> MaxInt {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => if a > b { Val(a) } else { Val(b) }
  }
}

///|
#proof_pure
fn MaxInt::eq_values(self : MaxInt, other : MaxInt) -> Bool {
  match (self, other) {
    (Bottom, Bottom) => true
    (Val(a), Val(b)) => a == b
    _ => false
  }
}

///|
#proof_pure
fn MaxInt::leq_values(self : MaxInt, other : MaxInt) -> Bool {
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a <= b
  }
}

///|
pub impl Lattice for MaxInt with fn bottom() {
  Bottom
}

///|
pub impl Lattice for MaxInt with fn join(self, other) {
  self.join_values(other)
}

///|
pub impl Lattice for MaxInt with fn leq(self, other) {
  self.leq_values(other)
}

///|
fn canonical_finite(d : Double) -> Double? {
  if !d.is_finite() {
    None
  } else if d == 0.0 {
    Some(0.0)
  } else {
    Some(d)
  }
}

///|
/// Uniformly lifted minimum-float lattice over canonical finite IEEE-754
/// `Double` values (`-0.0` is canonicalized to `+0.0`; `NaN`/`Infinity` are
/// rejected at construction).
#derive(Eq, @debug.Debug)
pub enum MinFloat {
  Bottom
  Val(Double)
}

///|
/// Constructs the `Bottom` element of `MinFloat`.
pub fn MinFloat::bottom() -> MinFloat {
  Bottom
}

///|
/// Constructs a `MinFloat` from a finite `Double`, returning `None` for
/// `NaN` or `±Infinity`.
pub fn MinFloat::from_double(d : Double) -> MinFloat? {
  match canonical_finite(d) {
    Some(v) => Some(Val(v))
    None => None
  }
}

///|
/// Returns the underlying `Double`, or `None` if `Bottom`.
pub fn MinFloat::value(self : MinFloat) -> Double? {
  match self {
    Bottom => None
    Val(v) => Some(v)
  }
}

///|
pub impl Lattice for MinFloat with fn bottom() {
  Bottom
}

///|
pub impl Lattice for MinFloat with fn join(self, other) {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => if a < b { Val(a) } else { Val(b) }
  }
}

///|
pub impl Lattice for MinFloat with fn leq(self, other) {
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a >= b
  }
}

///|
/// Uniformly lifted maximum-float lattice over canonical finite IEEE-754
/// `Double` values (`-0.0` is canonicalized to `+0.0`; `NaN`/`Infinity` are
/// rejected at construction).
#derive(Eq, @debug.Debug)
pub enum MaxFloat {
  Bottom
  Val(Double)
}

///|
/// Constructs the `Bottom` element of `MaxFloat`.
pub fn MaxFloat::bottom() -> MaxFloat {
  Bottom
}

///|
/// Constructs a `MaxFloat` from a finite `Double`, returning `None` for
/// `NaN` or `±Infinity`.
pub fn MaxFloat::from_double(d : Double) -> MaxFloat? {
  match canonical_finite(d) {
    Some(v) => Some(Val(v))
    None => None
  }
}

///|
/// Returns the underlying `Double`, or `None` if `Bottom`.
pub fn MaxFloat::value(self : MaxFloat) -> Double? {
  match self {
    Bottom => None
    Val(v) => Some(v)
  }
}

///|
pub impl Lattice for MaxFloat with fn bottom() {
  Bottom
}

///|
pub impl Lattice for MaxFloat with fn join(self, other) {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => if a > b { Val(a) } else { Val(b) }
  }
}

///|
pub impl Lattice for MaxFloat with fn leq(self, other) {
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a <= b
  }
}

///|
/// Uniformly lifted boolean disjunction lattice: `Bottom < Val(false) < Val(true)`.
#derive(Eq, @debug.Debug)
pub(all) enum BoolOr {
  Bottom
  Val(Bool)
}

///|
#proof_pure
fn BoolOr::join_values(self : BoolOr, other : BoolOr) -> BoolOr {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => Val(a || b)
  }
}

///|
#proof_pure
fn BoolOr::eq_values(self : BoolOr, other : BoolOr) -> Bool {
  match (self, other) {
    (Bottom, Bottom) => true
    (Val(a), Val(b)) => if a { b } else { !b }
    _ => false
  }
}

///|
#proof_pure
fn BoolOr::leq_values(self : BoolOr, other : BoolOr) -> Bool {
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => !a || b
  }
}

///|
pub impl Lattice for BoolOr with fn bottom() {
  Bottom
}

///|
pub impl Lattice for BoolOr with fn join(self, other) {
  self.join_values(other)
}

///|
pub impl Lattice for BoolOr with fn leq(self, other) {
  self.leq_values(other)
}

///|
pub impl BoundedLattice for BoolOr with fn top() {
  Val(true)
}

///|
/// Uniformly lifted boolean conjunction lattice: `Bottom < Val(true) < Val(false)`.
#derive(Eq, @debug.Debug)
pub(all) enum BoolAnd {
  Bottom
  Val(Bool)
}

///|
#proof_pure
fn BoolAnd::join_values(self : BoolAnd, other : BoolAnd) -> BoolAnd {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => Val(a && b)
  }
}

///|
#proof_pure
fn BoolAnd::eq_values(self : BoolAnd, other : BoolAnd) -> Bool {
  match (self, other) {
    (Bottom, Bottom) => true
    (Val(a), Val(b)) => if a { b } else { !b }
    _ => false
  }
}

///|
#proof_pure
fn BoolAnd::leq_values(self : BoolAnd, other : BoolAnd) -> Bool {
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a || !b
  }
}

///|
pub impl Lattice for BoolAnd with fn bottom() {
  Bottom
}

///|
pub impl Lattice for BoolAnd with fn join(self, other) {
  self.join_values(other)
}

///|
pub impl Lattice for BoolAnd with fn leq(self, other) {
  self.leq_values(other)
}

///|
pub impl BoundedLattice for BoolAnd with fn top() {
  Val(false)
}

///|
/// Flat constant-propagation lattice: `Bottom < Const(v) < Top`.
#derive(Eq, @debug.Debug)
pub(all) enum Flat[T] {
  Bottom
  Const(T)
  Top
}

///|
#proof_pure
fn Flat::join_i64(self : Flat[Int64], other : Flat[Int64]) -> Flat[Int64] {
  match self {
    Bottom => other
    Top => Top
    Const(a) =>
      match other {
        Bottom => Const(a)
        Top => Top
        Const(b) => if a == b { Const(a) } else { Top }
      }
  }
}

///|
#proof_pure
fn Flat::eq_i64(self : Flat[Int64], other : Flat[Int64]) -> Bool {
  match self {
    Bottom =>
      match other {
        Bottom => true
        _ => false
      }
    Top =>
      match other {
        Top => true
        _ => false
      }
    Const(a) =>
      match other {
        Const(b) => a == b
        _ => false
      }
  }
}

///|
#proof_pure
fn Flat::leq_i64(self : Flat[Int64], other : Flat[Int64]) -> Bool {
  match self {
    Bottom => true
    Top =>
      match other {
        Top => true
        _ => false
      }
    Const(a) =>
      match other {
        Bottom => false
        Top => true
        Const(b) => a == b
      }
  }
}

///|
pub impl[T : Eq] Lattice for Flat[T] with fn bottom() {
  Bottom
}

///|
pub impl[T : Eq] Lattice for Flat[T] with fn join(self, other) {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Top, _) | (_, Top) => Top
    (Const(a), Const(b)) => if a == b { Const(a) } else { Top }
  }
}

///|
pub impl[T : Eq] Lattice for Flat[T] with fn leq(self, other) {
  match (self, other) {
    (Bottom, _) | (_, Top) => true
    (Top, _) | (_, Bottom) => false
    (Const(a), Const(b)) => a == b
  }
}

///|
pub impl[T : Eq] BoundedLattice for Flat[T] with fn top() {
  Top
}

///|
/// Uniformly lifted integer interval lattice with Cousot-style widening:
/// `Bottom < Empty < Range(lo~, hi~) <= Top = Range(lo=None, hi=None)`.
///
/// ```mbt check
/// test {
///   let i0 = @lattice.Interval::point(0L)
///   let i1 = @lattice.Lattice::join(i0, i0.add(@lattice.Interval::point(1L)))
///   let widened = @lattice.WideningLattice::widen(i0, i1)
///   assert_eq(widened, @lattice.Interval::range(lo=Some(0L), hi=None))
///   assert_true(widened.contains(999L))
/// }
/// ```
#derive(Eq, @debug.Debug)
pub enum Interval {
  Bottom
  Empty
  Range(lo~ : Int64?, hi~ : Int64?)
}

///|
/// Constructs the `Bottom` element of `Interval`.
pub fn Interval::bottom() -> Interval {
  Bottom
}

///|
/// Constructs the empty interval (`Empty`, strictly above `Bottom`).
pub fn Interval::empty() -> Interval {
  Empty
}

///|
/// Constructs the unbounded top interval `[-infinity, +infinity]`.
pub fn Interval::top() -> Interval {
  Range(lo=None, hi=None)
}

///|
/// Constructs a singleton point interval `[x, x]`.
pub fn Interval::point(x : Int64) -> Interval {
  Range(lo=Some(x), hi=Some(x))
}

///|
/// Constructs a normalized interval. If both finite bounds satisfy `lo > hi`,
/// normalizes to `Empty`.
pub fn Interval::range(lo~ : Int64?, hi~ : Int64?) -> Interval {
  match (lo, hi) {
    (Some(a), Some(b)) => if a > b { Empty } else { Range(lo~, hi~) }
    _ => Range(lo~, hi~)
  }
}

///|
/// Constructs the half-unbounded interval `[-infinity, k]`.
pub fn Interval::le(k : Int64) -> Interval {
  Range(lo=None, hi=Some(k))
}

///|
/// Constructs the half-unbounded interval `[k, +infinity]`.
pub fn Interval::ge(k : Int64) -> Interval {
  Range(lo=Some(k), hi=None)
}

///|
/// Constructs the strict upper-bounded interval `[-infinity, k - 1]`, returning
/// `Empty` when `k == @int64.MIN_VALUE` without overflow.
pub fn Interval::lt(k : Int64) -> Interval {
  if k == @int64.MIN_VALUE {
    Empty
  } else {
    Range(lo=None, hi=Some(k - 1L))
  }
}

///|
/// Constructs the strict lower-bounded interval `[k + 1, +infinity]`, returning
/// `Empty` when `k == @int64.MAX_VALUE` without overflow.
pub fn Interval::gt(k : Int64) -> Interval {
  if k == @int64.MAX_VALUE {
    Empty
  } else {
    Range(lo=Some(k + 1L), hi=None)
  }
}

///|
/// Returns true if the interval is `Bottom`.
pub fn Interval::is_bottom(self : Interval) -> Bool {
  self is Bottom
}

///|
/// Returns true if the interval is `Empty`.
pub fn Interval::is_empty(self : Interval) -> Bool {
  self is Empty
}

///|
/// Returns true if the interval is `[-infinity, +infinity]`.
pub fn Interval::is_top(self : Interval) -> Bool {
  self is Range(lo=None, hi=None)
}

///|
/// Returns true if the interval is a finite bounded `Range(lo=Some(_), hi=Some(_))`.
pub fn Interval::is_bounded(self : Interval) -> Bool {
  self is Range(lo=Some(_), hi=Some(_))
}

///|
/// Returns the lower bound if `Range`, or `None` if `Bottom`/`Empty`/`-infinity`.
pub fn Interval::lo(self : Interval) -> Int64? {
  match self {
    Range(lo~, ..) => lo
    Bottom | Empty => None
  }
}

///|
/// Returns the upper bound if `Range`, or `None` if `Bottom`/`Empty`/`+infinity`.
pub fn Interval::hi(self : Interval) -> Int64? {
  match self {
    Range(hi~, ..) => hi
    Bottom | Empty => None
  }
}

///|
/// Tests whether integer `x` belongs to `self`.
pub fn Interval::contains(self : Interval, x : Int64) -> Bool {
  match self {
    Bottom | Empty => false
    Range(lo~, hi~) => {
      let ge_lo = match lo {
        None => true
        Some(a) => x >= a
      }
      let le_hi = match hi {
        None => true
        Some(b) => x <= b
      }
      ge_lo && le_hi
    }
  }
}

///|
fn min_lo(a : Int64?, b : Int64?) -> Int64? {
  match (a, b) {
    (None, _) | (_, None) => None
    (Some(x), Some(y)) => Some(if x < y { x } else { y })
  }
}

///|
fn max_hi(a : Int64?, b : Int64?) -> Int64? {
  match (a, b) {
    (None, _) | (_, None) => None
    (Some(x), Some(y)) => Some(if x > y { x } else { y })
  }
}

///|
fn leq_lo(a : Int64?, b : Int64?) -> Bool {
  match (a, b) {
    (_, None) => true
    (None, Some(_)) => false
    (Some(x), Some(y)) => y <= x
  }
}

///|
fn leq_hi(a : Int64?, b : Int64?) -> Bool {
  match (a, b) {
    (_, None) => true
    (None, Some(_)) => false
    (Some(x), Some(y)) => x <= y
  }
}

///|
fn max_lo(a : Int64?, b : Int64?) -> Int64? {
  match (a, b) {
    (None, x) | (x, None) => x
    (Some(x), Some(y)) => Some(if x > y { x } else { y })
  }
}

///|
fn min_hi(a : Int64?, b : Int64?) -> Int64? {
  match (a, b) {
    (None, x) | (x, None) => x
    (Some(x), Some(y)) => Some(if x < y { x } else { y })
  }
}

///|
fn best_threshold_le(thresholds : ArrayView[Int64], bound : Int64) -> Int64? {
  let mut best : Int64? = None
  for t in thresholds {
    if t <= bound {
      match best {
        None => best = Some(t)
        Some(prev) => if t > prev { best = Some(t) }
      }
    }
  }
  best
}

///|
fn best_threshold_ge(thresholds : ArrayView[Int64], bound : Int64) -> Int64? {
  let mut best : Int64? = None
  for t in thresholds {
    if t >= bound {
      match best {
        None => best = Some(t)
        Some(prev) => if t < prev { best = Some(t) }
      }
    }
  }
  best
}

///|
fn thresholds_contain(thresholds : ArrayView[Int64], value : Int64) -> Bool {
  for t in thresholds {
    if t == value {
      return true
    }
  }
  false
}

///|
/// Greatest lower bound (interval intersection): `Bottom < Empty < Range`.
/// Disjoint ranges normalize to `Empty`.
pub fn Interval::meet(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, _) | (_, Bottom) => Bottom
    (Empty, _) | (_, Empty) => Empty
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) =>
      Interval::range(lo=max_lo(l1, l2), hi=min_hi(h1, h2))
  }
}

///|
/// Threshold-guided Cousot widening over an arbitrary (possibly unsorted or
/// duplicate) `thresholds` slice. When a bound grows beyond `self`, it jumps
/// to the tightest enclosing threshold in `thresholds`, falling back to `±inf`.
pub fn Interval::widen_with_thresholds(
  self : Interval,
  other : Interval,
  thresholds : ArrayView[Int64],
) -> Interval {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Empty, x) | (x, Empty) => x
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let new_lo = match (l1, l2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) =>
          if b < a {
            best_threshold_le(thresholds, b)
          } else {
            Some(a)
          }
      }
      let new_hi = match (h1, h2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) =>
          if b > a {
            best_threshold_ge(thresholds, b)
          } else {
            Some(a)
          }
      }
      Range(lo=new_lo, hi=new_hi)
    }
  }
}

///|
/// Textbook Cousot interval narrowing: replaces only unbounded (`±inf`) bounds
/// of `self` with the corresponding bounds of `other` (and collapses `Range` to
/// `Empty`/`Bottom` when `other` is `Empty`/`Bottom`).
///
/// Guarantees `self.meet(other) <= self.narrow(other) <= self` unconditionally
/// and satisfies the unbounded descending chain condition (at most 3 steps).
/// Note: `Engine`'s explicitly bounded `narrow_iterations` loop instead applies
/// bounded descending `Interval::meet` on built-in `Interval` tables so finite
/// `widen_thresholds` over-approximations and multi-relation SCCs also tighten.
pub fn Interval::narrow(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, _) | (_, Bottom) => Bottom
    (Empty, _) | (_, Empty) => Empty
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let new_lo = match l1 {
        None => l2
        Some(_) => l1
      }
      let new_hi = match h1 {
        None => h2
        Some(_) => h1
      }
      Interval::range(lo=new_lo, hi=new_hi)
    }
  }
}

///|
/// Threshold-aware Cousot interval narrowing: tightens `self`'s `lo` upward
/// (`max_lo`) only if `self.lo` is `-inf` or belongs to `thresholds`, and
/// tightens `self`'s `hi` downward (`min_hi`) only if `self.hi` is `+inf` or
/// belongs to `thresholds`.
///
/// Guarantees `self.meet(other) <= res <= self` unconditionally and satisfies
/// the unbounded descending chain condition (`<= 2 * |T_dedup| + 4` steps).
pub fn Interval::narrow_with_thresholds(
  self : Interval,
  other : Interval,
  thresholds : ArrayView[Int64],
) -> Interval {
  match (self, other) {
    (Bottom, _) | (_, Bottom) => Bottom
    (Empty, _) | (_, Empty) => Empty
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let new_lo = match l1 {
        None => l2
        Some(a) =>
          if thresholds_contain(thresholds, a) {
            max_lo(l1, l2)
          } else {
            l1
          }
      }
      let new_hi = match h1 {
        None => h2
        Some(b) =>
          if thresholds_contain(thresholds, b) {
            min_hi(h1, h2)
          } else {
            h1
          }
      }
      Interval::range(lo=new_lo, hi=new_hi)
    }
  }
}

///|
fn Interval::join_values(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Empty, x) | (x, Empty) => x
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) =>
      Range(lo=min_lo(l1, l2), hi=max_hi(h1, h2))
  }
}

///|
fn Interval::widen_values(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Empty, x) | (x, Empty) => x
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let new_lo = match (l1, l2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) => if b < a { None } else { Some(a) }
      }
      let new_hi = match (h1, h2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) => if b > a { None } else { Some(a) }
      }
      Range(lo=new_lo, hi=new_hi)
    }
  }
}

///|
fn abs_u64(x : Int64) -> UInt64 {
  if x >= 0L {
    x.reinterpret_as_uint64()
  } else {
    (-(x + 1L)).reinterpret_as_uint64() + 1UL
  }
}

///|
priv enum ExtBound {
  NegInf
  Fin(Int64)
  PosInf
}

///|
fn ext_min(a : ExtBound, b : ExtBound) -> ExtBound {
  match (a, b) {
    (NegInf, _) | (_, NegInf) => NegInf
    (PosInf, x) | (x, PosInf) => x
    (Fin(x), Fin(y)) => Fin(if x < y { x } else { y })
  }
}

///|
fn ext_max(a : ExtBound, b : ExtBound) -> ExtBound {
  match (a, b) {
    (PosInf, _) | (_, PosInf) => PosInf
    (NegInf, x) | (x, NegInf) => x
    (Fin(x), Fin(y)) => Fin(if x > y { x } else { y })
  }
}

///|
fn sat_add_ext(a : Int64, b : Int64) -> ExtBound {
  let s = a + b
  if ((a ^ s) & (b ^ s)) < 0L {
    if a < 0L {
      NegInf
    } else {
      PosInf
    }
  } else {
    Fin(s)
  }
}

///|
fn sat_sub_ext(a : Int64, b : Int64) -> ExtBound {
  let d = a - b
  if ((a ^ b) & (a ^ d)) < 0L {
    if a < 0L {
      NegInf
    } else {
      PosInf
    }
  } else {
    Fin(d)
  }
}

///|
/// Zero-allocation `UInt64` saturating extended multiplication with `0 * ±inf = 0`.
fn sat_mul_ext(a : ExtBound, b : ExtBound) -> ExtBound {
  match (a, b) {
    (Fin(0L), _) | (_, Fin(0L)) => Fin(0L)
    (NegInf, NegInf) | (PosInf, PosInf) => PosInf
    (NegInf, PosInf) | (PosInf, NegInf) => NegInf
    (NegInf, Fin(y)) | (Fin(y), NegInf) => if y > 0L { NegInf } else { PosInf }
    (PosInf, Fin(y)) | (Fin(y), PosInf) => if y > 0L { PosInf } else { NegInf }
    (Fin(x), Fin(y)) => {
      let neg = (x < 0L) != (y < 0L)
      let ax = abs_u64(x)
      let ay = abs_u64(y)
      let limit : UInt64 = if neg {
        0x8000_0000_0000_0000UL
      } else {
        0x7FFF_FFFF_FFFF_FFFFUL
      }
      if ax > limit / ay {
        if neg {
          NegInf
        } else {
          PosInf
        }
      } else {
        let mag = ax * ay
        if neg {
          if mag == 0x8000_0000_0000_0000UL {
            Fin(@int64.MIN_VALUE)
          } else {
            Fin(-mag.reinterpret_as_int64())
          }
        } else {
          Fin(mag.reinterpret_as_int64())
        }
      }
    }
  }
}

///|
fn ext_to_lo(b : ExtBound) -> Int64? {
  match b {
    NegInf => None
    Fin(v) => Some(v)
    PosInf => Some(@int64.MAX_VALUE)
  }
}

///|
fn ext_to_hi(b : ExtBound) -> Int64? {
  match b {
    PosInf => None
    Fin(v) => Some(v)
    NegInf => Some(@int64.MIN_VALUE)
  }
}

///|
/// Sound saturating interval addition (`Empty` absorbs; `Int64` overflow
/// saturates outward to `±infinity` without trapping).
pub fn Interval::add(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, _) | (_, Bottom) => Bottom
    (Empty, _) | (_, Empty) => Empty
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let lo = match (l1, l2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) => ext_to_lo(sat_add_ext(a, b))
      }
      let hi = match (h1, h2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) => ext_to_hi(sat_add_ext(a, b))
      }
      Range(lo~, hi~)
    }
  }
}

///|
/// Sound saturating interval subtraction (`Empty` absorbs; direct `INT64_MIN`-safe
/// subtraction saturating outward to `±infinity`).
pub fn Interval::sub(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, _) | (_, Bottom) => Bottom
    (Empty, _) | (_, Empty) => Empty
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let lo = match (l1, h2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) => ext_to_lo(sat_sub_ext(a, b))
      }
      let hi = match (h1, l2) {
        (None, _) | (_, None) => None
        (Some(a), Some(b)) => ext_to_hi(sat_sub_ext(a, b))
      }
      Range(lo~, hi~)
    }
  }
}

///|
/// Sound saturating interval multiplication (`Empty` absorbs first; `0 * ±inf = 0`;
/// zero-allocation `UInt64` overflow saturates outward to `±infinity`).
pub fn Interval::mul(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, _) | (_, Bottom) => Bottom
    (Empty, _) | (_, Empty) => Empty
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) => {
      let a0 = match l1 {
        None => NegInf
        Some(v) => Fin(v)
      }
      let a1 = match h1 {
        None => PosInf
        Some(v) => Fin(v)
      }
      let b0 = match l2 {
        None => NegInf
        Some(v) => Fin(v)
      }
      let b1 = match h2 {
        None => PosInf
        Some(v) => Fin(v)
      }
      let p0 = sat_mul_ext(a0, b0)
      let p1 = sat_mul_ext(a0, b1)
      let p2 = sat_mul_ext(a1, b0)
      let p3 = sat_mul_ext(a1, b1)
      let lo = ext_to_lo(ext_min(ext_min(p0, p1), ext_min(p2, p3)))
      let hi = ext_to_hi(ext_max(ext_max(p0, p1), ext_max(p2, p3)))
      Range(lo~, hi~)
    }
  }
}

///|
pub impl Lattice for Interval with fn bottom() {
  Bottom
}

///|
pub impl Lattice for Interval with fn join(self, other) {
  self.join_values(other)
}

///|
pub impl Lattice for Interval with fn leq(self, other) {
  match (self, other) {
    (Bottom, _) => true
    (_, Bottom) => false
    (Empty, _) => true
    (Range(_), Empty) => false
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) =>
      leq_lo(l1, l2) && leq_hi(h1, h2)
  }
}

///|
pub impl BoundedLattice for Interval with fn top() {
  Range(lo=None, hi=None)
}

///|
pub impl WideningLattice for Interval with fn widen(self, other) {
  self.widen_values(other)
}

///|
pub impl WideningLattice for Interval with fn narrow(self, other) {
  self.narrow(other)
}

///|
/// Uniformly lifted finite set-union lattice: `Bottom < Empty({}) < {x} < ...`.
///
/// ```mbt check
/// test {
///   let a = @lattice.ValSet::from_array(["MIT", "Apache-2.0"])
///   let b = @lattice.ValSet::singleton("GPL-3.0-only")
///   let merged = @lattice.Lattice::join(a, b)
///   assert_eq(merged.len(), 3)
///   assert_true(merged.contains("GPL-3.0-only"))
/// }
/// ```
#derive(Eq, @debug.Debug)
struct ValSet[T] {
  elems : FixedArray[T]?
}

///|
/// Returns the `Bottom` element of `ValSet` (strictly below `ValSet::empty()`).
pub fn[T] ValSet::bottom() -> ValSet[T] {
  { elems: None, }
}

///|
/// Returns the lifted empty set (`{}`), strictly above `Bottom`.
pub fn[T] ValSet::empty() -> ValSet[T] {
  { elems: Some([]), }
}

///|
/// Constructs a singleton set `{x}`.
pub fn[T] ValSet::singleton(x : T) -> ValSet[T] {
  { elems: Some([x]), }
}

///|
/// Constructs a canonical deduplicated `ValSet` from an array view.
pub fn[T : Compare] ValSet::from_array(xs : ArrayView[T]) -> ValSet[T] {
  if xs.length() == 0 {
    return ValSet::empty()
  }
  let buf : Array[T] = Array(capacity=xs.length())
  for x in xs {
    buf.push(x)
  }
  buf.sort()
  let dedup : Array[T] = Array(capacity=buf.length())
  for x in buf {
    if dedup.length() == 0 || dedup[dedup.length() - 1].compare(x) != 0 {
      dedup.push(x)
    }
  }
  { elems: Some(FixedArray::from_array(dedup)), }
}

///|
/// Returns true if `self` is `Bottom`.
pub fn[T] ValSet::is_bottom(self : ValSet[T]) -> Bool {
  self.elems is None
}

///|
/// Returns the number of elements in `self` (0 for `Bottom` and `{}`).
pub fn[T] ValSet::len(self : ValSet[T]) -> Int32 {
  match self.elems {
    None => 0
    Some(xs) => xs.length()
  }
}

///|
/// Returns a read-only view of the canonical elements, or `None` if `Bottom`.
pub fn[T] ValSet::elements(self : ValSet[T]) -> ArrayView[T]? {
  match self.elems {
    None => None
    Some(xs) => Some(xs)
  }
}

///|
/// Binary-searches for `x` in `self`.
pub fn[T : Compare] ValSet::contains(self : ValSet[T], x : T) -> Bool {
  match self.elems {
    None => false
    Some(xs) => {
      let mut lo = 0
      let mut hi = xs.length()
      while lo < hi {
        let mid = lo + (hi - lo) / 2
        let cmp = xs[mid].compare(x)
        if cmp == 0 {
          return true
        } else if cmp < 0 {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      false
    }
  }
}

///|
/// Computes the intersection of two `ValSet` values (`Bottom` propagates).
pub fn[T : Compare] ValSet::intersect(
  self : ValSet[T],
  other : ValSet[T],
) -> ValSet[T] {
  match (self.elems, other.elems) {
    (None, _) | (_, None) => { elems: None, }
    (Some(a), Some(b)) => {
      let out : Array[T] = []
      let mut i = 0
      let mut j = 0
      while i < a.length() && j < b.length() {
        let cmp = a[i].compare(b[j])
        if cmp == 0 {
          out.push(a[i])
          i += 1
          j += 1
        } else if cmp < 0 {
          i += 1
        } else {
          j += 1
        }
      }
      { elems: Some(FixedArray::from_array(out)), }
    }
  }
}

///|
pub impl[T : Compare] Lattice for ValSet[T] with fn bottom() {
  { elems: None, }
}

///|
pub impl[T : Compare] Lattice for ValSet[T] with fn join(self, other) {
  match (self.elems, other.elems) {
    (None, _) => other
    (_, None) => self
    (Some(a), Some(b)) => {
      if a.length() == 0 {
        return other
      }
      if b.length() == 0 {
        return self
      }
      let out : Array[T] = Array(capacity=a.length() + b.length())
      let mut i = 0
      let mut j = 0
      while i < a.length() && j < b.length() {
        let cmp = a[i].compare(b[j])
        if cmp == 0 {
          out.push(a[i])
          i += 1
          j += 1
        } else if cmp < 0 {
          out.push(a[i])
          i += 1
        } else {
          out.push(b[j])
          j += 1
        }
      }
      while i < a.length() {
        out.push(a[i])
        i += 1
      }
      while j < b.length() {
        out.push(b[j])
        j += 1
      }
      { elems: Some(FixedArray::from_array(out)), }
    }
  }
}

///|
pub impl[T : Compare] Lattice for ValSet[T] with fn leq(self, other) {
  match (self.elems, other.elems) {
    (None, _) => true
    (Some(_), None) => false
    (Some(a), Some(b)) => {
      if a.length() > b.length() {
        return false
      }
      let mut i = 0
      let mut j = 0
      while i < a.length() && j < b.length() {
        let cmp = a[i].compare(b[j])
        if cmp == 0 {
          i += 1
          j += 1
        } else if cmp > 0 {
          j += 1
        } else {
          return false
        }
      }
      i == a.length()
    }
  }
}
