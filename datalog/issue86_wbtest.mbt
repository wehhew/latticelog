///|
/// Whitebox tests for Issue #86:
/// - `val_skip` unboxed sentinel invariants & zero-leakage proof across tables,
///   indexes, EDB stores, `LazyGroupCache`, and `ProofArena`
/// - Zero-alloc scalar & interval `ValId` accessors + `intern_interval_raw`
/// - Exhaustive 51-builtin `BuiltinOp` enum round-trip & signature parity

///|
test "issue86: val_skip sentinel layout and zero-alloc scalar/interval accessors" {
  assert_true(val_skip == ValId((TAG_SPECIAL << TAG_SHIFT) | 5U))
  assert_true(val_skip != val_false)
  assert_true(val_skip != val_true)
  assert_true(val_skip != val_bottom)
  assert_true(val_skip != val_top)
  assert_true(val_skip != val_interval_empty)
  assert_false(val_skip.is_int())
  assert_false(val_skip.is_float())
  assert_false(val_skip.is_str())
  assert_false(val_skip.is_bool())

  let vt = new_val_table()
  let ints : Array[Int64] = [
    @int64.MIN_VALUE,
    INLINE_INT_MIN - 1L,
    INLINE_INT_MIN,
    -1L,
    0L,
    1L,
    INLINE_INT_MAX,
    INLINE_INT_MAX + 1L,
    @int64.MAX_VALUE,
  ]
  for x in ints {
    let vid = vt.intern_int(x)
    assert_true(vid.is_int())
    assert_false(vid.is_float())
    assert_false(vid.is_str())
    assert_eq(vt.int_val_unchecked(vid), x)
  }

  let floats : Array[Double] = [-1.0e100, -3.5, 0.0, 2.25, 1.0e100]
  for d in floats {
    let vid = vt.intern_float(d)
    assert_true(vid.is_float())
    assert_false(vid.is_int())
    assert_eq(vt.float_val_unchecked(vid), d)
  }

  let sid = vt.intern_str("latticelog")
  assert_true(sid.is_str())
  assert_false(sid.is_int())
  assert_eq(vt.str_val_unchecked(sid), "latticelog")

  assert_true(val_true.is_bool())
  assert_true(val_false.is_bool())

  // Raw interval interning & zero-alloc accessors parity
  let iv_top = vt.intern_interval_raw(
    IV_FLAG_LO_NEG_INF | IV_FLAG_HI_POS_INF,
    99L,
    -99L,
  )
  assert_true(iv_top == val_interval_top)
  assert_true(vt.iv_lo_is_neg_inf(iv_top))
  assert_true(vt.iv_hi_is_pos_inf(iv_top))

  let iv_emp = vt.intern_interval_raw(b'\x00', 10L, 5L)
  assert_true(iv_emp == val_interval_empty)

  let iv_bnd = vt.intern_interval_raw(b'\x00', -42L, 100L)
  assert_true(iv_bnd == vt.intern_interval(Some(-42L), Some(100L)))
  assert_eq(vt.iv_flags_unchecked(iv_bnd), b'\x00')
  assert_false(vt.iv_lo_is_neg_inf(iv_bnd))
  assert_false(vt.iv_hi_is_pos_inf(iv_bnd))
  assert_eq(vt.iv_lo_unchecked(iv_bnd), -42L)
  assert_eq(vt.iv_hi_unchecked(iv_bnd), 100L)

  let iv_lo_inf = vt.intern_interval_raw(IV_FLAG_LO_NEG_INF, 123L, 7L)
  assert_true(iv_lo_inf == vt.intern_interval(None, Some(7L)))
  assert_true(vt.iv_lo_is_neg_inf(iv_lo_inf))
  assert_false(vt.iv_hi_is_pos_inf(iv_lo_inf))
  assert_eq(vt.iv_hi_unchecked(iv_lo_inf), 7L)

  let iv_hi_inf = vt.intern_interval_raw(IV_FLAG_HI_POS_INF, -8L, 456L)
  assert_true(iv_hi_inf == vt.intern_interval(Some(-8L), None))
  assert_false(vt.iv_lo_is_neg_inf(iv_hi_inf))
  assert_true(vt.iv_hi_is_pos_inf(iv_hi_inf))
  assert_eq(vt.iv_lo_unchecked(iv_hi_inf), -8L)
}

///|
test "issue86: BuiltinOp exhaustive 51-builtin round-trip and signature parity" {
  let names = all_builtin_fn_names()
  assert_eq(names.length(), 51)
  assert_eq(all_builtin_names.length(), all_builtin_ops.length())
  let seen : Array[BuiltinOp] = []
  for name in names {
    let op = match lookup_builtin_op(name) {
      Some(o) => o
      None => abort("missing BuiltinOp for `\{name}`")
    }
    assert_eq(builtin_op_name(op), name)
    for prev in seen {
      assert_true(prev != op)
    }
    seen.push(op)
    let ar = builtin_op_arity(op)
    assert_eq(lookup_builtin_arity(name), Some(ar))
    assert_true(ar >= 0 && ar <= 3)
    ignore(builtin_op_sig(op))
    ignore(builtin_op_fixed_ret(op))
  }
  assert_true(lookup_builtin_op("not_a_builtin") is None)
}

