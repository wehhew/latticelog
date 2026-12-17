///|
#derive(@debug.Debug)
priv struct MinIntTriple {
  a : @lattice.MinInt
  b : @lattice.MinInt
  c : @lattice.MinInt
}

///|
fn gen_int64_interesting(rs : @splitmix.RandomState) -> Int64 {
  match rs.next_uint() % 8U {
    0U => 0L
    1U => 1L
    2U => -1L
    3U => @int64.MIN_VALUE
    4U => @int64.MAX_VALUE
    5U => -268_435_456L
    6U => 268_435_455L
    _ => (rs.next_int() % 20 - 10).to_int64()
  }
}

///|
fn gen_min_int(rs : @splitmix.RandomState) -> @lattice.MinInt {
  if rs.next_uint() % 5U == 0U {
    Bottom
  } else {
    Val(gen_int64_interesting(rs))
  }
}

///|
impl @quickcheck.Arbitrary for MinIntTriple with fn arbitrary(_size, rs) {
  { a: gen_min_int(rs), b: gen_min_int(rs), c: gen_min_int(rs), }
}

///|
impl @shrink.Shrink for MinIntTriple

///|
#derive(@debug.Debug)
priv struct MaxIntTriple {
  a : @lattice.MaxInt
  b : @lattice.MaxInt
  c : @lattice.MaxInt
}

///|
fn gen_max_int(rs : @splitmix.RandomState) -> @lattice.MaxInt {
  if rs.next_uint() % 5U == 0U {
    Bottom
  } else {
    Val(gen_int64_interesting(rs))
  }
}

///|
impl @quickcheck.Arbitrary for MaxIntTriple with fn arbitrary(_size, rs) {
  { a: gen_max_int(rs), b: gen_max_int(rs), c: gen_max_int(rs), }
}

///|
impl @shrink.Shrink for MaxIntTriple

///|
#derive(@debug.Debug)
priv struct FloatTriple {
  a : @lattice.MinFloat
  b : @lattice.MinFloat
  c : @lattice.MinFloat
  x : @lattice.MaxFloat
  y : @lattice.MaxFloat
  z : @lattice.MaxFloat
}

///|
fn gen_finite_double(rs : @splitmix.RandomState) -> Double {
  match rs.next_uint() % 6U {
    0U => 0.0
    1U => -0.0
    2U => 1.5
    3U => -1.5
    4U => 1.0e12
    _ => (rs.next_int() % 100).to_double() / 4.0
  }
}

///|
fn gen_min_float(rs : @splitmix.RandomState) -> @lattice.MinFloat {
  if rs.next_uint() % 5U == 0U {
    @lattice.Lattice::bottom()
  } else {
    match @lattice.MinFloat::from_double(gen_finite_double(rs)) {
      Some(v) => v
      None => @lattice.Lattice::bottom()
    }
  }
}

///|
fn gen_max_float(rs : @splitmix.RandomState) -> @lattice.MaxFloat {
  if rs.next_uint() % 5U == 0U {
    @lattice.Lattice::bottom()
  } else {
    match @lattice.MaxFloat::from_double(gen_finite_double(rs)) {
      Some(v) => v
      None => @lattice.Lattice::bottom()
    }
  }
}

///|
impl @quickcheck.Arbitrary for FloatTriple with fn arbitrary(_size, rs) {
  {
    a: gen_min_float(rs),
    b: gen_min_float(rs),
    c: gen_min_float(rs),
    x: gen_max_float(rs),
    y: gen_max_float(rs),
    z: gen_max_float(rs),
  }
}

///|
impl @shrink.Shrink for FloatTriple

///|
#derive(@debug.Debug)
priv struct FlatTriple {
  a : @lattice.Flat[Int32]
  b : @lattice.Flat[Int32]
  c : @lattice.Flat[Int32]
}

///|
fn gen_flat(rs : @splitmix.RandomState) -> @lattice.Flat[Int32] {
  match rs.next_uint() % 6U {
    0U => Bottom
    1U => Top
    _ => Const(rs.next_int() % 4)
  }
}

///|
impl @quickcheck.Arbitrary for FlatTriple with fn arbitrary(_size, rs) {
  { a: gen_flat(rs), b: gen_flat(rs), c: gen_flat(rs), }
}

