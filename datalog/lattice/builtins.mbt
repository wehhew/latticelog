///|
/// Uniformly lifted minimum-integer lattice (`Bottom < Val(a)` where smaller
/// integers are higher in the lattice order: `Val(a) <= Val(b)` iff `a >= b`).
#derive(Eq, @debug.Debug)
pub(all) enum MinInt {
  Bottom
  Val(Int64)
}

///|
/// Joins two `MinInt` values by taking the smaller integer.
#proof_pure
pub fn MinInt::join_values(self : MinInt, other : MinInt) -> MinInt {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => if a < b { Val(a) } else { Val(b) }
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
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a >= b
  }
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
/// Joins two `MaxInt` values by taking the larger integer.
#proof_pure
pub fn MaxInt::join_values(self : MaxInt, other : MaxInt) -> MaxInt {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => if a > b { Val(a) } else { Val(b) }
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
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a <= b
  }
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
///
/// Lifting `Bottom` separately ensures `Val(false)` is stored as a first-class
/// fact rather than conflated with key absence.
#derive(Eq, @debug.Debug)
pub(all) enum BoolOr {
  Bottom
  Val(Bool)
}

///|
/// Joins two `BoolOr` values with logical OR.
#proof_pure
pub fn BoolOr::join_values(self : BoolOr, other : BoolOr) -> BoolOr {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => Val(a || b)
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
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => !a || b
  }
}

///|
pub impl BoundedLattice for BoolOr with fn top() {
  Val(true)
}

///|
/// Uniformly lifted boolean conjunction lattice: `Bottom < Val(true) < Val(false)`.
///
/// Lifting `Bottom` separately ensures `Val(true)` is stored as a first-class
/// fact rather than conflated with key absence.
#derive(Eq, @debug.Debug)
pub(all) enum BoolAnd {
  Bottom
  Val(Bool)
}

///|
/// Joins two `BoolAnd` values with logical AND.
#proof_pure
pub fn BoolAnd::join_values(self : BoolAnd, other : BoolAnd) -> BoolAnd {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Val(a), Val(b)) => Val(a && b)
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
  match (self, other) {
    (Bottom, _) => true
    (Val(_), Bottom) => false
    (Val(a), Val(b)) => a || !b
  }
}

///|
pub impl BoundedLattice for BoolAnd with fn top() {
  Val(false)
}

///|
/// Flat constant-propagation lattice: `Bottom < Const(v) < Top`.
///
/// Joining two distinct constants collapses to `Top`.
#derive(Eq, @debug.Debug)
pub(all) enum Flat[T] {
  Bottom
  Const(T)
  Top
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
/// - `Bottom` denotes key absence in a lattice relation.
/// - `Empty` denotes an explicitly stored empty interval (`lo > hi`), acting as
///   identity for non-bottom `join` and `widen`.
/// - `lo = None` denotes `-infinity`; `hi = None` denotes `+infinity`.
#derive(Eq, @debug.Debug)
pub enum Interval {
  Bottom
  Empty
  Range(lo~ : Int64?, hi~ : Int64?)
}

///|
/// Constructs the empty interval (`Empty`, strictly above `Bottom`).
pub fn Interval::empty() -> Interval {
  Empty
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
  // `[a, _] <= [b, _]` iff `b <= a` (smaller lower bound is higher in lattice)
  match (a, b) {
    (_, None) => true
    (None, Some(_)) => false
    (Some(x), Some(y)) => y <= x
  }
}

///|
fn leq_hi(a : Int64?, b : Int64?) -> Bool {
  // `[_, a] <= [_, b]` iff `a <= b`
  match (a, b) {
    (_, None) => true
    (None, Some(_)) => false
    (Some(x), Some(y)) => x <= y
  }
}

///|
/// Joins two `Interval` values via interval hull.
pub fn Interval::join_values(self : Interval, other : Interval) -> Interval {
  match (self, other) {
    (Bottom, x) | (x, Bottom) => x
    (Empty, x) | (x, Empty) => x
    (Range(lo=l1, hi=h1), Range(lo=l2, hi=h2)) =>
      Range(lo=min_lo(l1, l2), hi=max_hi(h1, h2))
  }
}

///|
/// Cousot-Cousot interval widening: unstable lower bounds jump to `-infinity`
/// and unstable upper bounds jump to `+infinity`, while stable bounds stay
/// untouched.
pub fn Interval::widen_values(self : Interval, other : Interval) -> Interval {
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
/// Uniformly lifted finite set-union lattice: `Bottom < Empty({}) < {x} < ...`.
///
/// Elements are maintained in canonical sorted deduplicated order according to
/// `Compare`.
#derive(Eq, @debug.Debug)
pub struct ValSet[T] {
  priv elems : Array[T]?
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
  { elems: Some(dedup), }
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
      { elems: Some(out), }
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
      { elems: Some(out), }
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