///|
test "issue86: val_skip never leaks into tables, indexes, EDB stores, or ProofArena" {
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Raw(k: Str, s: Str).
      #|rel Num(k: Str, x: Int).
      #|lat F(k: Str; v: Flat<Int>).
      #|lat R(k: Str; r: Interval).
      #|rel OutParsed(k: Str, n: Int).
      #|rel OutFlat(k: Str, n: Int).
      #|rel OutIv(k: Str, lo: Int, hi: Int).
      #|rel OutKleene(k: Str).
      #|rel OutAgg(k: Str, m: Int).
      #|rel OutHeadSkip(k: Str, n: Int).
      #|rel OutSetSkip(k: Str, s: Set).
      #|
      #|// Ground fact with Skip must be silently skipped, never stored
      #|OutParsed("ground_skip", parse_int("nan")).
      #|Raw("ok", "42").
      #|Raw("bad", "nope").
      #|F("one"; 10).
      #|F("top"; 1).
      #|F("top"; 2).
      #|R("bnd"; iv(3, 9)).
      #|R("emp"; iv_empty()).
      #|R("inf"; iv_ge(5)).
      #|Num("ok", 7).
      #|
      #|OutParsed(k, n) :- Raw(k, s), let n = parse_int(s).
      #|OutFlat(k, n) :- F(k; v), let n = flat_unwrap(v).
      #|OutIv(k, lo, hi) :- R(k; r), let lo = iv_lo(r), let hi = iv_hi(r).
      #|OutKleene(k) :- Raw(k, s), (parse_int(s) == 42 || k == "bad").
      #|OutAgg(k, m) :- Raw(k, _), let m = agg min(x) over Num(k, x).
      #|OutHeadSkip(k, parse_int(s)) :- Raw(k, s).
      #|OutSetSkip(k, set[parse_int(s)]) :- Raw(k, s).
    ),
  )
  ignore(eng.run())

  // Semantic checks
  assert_eq(eng.query("OutParsed"), [[Str("ok"), Int(42L)]])
  assert_eq(eng.query("OutFlat"), [[Str("one"), Int(10L)]])
  assert_eq(eng.query("OutIv"), [[Str("bnd"), Int(3L), Int(9L)]])
  assert_eq(eng.query("OutKleene"), [[Str("bad")], [Str("ok")]])
  assert_eq(eng.query("OutAgg"), [[Str("ok"), Int(7L)]])
  assert_eq(eng.query("OutHeadSkip"), [[Str("ok"), Int(42L)]])
  assert_eq(eng.query("OutSetSkip"), [[Str("ok"), Set([Int(42L)])]])

  // Whitebox scan: val_skip must NEVER appear in any Table column, EdbStore, index-backed rows, or ProofArena node
  for tbl in eng.tables {
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      for c = 0; c < tbl.cols.length(); c = c + 1 {
        let vid = tbl.cols[c].get(tid)
        assert_true(vid != val_skip)
        assert_true(vid != val_bottom)
      }
    }
    for fidx in tbl.indexes {
      for b = 0; b < fidx.buckets.length(); b = b + 1 {
        let mut t = fidx.buckets[b]
        while t != -1 {
          assert_true(t >= 0 && t < tbl.len)
          for ic in fidx.cols {
            let vid = tbl.cols[ic].get(t)
            assert_true(vid != val_skip)
            assert_true(vid != val_bottom)
          }
          t = fidx.next_tid.get(t)
        }
      }
    }
    match tbl.edb {
      Some(edb) =>
        for ent in edb.entries {
          for i = 0; i < ent.length(); i = i + 1 {
            assert_true(ent[i] != val_skip)
            assert_true(ent[i] != val_bottom)
          }
        }
      None => ()
    }
  }

  for node in eng.proofs.nodes {
    match node {
      EdbFact(key~, val~, ..) => {
        for v in key {
          assert_true(v != val_skip)
        }
        assert_true(val != Some(val_skip))
      }
      RuleDerivation(head_key~, head_val~, aggregates~, ..) => {
        for v in head_key {
          assert_true(v != val_skip)
        }
        assert_true(head_val != Some(val_skip))
        for a in aggregates {
          for gk in a.group_key {
            assert_true(gk != val_skip)
          }
          assert_true(a.result != val_skip)
        }
      }
      LatticeJoin(key~, val~, ..) => {
        for v in key {
          assert_true(v != val_skip)
        }
        assert_true(val != val_skip)
      }
      Widened(key~, prev_val~, trigger_val~, joined_val~, widened_val~, ..) => {
        for v in key {
          assert_true(v != val_skip)
        }
        assert_true(prev_val != val_skip)
        assert_true(trigger_val != val_skip)
        assert_true(joined_val != val_skip)
        assert_true(widened_val != val_skip)
      }
      Narrowed(key~, prior_val~, rhs_val~, narrowed_val~, ..) => {
        for v in key {
          assert_true(v != val_skip)
        }
        assert_true(prior_val != val_skip)
        assert_true(rhs_val != val_skip)
        assert_true(narrowed_val != val_skip)
      }
      NegatedAbsence(key_pattern~, val_pattern~, reason~, ..) => {
        for v in key_pattern {
          assert_true(v != Some(val_skip))
        }
        assert_true(val_pattern != Some(val_skip))
        match reason {
          ValueMismatch(expected~, actual~) => {
            assert_true(expected != val_skip)
            assert_true(actual != val_skip)
          }
          _ => ()
        }
      }
    }
  }

  // Provenance export must succeed cleanly for every derived fact
  assert_true(eng.explain("OutParsed", [Str("ok"), Int(42L)]) is Some(_))
  assert_true(eng.explain("OutKleene", [Str("bad")]) is Some(_))
  assert_true(eng.explain("OutAgg", [Str("ok"), Int(7L)]) is Some(_))
}