///|
impl @shrink.Shrink for FlatTriple

///|
#derive(@debug.Debug)
priv struct IntervalTriple {
  a : @lattice.Interval
  b : @lattice.Interval
  c : @lattice.Interval
}

///|
fn gen_bound(rs : @splitmix.RandomState) -> Int64? {
  if rs.next_uint() % 4U == 0U {
    None
  } else {
    Some(gen_int64_interesting(rs))
  }
}

///|
fn gen_interval(rs : @splitmix.RandomState) -> @lattice.Interval {
  match rs.next_uint() % 7U {
    0U => @lattice.Lattice::bottom()
    1U => @lattice.Interval::empty()
    2U => @lattice.BoundedLattice::top()
    3U => @lattice.Interval::point(gen_int64_interesting(rs))
    _ => @lattice.Interval::range(lo=gen_bound(rs), hi=gen_bound(rs))
  }
}

///|
impl @quickcheck.Arbitrary for IntervalTriple with fn arbitrary(_size, rs) {
  { a: gen_interval(rs), b: gen_interval(rs), c: gen_interval(rs), }
}

///|
impl @shrink.Shrink for IntervalTriple

///|
#derive(@debug.Debug)
priv struct ValSetTriple {
  a : @lattice.ValSet[Int32]
  b : @lattice.ValSet[Int32]
  c : @lattice.ValSet[Int32]
}

///|
fn gen_valset(rs : @splitmix.RandomState) -> @lattice.ValSet[Int32] {
  match rs.next_uint() % 6U {
    0U => @lattice.Lattice::bottom()
    1U => @lattice.ValSet::empty()
    _ => {
      let n = (rs.next_uint() % 5U).reinterpret_as_int()
      let arr : Array[Int32] = []
      for _i = 0; _i < n; _i = _i + 1 {
        arr.push(rs.next_int() % 6)
      }
      @lattice.ValSet::from_array(arr)
    }
  }
}

///|
impl @quickcheck.Arbitrary for ValSetTriple with fn arbitrary(_size, rs) {
  { a: gen_valset(rs), b: gen_valset(rs), c: gen_valset(rs), }
}

///|
impl @shrink.Shrink for ValSetTriple

///|
fn[L : @lattice.Lattice] laws_hold_triple(a : L, b : L, c : L) -> Bool {
  @lattice.check_lattice_laws([a, b, c]) is None
}

///|
fn[L : @lattice.BoundedLattice] bounded_laws_hold_triple(
  a : L,
  b : L,
  c : L,
) -> Bool {
  @lattice.check_bounded_lattice_laws([a, b, c]) is None
}

///|
test "quickcheck 300U: MinInt semilattice laws" {
  @quickcheck.check(
    fn(t : MinIntTriple) { laws_hold_triple(t.a, t.b, t.c) },
    count=300U,
    seed=0x1111_2222_3333_4444UL,
  )
}

///|
test "quickcheck 300U: MaxInt semilattice laws" {
  @quickcheck.check(
    fn(t : MaxIntTriple) { laws_hold_triple(t.a, t.b, t.c) },
    count=300U,
    seed=0x2222_3333_4444_5555UL,
  )
}

///|
test "quickcheck 300U: MinFloat & MaxFloat semilattice laws" {
  @quickcheck.check(
    fn(t : FloatTriple) {
      laws_hold_triple(t.a, t.b, t.c) && laws_hold_triple(t.x, t.y, t.z)
    },
    count=300U,
    seed=0x3333_4444_5555_6666UL,
  )
}

///|
test "quickcheck 300U: Flat bounded lattice laws" {
  @quickcheck.check(
    fn(t : FlatTriple) { bounded_laws_hold_triple(t.a, t.b, t.c) },
    count=300U,
    seed=0x4444_5555_6666_7777UL,
  )
}

///|
test "quickcheck 300U: Interval bounded + widening laws" {
  @quickcheck.check(
    fn(t : IntervalTriple) {
      bounded_laws_hold_triple(t.a, t.b, t.c) &&
      @lattice.check_widening_laws([t.a, t.b, t.c]) is None
    },
    count=300U,
    seed=0x5555_6666_7777_8888UL,
  )
}

