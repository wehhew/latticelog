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

///|
/// Violation of the narrowing sandwich law (`rhs <= narrow(old, rhs) <= old`
/// whenever `rhs <= old`).
#derive(Eq, @debug.Debug)
pub(all) enum NarrowLawViolation {
  /// `rhs.leq(narrow(old, rhs))` failed for sample indices `(old_idx, rhs_idx)`.
  NarrowBelowRhs(Int32, Int32)
  /// `narrow(old, rhs).leq(old)` failed for sample indices `(old_idx, rhs_idx)`.
  NarrowAboveOld(Int32, Int32)
}

///|
/// Violation of the algebraic meet-semilattice and lattice absorption laws.
#derive(Eq, @debug.Debug)
pub(all) enum MeetLawViolation {
  /// `meet(x, x) != x`
  MeetNotIdempotent(Int32)
  /// `meet(x, y) != meet(y, x)`
  MeetNotCommutative(Int32, Int32)
  /// `meet(meet(x, y), z) != meet(x, meet(y, z))`
  MeetNotAssociative(Int32, Int32, Int32)
  /// `join(x, meet(x, y)) != x`
  JoinMeetAbsorption(Int32, Int32)
  /// `meet(x, join(x, y)) != x`
  MeetJoinAbsorption(Int32, Int32)
  /// `x.leq(y)` disagrees with `meet(x, y) == x`
  MeetLeqInconsistent(Int32, Int32)
}

///|
/// Violation of threshold-guided widening properties (extensiveness, right-argument
/// monotonicity, and refinement wrt plain widening).
///
/// Note: Cousot widening is intentionally NOT monotone in its first argument.
#derive(Eq, @debug.Debug)
pub(all) enum ThresholdWidenViolation {
  /// `widen_t(a, b)` failed extensiveness (`!a.leq(w)` or `!b.leq(w)`).
  ThresholdWidenNotExtensive(Int32, Int32)
  /// Right-monotonicity failed: `b1 <= b2` yet `!(widen_t(a, b1) <= widen_t(a, b2))`.
  ThresholdWidenNotRightMonotone(Int32, Int32, Int32)
  /// Refinement failed: `!(widen_t(a, b) <= widen(a, b))`.
  ThresholdWidenNotRefining(Int32, Int32)
}

///|
/// Checks the narrowing sandwich law (`rhs <= narrow(old, rhs) <= old`) for all
/// ordered pairs `(old, rhs)` in `samples` satisfying `rhs <= old`.
pub fn[L : WideningLattice] check_narrowing_laws(
  samples : ArrayView[L],
) -> NarrowLawViolation? {
  check_narrow_fn_laws(samples, (a, b) => WideningLattice::narrow(a, b))
}

///|
/// Checks the narrowing sandwich law (`rhs <= narrow_fn(old, rhs) <= old`) for a
/// supplied narrowing function over all ordered pairs `(old, rhs)` with `rhs <= old`.
pub fn[L : Lattice] check_narrow_fn_laws(
  samples : ArrayView[L],
  narrow_fn : (L, L) -> L,
) -> NarrowLawViolation? {
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let old = samples[i]
    for j = 0; j < n; j = j + 1 {
      let rhs = samples[j]
      if Lattice::leq(rhs, old) {
        let narrowed = narrow_fn(old, rhs)
        if !Lattice::leq(rhs, narrowed) {
          return Some(NarrowBelowRhs(i, j))
        }
        if !Lattice::leq(narrowed, old) {
          return Some(NarrowAboveOld(i, j))
        }
      }
    }
  }
  None
}

///|
/// Checks widening extensiveness (`a <= w` and `b <= w`) for a supplied widening
/// function (such as threshold widening or custom `widen` callbacks).
pub fn[L : Lattice] check_widen_fn_laws(
  samples : ArrayView[L],
  widen_fn : (L, L) -> L,
) -> LawViolation? {
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let a = samples[i]
    for j = 0; j < n; j = j + 1 {
      let b = samples[j]
      let w = widen_fn(a, b)
      if !Lattice::leq(a, w) || !Lattice::leq(b, w) {
        return Some(WidenNotExtensive(i, j))
      }
    }
  }
  None
}

///|
/// Checks the meet-semilattice and lattice absorption laws (idempotence,
/// commutativity, associativity, `join`/`meet` absorption, and `leq` consistency)
/// for a supplied `meet` operator on `L : Lattice`.
pub fn[L : Lattice] check_meet_laws(
  samples : ArrayView[L],
  meet : (L, L) -> L,
) -> MeetLawViolation? {
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    if meet(x, x) != x {
      return Some(MeetNotIdempotent(i))
    }
  }
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    for j = 0; j < n; j = j + 1 {
      let y = samples[j]
      let xy = meet(x, y)
      let yx = meet(y, x)
      if xy != yx {
        return Some(MeetNotCommutative(i, j))
      }
      if Lattice::join(x, xy) != x {
        return Some(JoinMeetAbsorption(i, j))
      }
      if meet(x, Lattice::join(x, y)) != x {
        return Some(MeetJoinAbsorption(i, j))
      }
      if Lattice::leq(x, y) != (xy == x) {
        return Some(MeetLeqInconsistent(i, j))
      }
    }
  }
  for i = 0; i < n; i = i + 1 {
    let x = samples[i]
    for j = 0; j < n; j = j + 1 {
      let y = samples[j]
      let xy = meet(x, y)
      for k = 0; k < n; k = k + 1 {
        let z = samples[k]
        if meet(xy, z) != meet(x, meet(y, z)) {
          return Some(MeetNotAssociative(i, j, k))
        }
      }
    }
  }
  None
}

///|
/// Checks threshold-guided widening laws over `samples` and `thresholds`:
/// 1. Extensiveness: `a <= w` and `b <= w`;
/// 2. Right-argument monotonicity: `b1 <= b2 => widen_t(a, b1) <= widen_t(a, b2)`;
/// 3. Refinement wrt plain widening: `widen_t(a, b) <= widen(a, b)`.
pub fn check_threshold_widening_laws(
  samples : ArrayView[Interval],
  thresholds : ArrayView[Int64],
) -> ThresholdWidenViolation? {
  let n = samples.length()
  for i = 0; i < n; i = i + 1 {
    let a = samples[i]
    for j = 0; j < n; j = j + 1 {
      let b = samples[j]
      let wt = a.widen_with_thresholds(b, thresholds)
      if !Lattice::leq(a, wt) || !Lattice::leq(b, wt) {
        return Some(ThresholdWidenNotExtensive(i, j))
      }
      let wp = WideningLattice::widen(a, b)
      if !Lattice::leq(wt, wp) {
        return Some(ThresholdWidenNotRefining(i, j))
      }
      for k = 0; k < n; k = k + 1 {
        let b2 = samples[k]
        if Lattice::leq(b, b2) {
          let wt2 = a.widen_with_thresholds(b2, thresholds)
          if !Lattice::leq(wt, wt2) {
            return Some(ThresholdWidenNotRightMonotone(i, j, k))
          }
        }
      }
    }
  }
  None
}