///|
test "issue86: LazyGroupCache ungrouped val_skip, cached agg_counts, CheckLetEq, and interval boundaries" {
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Outer(id: Int, k: Str, s: Str, expect: Int).
      #|rel EmptyTbl(x: Int).
      #|rel Vals(k: Str, x: Int).
      #|rel UngroupedMin(id: Int, m: Int).
      #|rel GroupedCnt(id: Int, k: Str, c: Int).
      #|rel CheckEqOut(id: Int).
      #|
      #|Outer(1, "g1", "42", 42).
      #|Outer(2, "miss", "bad", 42).
      #|Outer(3, "g1", "42", 42).
      #|Outer(4, "g1", "99", 42).
      #|Vals("g1", 10).
      #|Vals("g1", 20).
      #|
      #|// Ungrouped empty min caches val_skip in LazyGroupCache.ungrouped_val and replays cleanly
      #|UngroupedMin(id, m) :- Outer(id, _, _, _), let m = agg min(x) over EmptyTbl(x).
      #|// Interleaved hit -> miss -> cached hit must refresh ctx.agg_counts before returning cached hit
      #|GroupedCnt(id, k, c) :- Outer(id, k, _, _), let c = agg count() over Vals(k, _).
      #|// CheckLetEq (expect already bound) must skip cleanly when parse_int(s) yields val_skip
      #|CheckEqOut(id) :- Outer(id, _, s, expect), let expect = parse_int(s).
    ),
  )
  ignore(eng.run())
  assert_eq(eng.query("UngroupedMin"), [])
  assert_eq(
    eng.query("GroupedCnt"),
    [
      [Int(1L), Str("g1"), Int(2L)],
      [Int(2L), Str("miss"), Int(0L)],
      [Int(3L), Str("g1"), Int(2L)],
      [Int(4L), Str("g1"), Int(2L)],
    ],
  )
  assert_eq(eng.query("CheckEqOut"), [[Int(1L)], [Int(3L)]])

  // Verify provenance recorded matched_count=2 on the SECOND (cached) hit for "g1" (id=3)
  let dag_json = match
    eng.explain("GroupedCnt", [Int(3L), Str("g1"), Int(2L)]) {
    Some(j) => j
    None => abort("missing provenance for cached GroupedCnt hit")
  }
  assert_true(dag_json.stringify().contains("\"matched_count\":2"))

  // Interval saturation & 32-bit fast-path boundary checks
  let vt = new_val_table()
  let max_pt = vt.intern_interval_raw(
    b'\x00',
    9223372036854775807L,
    9223372036854775807L,
  )
  let min_pt = vt.intern_interval_raw(
    b'\x00',
    -9223372036854775808L,
    -9223372036854775808L,
  )
  let one_pt = vt.intern_interval_raw(b'\x00', 1L, 1L)
  let zero_pt = vt.intern_interval_raw(b'\x00', 0L, 0L)
  assert_eq(
    vt.materialize_checked(vt.interval_add(max_pt, one_pt)),
    Interval(lo=Some(9223372036854775807L), hi=None),
  )
  assert_eq(
    vt.materialize_checked(vt.interval_sub(min_pt, one_pt)),
    Interval(lo=None, hi=Some(-9223372036854775808L)),
  )
  assert_eq(
    vt.materialize_checked(vt.interval_sub(zero_pt, min_pt)),
    Interval(lo=Some(9223372036854775807L), hi=None),
  )
  let i32_min_pt = vt.intern_interval_raw(b'\x00', -2147483648L, -2147483648L)
  assert_eq(
    vt.materialize_checked(vt.interval_mul(i32_min_pt, i32_min_pt)),
    Interval(lo=Some(4611686018427387904L), hi=Some(4611686018427387904L)),
  )
  let slow_hi = vt.intern_interval_raw(b'\x00', 2147483648L, 2147483648L)
  assert_eq(
    vt.materialize_checked(vt.interval_mul(slow_hi, slow_hi)),
    Interval(lo=Some(4611686018427387904L), hi=Some(4611686018427387904L)),
  )
  let pos_inf = vt.intern_interval_raw(IV_FLAG_HI_POS_INF, 5L, 0L)
  assert_eq(
    vt.materialize_checked(vt.interval_mul(zero_pt, pos_inf)),
    Interval(lo=Some(0L), hi=Some(0L)),
  )
}