///|
test "quickcheck 300U: ValSet semilattice laws" {
  @quickcheck.check(
    fn(t : ValSetTriple) { laws_hold_triple(t.a, t.b, t.c) },
    count=300U,
    seed=0x6666_7777_8888_9999UL,
  )
}

///|
test "exhaustive: BoolOr & BoolAnd lifted bounded lattice laws" {
  let or_all : Array[@lattice.BoolOr] = [Bottom, Val(false), Val(true)]
  assert_eq(@lattice.check_bounded_lattice_laws(or_all), None)
  // Lifted Bottom is distinct from Val(false)
  assert_true(@lattice.BoolOr::Bottom != Val(false))
  assert_true(@lattice.Lattice::leq(@lattice.BoolOr::Bottom, Val(false)))
  assert_true(@lattice.Lattice::leq(@lattice.BoolOr::Val(false), Val(true)))

  let and_all : Array[@lattice.BoolAnd] = [Bottom, Val(true), Val(false)]
  assert_eq(@lattice.check_bounded_lattice_laws(and_all), None)
  // Lifted Bottom is distinct from Val(true)
  assert_true(@lattice.BoolAnd::Bottom != Val(true))
  assert_true(@lattice.Lattice::leq(@lattice.BoolAnd::Bottom, Val(true)))
  assert_true(@lattice.Lattice::leq(@lattice.BoolAnd::Val(true), Val(false)))
}

///|
test "Interval: Empty lifting, normalization, and stable-bound Cousot widening" {
  let bot : @lattice.Interval = @lattice.Lattice::bottom()
  let emp = @lattice.Interval::empty()
  let norm_emp = @lattice.Interval::range(lo=Some(10L), hi=Some(5L))
  assert_eq(norm_emp, emp)
  assert_true(bot != emp)
  assert_true(@lattice.Lattice::leq(bot, emp))
  let pt = @lattice.Interval::point(10L)
  assert_true(@lattice.Lattice::leq(emp, pt))
  assert_eq(@lattice.Lattice::join(emp, pt), pt)
  assert_eq(@lattice.Lattice::join(pt, emp), pt)
  assert_eq(@lattice.WideningLattice::widen(emp, pt), pt)

  // Stable upper bound stays at 10 when lower bound decreases!
  let prev = @lattice.Interval::range(lo=Some(8L), hi=Some(10L))
  let next = @lattice.Interval::range(lo=Some(7L), hi=Some(10L))
  let widened = @lattice.WideningLattice::widen(prev, next)
  assert_eq(widened, @lattice.Interval::range(lo=None, hi=Some(10L)))
  assert_true(widened.contains(-999_999L))
  assert_true(widened.contains(10L))
  assert_false(widened.contains(11L))
}

///|
test "MinFloat & MaxFloat reject NaN/Infinity and canonicalize -0.0" {
  let nan = 0.0 / 0.0
  let inf = 1.0 / 0.0
  assert_eq(@lattice.MinFloat::from_double(nan), None)
  assert_eq(@lattice.MinFloat::from_double(inf), None)
  assert_eq(@lattice.MaxFloat::from_double(-inf), None)
  let neg_z = @lattice.MinFloat::from_double(-0.0).unwrap()
  let pos_z = @lattice.MinFloat::from_double(0.0).unwrap()
  assert_eq(neg_z, pos_z)
  assert_eq(neg_z.value().unwrap().reinterpret_as_uint64(), 0UL)
}

///|
test "check_join_laws detects broken custom lattices" {
  // Non-idempotent join: a + b
  let v1 = @lattice.check_join_laws([1, 2], fn(a, b) { a + b })
  assert_eq(v1, Some(NotIdempotent(0)))
  // Non-commutative join: left projection
  let v2 = @lattice.check_join_laws([1, 2], fn(a, _b) { a })
  assert_eq(v2, Some(NotCommutative(0, 1)))
  // Non-associative (idempotent + commutative): midpoint integer avg
  let v3 = @lattice.check_join_laws([0, 2, 4], fn(a, b) { (a + b) / 2 })
  assert_true(v3 is Some(NotAssociative(_, _, _)))
}

