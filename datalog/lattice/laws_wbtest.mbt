///|
test "proof_pure helpers match Lattice and Eq trait impls" {
  let min_samples : Array[MinInt] = [
    Bottom,
    Val(@int64.MIN_VALUE),
    Val(-1L),
    Val(0L),
    Val(42L),
    Val(@int64.MAX_VALUE),
  ]
  for a in min_samples {
    for b in min_samples {
      assert_eq(a.join_values(b), Lattice::join(a, b))
      assert_eq(a.eq_values(b), a == b)
      assert_eq(a.leq_values(b), Lattice::leq(a, b))
    }
  }
  let max_samples : Array[MaxInt] = [
    Bottom,
    Val(@int64.MIN_VALUE),
    Val(-1L),
    Val(0L),
    Val(42L),
    Val(@int64.MAX_VALUE),
  ]
  for a in max_samples {
    for b in max_samples {
      assert_eq(a.join_values(b), Lattice::join(a, b))
      assert_eq(a.eq_values(b), a == b)
      assert_eq(a.leq_values(b), Lattice::leq(a, b))
    }
  }
  let or_samples : Array[BoolOr] = [Bottom, Val(false), Val(true)]
  for a in or_samples {
    for b in or_samples {
      assert_eq(a.join_values(b), Lattice::join(a, b))
      assert_eq(a.eq_values(b), a == b)
      assert_eq(a.leq_values(b), Lattice::leq(a, b))
    }
  }
  let and_samples : Array[BoolAnd] = [Bottom, Val(false), Val(true)]
  for a in and_samples {
    for b in and_samples {
      assert_eq(a.join_values(b), Lattice::join(a, b))
      assert_eq(a.eq_values(b), a == b)
      assert_eq(a.leq_values(b), Lattice::leq(a, b))
    }
  }
  let flat_samples : Array[Flat[Int64]] = [
    Bottom,
    Const(@int64.MIN_VALUE),
    Const(0L),
    Const(7L),
    Const(@int64.MAX_VALUE),
    Top,
  ]
  for a in flat_samples {
    for b in flat_samples {
      assert_eq(a.join_i64(b), Lattice::join(a, b))
      assert_eq(a.eq_i64(b), a == b)
      assert_eq(a.leq_i64(b), Lattice::leq(a, b))
    }
  }
}
