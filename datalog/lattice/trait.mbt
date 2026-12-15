///|
/// Join-semilattice with a distinguished least element (`bottom`).
///
/// Every implementation must satisfy the semilattice laws:
/// - Idempotence: `x.join(x) == x`
/// - Commutativity: `x.join(y) == y.join(x)`
/// - Associativity: `x.join(y).join(z) == x.join(y.join(z))`
/// - Bottom identity: `Self::bottom().join(x) == x`
pub(open) trait Lattice: Eq {
  /// Returns the least element (bottom / absence) of the lattice.
  fn bottom() -> Self

  /// Returns the least upper bound of `self` and `other`.
  fn join(Self, Self) -> Self

  /// Partial order check `self <= other` (defaults to `self.join(other) == other`).
  fn leq(Self, Self) -> Bool = _
}

///|
impl Lattice with fn leq(self, other) {
  self.join(other) == other
}

///|
/// Join-semilattice that also has a greatest element (`top`).
///
/// Must additionally satisfy `x.join(Self::top()) == Self::top()`.
pub(open) trait BoundedLattice: Lattice {
  /// Returns the greatest element (top) of the lattice.
  fn top() -> Self
}

///|
/// Lattice equipped with a Cousot-style widening operator for enforcing
/// termination on infinite ascending chains.
///
/// Must satisfy extensiveness: `a.leq(a.widen(b))` and `b.leq(a.widen(b))`.
pub(open) trait WideningLattice: Lattice {
  /// Widens `self` (previous value) toward `other` (newly joined value).
  fn widen(Self, Self) -> Self
}