///|
test "MinFloat/MaxFloat/Interval ::bottom() constructors & Interval saturating arithmetic" {
  assert_eq(@lattice.MinFloat::bottom().value(), None)
  assert_eq(@lattice.MaxFloat::bottom().value(), None)
  assert_true(@lattice.Interval::bottom().is_bottom())
  assert_true(@lattice.Interval::top().is_top())
  assert_false(@lattice.Interval::top().is_bounded())
  assert_true(@lattice.Interval::point(7L).is_bounded())

  let emp = @lattice.Interval::empty()
  let top = @lattice.Interval::top()
  let zero = @lattice.Interval::point(0L)
  let p_max = @lattice.Interval::point(@int64.MAX_VALUE)
  let p_min = @lattice.Interval::point(@int64.MIN_VALUE)
  let one = @lattice.Interval::point(1L)
  let neg_one = @lattice.Interval::point(-1L)

  // Empty absorbs before anything else
  assert_eq(emp.add(top), emp)
  assert_eq(top.sub(emp), emp)
  assert_eq(emp.mul(zero), emp)
  assert_eq(zero.mul(emp), emp)

  // Multiplication: 0 * ±inf = 0
  assert_eq(zero.mul(top), zero)
  assert_eq(top.mul(zero), zero)
  assert_eq(
    @lattice.Interval::range(lo=Some(0L), hi=Some(1L)).mul(
      @lattice.Interval::range(lo=Some(1L), hi=None),
    ),
    @lattice.Interval::range(lo=Some(0L), hi=None),
  )

  // INT64_MAX / INT64_MIN saturation (zero trap, sound over-approximation)
  assert_eq(
    p_max.add(one),
    @lattice.Interval::range(lo=Some(@int64.MAX_VALUE), hi=None),
  )
  assert_eq(
    p_min.sub(one),
    @lattice.Interval::range(lo=None, hi=Some(@int64.MIN_VALUE)),
  )
  assert_eq(
    zero.sub(p_min),
    @lattice.Interval::range(lo=Some(@int64.MAX_VALUE), hi=None),
  )
  assert_eq(p_min.mul(one), p_min)
  assert_eq(
    p_min.mul(neg_one),
    @lattice.Interval::range(lo=Some(@int64.MAX_VALUE), hi=None),
  )
}

///|
test "ValSet::bottom() constructor consistency with Lattice::bottom and ValSet::empty" {
  let b : @lattice.ValSet[Int32] = @lattice.ValSet::bottom()
  let lb : @lattice.ValSet[Int32] = @lattice.Lattice::bottom()
  let emp : @lattice.ValSet[Int32] = @lattice.ValSet::empty()
  assert_eq(b, lb)
  assert_true(b.is_bottom())
  assert_true(b != emp)
  assert_true(@lattice.Lattice::leq(b, emp))
  assert_false(@lattice.Lattice::leq(emp, b))
}

///|
test "quickcheck 300U: Interval add/sub/mul monotonicity" {
  @quickcheck.check(
    fn(t : IntervalTriple) {
      let a = t.a
      let b = @lattice.Lattice::join(t.a, t.b) // guarantees a <= b
      let c = t.c
      @lattice.Lattice::leq(a.add(c), b.add(c)) &&
      @lattice.Lattice::leq(a.sub(c), b.sub(c)) &&
      @lattice.Lattice::leq(c.sub(a), c.sub(b)) &&
      @lattice.Lattice::leq(a.mul(c), b.mul(c))
    },
    count=300U,
    seed=0x7777_8888_9999_AAAAUL,
  )
}

///|
#derive(@debug.Debug)
priv struct IntervalThreshCase {
  a : @lattice.Interval
  b : @lattice.Interval
  c : @lattice.Interval
  thresholds : Array[Int64]
}

///|
fn gen_thresholds(rs : @splitmix.RandomState) -> Array[Int64] {
  let n = (rs.next_uint() % 6U).reinterpret_as_int()
  let out : Array[Int64] = Array(capacity=n)
  for _i = 0; _i < n; _i = _i + 1 {
    out.push(gen_int64_interesting(rs))
  }
  out
}

