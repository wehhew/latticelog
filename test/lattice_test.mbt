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
