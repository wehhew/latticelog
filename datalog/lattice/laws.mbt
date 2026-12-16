///|
/// Result of verifying algebraic lattice laws on a sample set of values.
#derive(Eq, @debug.Debug)
pub(all) enum LawViolation {
  /// `x.join(x) != x`
  NotIdempotent(Int32)
  /// `x.join(y) != y.join(x)`
  NotCommutative(Int32, Int32)
  /// `x.join(y).join(z) != x.join(y.join(z))`
  NotAssociative(Int32, Int32, Int32)
  /// `bottom().join(x) != x` or `x.join(bottom()) != x`
  BottomNotIdentity(Int32)
  /// `x.leq(y)` disagrees with `x.join(y) == y`
  LeqInconsistent(Int32, Int32)
  /// `x.join(top()) != top()` or `top().join(x) != top()`
  TopNotAbsorbing(Int32)
  /// `widen(a, b)` fails extensiveness (`!a.leq(w)` or `!b.leq(w)`)
  WidenNotExtensive(Int32, Int32)
}

///|
/// Checks the join-semilattice laws (idempotence, commutativity, associativity,
/// bottom identity, and `leq` consistency) over a finite sample slice.
///
/// Returns `None` if all laws hold on `samples`, or `Some(violation)` with
/// sample indices of the first failing witness.
///
/// ```mbt check
/// test {
///   let samples : Array[@lattice.MinInt] = [Bottom, Val(-5L), Val(0L), Val(42L)]
///   assert_eq(@lattice.check_lattice_laws(samples), None)
/// }
/// ```
pub fn[L : Lattice] check_lattice_laws(samples : ArrayView[L]) -> LawViolation? {
  let bot : L = Lattice::bottom()
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    if x.join(x) != x {
      return Some(NotIdempotent(i))
    }
    if bot.join(x) != x || x.join(bot) != x {
      return Some(BottomNotIdentity(i))
    }
  }
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    for j = 0; j < n; j = j + 1 {
      let y = samples[j]
      let xy = x.join(y)
      let yx = y.join(x)
      if xy != yx {
        return Some(NotCommutative(i, j))
      }
      if x.leq(y) != (xy == y) {
        return Some(LeqInconsistent(i, j))
      }
    }
  }
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    for j = 0; j < n; j = j + 1 {
      let y = samples[j]
      let xy = x.join(y)
      for k = 0; k < n; k = k + 1 {
        let z = samples[k]
        if xy.join(z) != x.join(y.join(z)) {
          return Some(NotAssociative(i, j, k))
        }
      }
    }
  }
  None
}

///|
/// Checks the bounded-lattice laws (all semilattice laws plus `top` absorption).
pub fn[L : BoundedLattice] check_bounded_lattice_laws(
  samples : ArrayView[L],
) -> LawViolation? {
  match check_lattice_laws(samples) {
    Some(v) => return Some(v)
    None => ()
  }
  let top : L = BoundedLattice::top()
  for i = 0; i < samples.length(); i = i + 1 {
    let x = samples[i]
    if Lattice::join(x, top) != top || Lattice::join(top, x) != top {
      return Some(TopNotAbsorbing(i))
    }
  }
  None
}

///|
/// Checks the widening extensiveness law: for all `a, b`, `a <= widen(a, b)`
/// and `b <= widen(a, b)`.
pub fn[L : WideningLattice] check_widening_laws(
  samples : ArrayView[L],
) -> LawViolation? {
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let a = samples[i]
    for j = 0; j < n; j = j + 1 {
      let b = samples[j]
      let w = a.widen(b)
      if !Lattice::leq(a, w) || !Lattice::leq(b, w) {
        return Some(WidenNotExtensive(i, j))
      }
    }
  }
  None
}

///|
/// Checks the three core semilattice laws (idempotence, commutativity,
/// associativity) for a raw non-bottom `join` function (such as user-supplied
/// callbacks passed to `Engine::register_lattice`).
pub fn[T : Eq] check_join_laws(
  samples : ArrayView[T],
  join : (T, T) -> T,
) -> LawViolation? {
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    if join(x, x) != x {
      return Some(NotIdempotent(i))
    }
  }
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    for j = 0; j < n; j = j + 1 {
      let y = samples[j]
      if join(x, y) != join(y, x) {
        return Some(NotCommutative(i, j))
      }
    }
  }
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    for j = 0; j < n; j = j + 1 {
      let y = samples[j]
      let xy = join(x, y)
      for k = 0; k < n; k = k + 1 {
        let z = samples[k]
        if join(xy, z) != join(x, join(y, z)) {
          return Some(NotAssociative(i, j, k))
        }
      }
    }
  }
  None
}