///|
impl @quickcheck.Arbitrary for IntervalThreshCase with fn arbitrary(_size, rs) {
  {
    a: gen_interval(rs),
    b: gen_interval(rs),
    c: gen_interval(rs),
    thresholds: gen_thresholds(rs),
  }
}

///|
impl @shrink.Shrink for IntervalThreshCase

///|
test "quickcheck 300U: Interval meet laws (idempotence, commutativity, associativity, absorption)" {
  @quickcheck.check(
    fn(t : IntervalTriple) {
      @lattice.check_meet_laws([t.a, t.b, t.c], (x, y) => x.meet(y)) is None
    },
    count=300U,
    seed=0x8888_9999_AAAA_BBBBUL,
  )
}

///|
test "quickcheck 300U: Interval narrow & narrow_with_thresholds sandwich + unconditional meet-bound" {
  @quickcheck.check(
    fn(t : IntervalThreshCase) {
      let xs = [t.a, t.b, t.c]
      let ok_laws = @lattice.check_narrowing_laws(xs) is None &&
        @lattice.check_narrow_fn_laws(xs, (old, rhs) => {
          old.narrow_with_thresholds(rhs, t.thresholds)
        }) is None
      if !ok_laws {
        return false
      }
      // Unconditional meet-bound for arbitrary (old, rhs) even when !(rhs <= old)
      for old in xs {
        for rhs in xs {
          let n1 = old.narrow(rhs)
          let n2 = old.narrow_with_thresholds(rhs, t.thresholds)
          let m = old.meet(rhs)
          if !@lattice.Lattice::leq(m, n1) || !@lattice.Lattice::leq(n1, old) {
            return false
          }
          if !@lattice.Lattice::leq(m, n2) || !@lattice.Lattice::leq(n2, old) {
            return false
          }
        }
      }
      true
    },
    count=300U,
    seed=0x9999_AAAA_BBBB_CCCCUL,
  )
}

///|
test "quickcheck 300U: Interval widen_with_thresholds extensiveness, right-monotonicity, refinement & ACC" {
  @quickcheck.check(
    fn(t : IntervalThreshCase) {
      let xs = [t.a, t.b, t.c]
      if @lattice.check_threshold_widening_laws(xs, t.thresholds) is Some(_) {
        return false
      }
      if @lattice.check_widen_fn_laws(xs, (x, y) => {
        x.widen_with_thresholds(y, t.thresholds)
      }) is Some(_) {
        return false
      }
      // Finite ACC check: repeatedly widening a growing chain terminates in <= 2*|T| + 4 steps
      let mut cur = t.a
      let step_iv = @lattice.Interval::range(lo=Some(-1L), hi=Some(1L))
      let limit = 2 * t.thresholds.length() + 4
      let mut stabilized = false
      for _k = 0; _k < limit; _k = _k + 1 {
        let cand = @lattice.Lattice::join(cur, cur.add(step_iv))
        let next = cur.widen_with_thresholds(cand, t.thresholds)
        if next == cur {
          stabilized = true
          break
        }
        cur = next
      }
      stabilized
    },
    count=300U,
    seed=0xAAAA_BBBB_CCCC_DDDDUL,
  )
}

///|
test "hand-calculated: Interval le/ge/lt/gt/meet/narrow/widen_with_thresholds & violation detectors" {
  let bot = @lattice.Interval::bottom()
  let emp = @lattice.Interval::empty()
  let top = @lattice.Interval::top()

  // Half-unbounded constructors & INT64_MIN/MAX boundaries (no overflow)
  assert_eq(
    @lattice.Interval::le(@int64.MIN_VALUE),
    @lattice.Interval::range(lo=None, hi=Some(@int64.MIN_VALUE)),
  )
  assert_true(@lattice.Interval::le(@int64.MIN_VALUE).contains(@int64.MIN_VALUE))
  assert_eq(@lattice.Interval::lt(@int64.MIN_VALUE), emp)
  assert_eq(
    @lattice.Interval::ge(@int64.MAX_VALUE),
    @lattice.Interval::range(lo=Some(@int64.MAX_VALUE), hi=None),
  )
  assert_true(@lattice.Interval::ge(@int64.MAX_VALUE).contains(@int64.MAX_VALUE))
  assert_eq(@lattice.Interval::gt(@int64.MAX_VALUE), emp)
  assert_eq(
    @lattice.Interval::lt(100L),
    @lattice.Interval::range(lo=None, hi=Some(99L)),
  )
  assert_eq(
    @lattice.Interval::gt(-1L),
    @lattice.Interval::range(lo=Some(0L), hi=None),
  )

  // Meet edge cases
  let r1 = @lattice.Interval::range(lo=Some(0L), hi=Some(10L))
  let r2 = @lattice.Interval::range(lo=Some(5L), hi=Some(20L))
  let r3 = @lattice.Interval::range(lo=Some(11L), hi=Some(20L))
  assert_eq(r1.meet(r2), @lattice.Interval::range(lo=Some(5L), hi=Some(10L)))
  assert_eq(r1.meet(r3), emp)
  assert_eq(r1.meet(top), r1)
  assert_eq(r1.meet(emp), emp)
  assert_eq(emp.meet(bot), bot)

  // Threshold widening with unsorted/duplicate/extreme thresholds
  let ts : Array[Int64] = [100L, 10L, 10L, @int64.MIN_VALUE, @int64.MAX_VALUE, -5L]
  let i0 = @lattice.Interval::range(lo=Some(0L), hi=Some(3L))
  let i1 = @lattice.Interval::range(lo=Some(0L), hi=Some(4L))
  assert_eq(
    i0.widen_with_thresholds(i1, ts),
    @lattice.Interval::range(lo=Some(0L), hi=Some(10L)),
  )
  let i2 = @lattice.Interval::range(lo=Some(-1L), hi=Some(10L))
  assert_eq(
    @lattice.Interval::range(lo=Some(0L), hi=Some(10L)).widen_with_thresholds(
      i2, ts,
    ),
    @lattice.Interval::range(lo=Some(-5L), hi=Some(10L)),
  )
  // Crossing past max finite threshold falls back to +inf (using smaller threshold set)
  assert_eq(
    @lattice.Interval::range(lo=Some(0L), hi=Some(10L)).widen_with_thresholds(
      @lattice.Interval::range(lo=Some(0L), hi=Some(101L)),
      [10L, 100L],
    ),
    @lattice.Interval::range(lo=Some(0L), hi=None),
  )

  // Textbook Cousot narrow vs threshold-aware narrow
  let inf_pos = @lattice.Interval::range(lo=Some(0L), hi=None)
  let bounded = @lattice.Interval::range(lo=Some(0L), hi=Some(100L))
  let thresh_hi = @lattice.Interval::range(lo=Some(0L), hi=Some(128L))
  assert_eq(inf_pos.narrow(bounded), bounded)
  assert_eq(inf_pos.narrow(emp), emp)
  // Arbitrary non-<= input normalizes cleanly instead of creating lo > hi
  assert_eq(
    @lattice.Interval::range(lo=None, hi=Some(5L)).narrow(
      @lattice.Interval::range(lo=Some(10L), hi=Some(20L)),
    ),
    emp,
  )
  // Textbook Cousot narrow keeps finite 128; narrow_with_thresholds tightens 128 -> 100
  assert_eq(thresh_hi.narrow(bounded), thresh_hi)
  assert_eq(thresh_hi.narrow_with_thresholds(bounded, [0L, 128L]), bounded)

  // Negative law checker verification (ensure checkers actually detect broken ops!)
  assert_true(
    @lattice.check_narrow_fn_laws([emp, bounded, inf_pos], (_, _) => emp)
    is Some(NarrowBelowRhs(_, _)),
  )
  assert_true(
    @lattice.check_narrow_fn_laws([emp, bounded, inf_pos], (_, _) => top)
    is Some(NarrowAboveOld(_, _)),
  )
  assert_true(
    @lattice.check_meet_laws([r1, r2], (x, _y) => x)
    is Some(MeetNotCommutative(_, _)),
  )
  assert_true(
    @lattice.check_widen_fn_laws([r1, r2], (_, _) => emp)
    is Some(WidenNotExtensive(_, _)),
  )
}
