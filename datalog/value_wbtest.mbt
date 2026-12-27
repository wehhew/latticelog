///|
fn ValTable::as_int(self : ValTable, id : ValId) -> Int64? {
  if id.is_int() {
    Some(self.int_val_unchecked(id))
  } else {
    None
  }
}

///|
fn ValTable::as_str(self : ValTable, id : ValId) -> String? {
  if id.is_str() {
    Some(self.str_val_unchecked(id))
  } else {
    None
  }
}

///|
test "ValId 29-bit inline int packing & overflow boundaries" {
  let vt = new_val_table()
  let cases : Array[Int64] = [
    0L,
    1L,
    -1L,
    42L,
    -42L,
    268_435_455L,
    -268_435_456L,
    268_435_456L,
    -268_435_457L,
    @int64.MAX_VALUE,
    @int64.MIN_VALUE,
  ]
  for x in cases {
    let id = vt.intern_int(x)
    assert_eq(vt.as_int(id), Some(x))
    assert_eq(vt.materialize(id), Int(x))
    // Canonical uniqueness
    assert_true(vt.intern_int(x) == id)
  }
  // Verify inline vs big tag boundary
  assert_eq(vt.intern_int(268_435_455L).tag(), TAG_INLINE_INT)
  assert_eq(vt.intern_int(-268_435_456L).tag(), TAG_INLINE_INT)
  assert_eq(vt.intern_int(268_435_456L).tag(), TAG_BIG_INT)
  assert_eq(vt.intern_int(-268_435_457L).tag(), TAG_BIG_INT)
}

///|
test "ValTable hash-consing: Str, Float (-0.0/NaN), CSR Set, Interval, Custom" {
  let vt = new_val_table()
  // Zero-alloc StringView interning matches String interning
  let s1 = vt.intern_str("hello")
  let s2 = vt.intern_str_view("xxhelloyy".clamped_view(start=2, end=7))
  assert_true(s1 == s2)
  assert_eq(vt.as_str(s1), Some("hello"))

  // Float canonicalization & NaN/Inf rejection
  let f0 = vt.intern_float(-0.0)
  let f1 = vt.intern_float(0.0)
  assert_true(f0 == f1)
  let nan_err = try {
    ignore(vt.intern_float(0.0 / 0.0))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(nan_err, Some(FloatNonFinite))

  // CSR Set canonicalization & O(m+n) union/intersect/diff
  let a = vt.intern_str("a")
  let b = vt.intern_str("b")
  let c = vt.intern_str("c")
  let set1 = vt.intern_set([b, a, b])
  let set2 = vt.intern_set([a, b])
  assert_true(set1 == set2)
  assert_eq(vt.set_len(set1), 2)
  assert_true(vt.set_contains(set1, a))
  assert_false(vt.set_contains(set1, c))
  let set3 = vt.intern_set([b, c])
  let u = vt.set_union(set1, set3)
  assert_eq(vt.set_len(u), 3)
  assert_true(vt.set_union(u, set1) == u) // subsumption fast-path
  assert_true(vt.set_intersect(set1, set3) == vt.intern_set([b]))
  assert_true(vt.set_diff(u, set3) == vt.intern_set([a]))

  // Interval normalization (lo > hi -> VAL_INTERVAL_EMPTY) & Cousot widen
  let emp = vt.intern_interval(Some(10L), Some(5L))
  assert_true(emp == val_interval_empty)
  let iv1 = vt.intern_interval(Some(8L), Some(10L))
  let iv2 = vt.intern_interval(Some(7L), Some(10L))
  let w = vt.interval_widen(iv1, iv2)
  assert_eq(vt.materialize(w), Interval(lo=None, hi=Some(10L)))
  assert_true(vt.interval_join(emp, iv1) == iv1)

  // Custom hash-consing
  let c1 = vt.intern_custom(1, b"abc")
  let c2 = vt.intern_custom(1, b"abc")
  let c3 = vt.intern_custom(2, b"abc")
  assert_true(c1 == c2)
  assert_true(c1 != c3)
}

///|
test "4-target checked Int64 & Double arithmetic guards" {
  assert_eq(checked_add_i64(10L, 20L), 30L)
  assert_eq(
    checked_mul_i64(268_435_455L, 268_435_455L),
    72_057_593_501_057_025L,
  )
  let div0 = try {
    ignore(checked_div_i64(1L, 0L))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(div0, Some(DivisionByZero))
  let mod0 = try {
    ignore(checked_mod_i64(1L, 0L))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(mod0, Some(DivisionByZero))
  let div_ov = try {
    ignore(checked_div_i64(@int64.MIN_VALUE, -1L))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(div_ov, Some(IntegerOverflow))
  let mod_ov = try {
    ignore(checked_mod_i64(@int64.MIN_VALUE, -1L))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(mod_ov, Some(IntegerOverflow))
  let add_ov = try {
    ignore(checked_add_i64(@int64.MAX_VALUE, 1L))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(add_ov, Some(IntegerOverflow))
  let mul_ov = try {
    ignore(checked_mul_i64(@int64.MAX_VALUE, 2L))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(mul_ov, Some(IntegerOverflow))
}

///|
test "semantic_compare uses lexical string order (not shortlex)" {
  let vt = new_val_table()
  let z = vt.intern_str("z")
  let aa = vt.intern_str("aa")
  assert_true(vt.semantic_compare_memo(aa, z, SetSortMemo::new()) < 0)
  assert_true(vt.semantic_compare_memo(z, aa, SetSortMemo::new()) > 0)
}

///|
test "ValTable arena and string byte budgets enforce hard caps" {
  let vt = new_val_table(max_arena_cells=5, max_string_bytes=16)
  let s_err = try {
    ignore(vt.intern_str("123456789")) // 18 UTF-16 bytes > 16
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(s_err, Some(ResourceLimitExceeded))

  let a_err = try {
    for i = 0; i < 10; i = i + 1 {
      ignore(vt.intern_int(300_000_000L + i.to_int64()))
    }
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(a_err, Some(ResourceLimitExceeded))
}

///|
test "DatalogError format_diagnostic renders line, caret, and hint" {
  let src = "rel Edge(a: Str, b: Str).\nDist(x; d) :- Edge(x, y)."
  let err = DatalogError::make(
    UnboundVariable,
    "head variable `d` is not positively bound",
    span={ offset: 34, length: 1, line: 2, column: 9, },
    source=src,
    hint="bind `d` in a positive body atom before using it in the head",
  )
  let rendered = err.format_diagnostic()
  assert_true(rendered.contains("error[E002]"))
  assert_true(rendered.contains("line 2, column 9"))
  assert_true(rendered.contains("^"))
  assert_true(rendered.contains("hint:"))
}

///|
test "Audit P1 #3 & P2 whitebox: custom bool filter disambiguation and \\u surrogate pair" {
  // Custom registered boolean function works directly as a filter in rule body
  let env = empty_check_env()
  env.add_fn("is_valid", 1, false)
  let ast = parse_program(
    "rel Input(x: Str). rel Good(x: Str). Good(x) :- Input(x), is_valid(x).",
  )
  let checked = check_program(ast, [], [], env)
  assert_eq(checked.rules.length(), 1)
  assert_true(checked.rules[0].body[0] is PosAtom(_))
  assert_true(checked.rules[0].body[1] is Filter(Call("is_valid", _, _)))

  // Unverified custom function on active lattice var still triggers E006
  let err_e006 = try {
    let ast2 = parse_program(
      "lat Dist(a: Str; c: Min<Int>). Dist(a; is_valid(d)) :- Dist(a; d).",
    )
    ignore(check_program(ast2, [], [], env))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_e006, Some(NonMonotoneLatticeRead))

  // UTF-16 surrogate pair escape decodes to exact Unicode scalar U+1F600
  let toks = tokenize("\"\\uD83D\\uDE00\"")
  assert_true(toks[0].kind == StrLit("😀"))
}

///|
test "Phase A whitebox: val_interval_top, Interval ops, checked_double_to_int64, atomic budget, nested Set, diagnostics" {
  // 1. Pre-interned val_interval_top & unified Interval arithmetic matches @lattice.Interval
  let vt = new_val_table()
  assert_true(vt.intern_interval(None, None) == val_interval_top)
  assert_false(vt.interval_is_bounded(val_interval_top))
  assert_true(ValTable::interval_not_empty(val_interval_top))
  assert_true(ValTable::interval_is_empty(val_interval_empty))
  let iv_zero = vt.intern_interval(Some(0L), Some(0L))
  assert_true(vt.interval_mul(iv_zero, val_interval_top) == iv_zero)
  assert_true(
    vt.interval_mul(val_interval_empty, iv_zero) == val_interval_empty,
  )
  let iv_min = vt.intern_interval(
    Some(@int64.MIN_VALUE),
    Some(@int64.MIN_VALUE),
  )
  let iv_neg1 = vt.intern_interval(Some(-1L), Some(-1L))
  let prod = vt.interval_mul(iv_min, iv_neg1)
  assert_eq(vt.materialize(prod), Interval(lo=Some(@int64.MAX_VALUE), hi=None))
  assert_eq(
    @lattice.Interval::point(@int64.MIN_VALUE).mul(
      @lattice.Interval::point(-1L),
    ),
    @lattice.Interval::range(lo=Some(@int64.MAX_VALUE), hi=None),
  )
  let iv_0_10 = vt.intern_interval(Some(0L), Some(10L))
  assert_true(vt.interval_lo_le(iv_0_10, 0L))
  assert_false(vt.interval_lo_le(iv_0_10, -1L))
  assert_true(vt.interval_hi_ge(iv_0_10, 10L))
  assert_false(vt.interval_hi_ge(iv_0_10, 11L))
  assert_false(vt.interval_lo_le(val_interval_empty, 0L))

  // 2. checked_double_to_int64 strict [-2^63, 2^63) guard
  assert_eq(checked_double_to_int64(-9223372036854775808.0), @int64.MIN_VALUE)
  assert_eq(checked_double_to_int64(42.9), 42L)
  let ov_pos = try {
    ignore(checked_double_to_int64(9223372036854775808.0))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(ov_pos, Some(IntegerOverflow))

  // 3. Atomic check_and_charge: failing arena_cells must NOT leak string_bytes
  let vt_small = new_val_table(max_arena_cells=4, max_string_bytes=100)
  let before_bytes = vt_small.string_bytes
  let err_atomic = try {
    ignore(vt_small.intern_str("hello"))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_atomic, Some(ResourceLimitExceeded))
  assert_eq(vt_small.string_bytes, before_bytes)

  // 4. concat_str pre-checks max_string_bytes before allocation
  let vt_str = new_val_table(max_arena_cells=100, max_string_bytes=20)
  let sa = vt_str.intern_str("abcd") // 8 bytes
  let sb = vt_str.intern_str("efgh") // 8 bytes -> 16 total
  let err_cat = try {
    ignore(vt_str.concat_str(sa, sb)) // would need +16 -> 32 > 20
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_cat, Some(ResourceLimitExceeded))

  // 5. Memoized nested Set semantic_compare
  let s_a = vt.intern_set([vt.intern_str("b"), vt.intern_str("a")])
  let s_b = vt.intern_set([vt.intern_str("c")])
  let outer1 = vt.intern_set([s_b, s_a])
  let outer2 = vt.intern_set([s_a, s_b])
  assert_eq(vt.semantic_compare_memo(outer1, outer2, SetSortMemo::new()), 0)

  // 6. format_diagnostic tab/non-BMP/multiline alignment & EngineAborted wording
  let src = "\t😀 bad\nline2"
  let diag = DatalogError::make(
    Syntax,
    "test",
    span={ offset: 4, length: 10, line: 1, column: 4, },
    source=src,
  ).format_diagnostic()
  assert_true(diag.contains("1 | \t😀 bad\n  | \t  ^~~"))
  assert_true(
    DatalogError::engine_aborted().message().contains("runtime error"),
  )

  // 7. CheckedProgram explicitly records `agg_group_by` including let-bound variables
  let ast = parse_program(
    "rel N(x: Int). rel E(a: Int, b: Int). rel O(x: Int, n: Int). O(x, n) :- N(x), let y = x + 1, let n = agg count() over E(y, _).",
  )
  let checked = check_program(ast, [], [], empty_check_env())
  assert_eq(checked.get_agg_meta(0, 2).1, ["y"])
}

///|
test "Issue #1 whitebox: chained agg_group_by, custom_fns collision, combine_same_mono symmetry, multi-round check_program" {
  // 1. P1 #4 exact `agg_group_by` verification for `agg1 -> agg2` and `agg1 -> let -> agg2`
  let chain_ast = parse_program(
    (
      #|rel A(x: Int).
      #|rel E(a: Int, b: Int).
      #|rel O1(x: Int, m: Int).
      #|rel O2(x: Int, m: Int).
      #|O1(x, m) :- A(x), let n = agg count() over E(x, _), let m = agg count() over E(n, _).
      #|O2(x, m) :- A(x), let n = agg count() over E(x, _), let y = n + 1, let m = agg count() over E(y, _).
    ),
  )
  let chain_checked = check_program(chain_ast, [], [], empty_check_env())
  assert_eq(chain_checked.get_agg_meta(0, 1).1, ["x"])
  assert_eq(chain_checked.get_agg_meta(0, 2).1, ["n"])
  assert_eq(chain_checked.get_agg_meta(1, 1).1, ["x"])
  assert_eq(chain_checked.get_agg_meta(1, 3).1, ["y"])

  // 2. P2 #1: relation/lattice name colliding with custom registered fn -> DuplicateDeclaration
  let env = empty_check_env()
  env.add_fn("my_fn", 1, false)
  let err_rel_fn = try {
    ignore(check_program(parse_program("rel my_fn(x: Int)."), [], [], env))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_rel_fn, Some(DuplicateDeclaration))
  let err_lat_fn = try {
    ignore(
      check_program(parse_program("lat my_fn(x: Int; v: BoolOr)."), [], [], env),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_lat_fn, Some(DuplicateDeclaration))

  // 3. P2 #2: combine_same_mono is commutative on Flat(Any) vs Flat(Int)
  let fa = Mono(Flat(Any))
  let fi = Mono(Flat(Int))
  assert_true(combine_same_mono(fa, fi) == Mono(Flat(Int)))
  assert_true(combine_same_mono(fi, fa) == Mono(Flat(Int)))

  // 4. P2 #5: multi-round check_program catches cross-round E003 & E006 cycles and keeps AST pure
  let src1 =
    #|rel In(x: Int).
    #|rel A(x: Int).
    #|rel B(x: Int).
    #|B(x) :- A(x).
  let p1_ast = parse_program(src1)
  let c1 = check_program(p1_ast, [], [], empty_check_env())
  // Pure AST: `resolve_rule_body_calls` did not mutate `p1_ast` in place
  let existing1 : Array[(RuleStmt, String)] = []
  for i = 0; i < c1.rules.length(); i = i + 1 {
    existing1.push((c1.rules[i], c1.rule_sources[i]))
  }
  let src2_e003 = "A(x) :- In(x), not B(x)."
  let err_e003 = try {
    ignore(
      check_program(
        parse_program(src2_e003),
        c1.schemas,
        existing1,
        empty_check_env(),
      ),
    )
    None
  } catch {
    e => Some((e.kind(), e.source()))
  }
  assert_eq(err_e003, Some((StratificationCycle, Some(src2_e003))))

  // Cross-round E006 merge: L (Min<Int>) and H (Max<Int>) merged into one SCC by round 2
  let src_l1 =
    #|lat L(x: Str; c: Min<Int>).
    #|lat H(x: Str; c: Max<Int>).
    #|L(x; v) :- H(x; v).
  let cl1 = check_program(parse_program(src_l1), [], [], empty_check_env())
  let existing_l1 : Array[(RuleStmt, String)] = [
    (cl1.rules[0], cl1.rule_sources[0]),
  ]
  let src_l2 = "H(x; v) :- L(x; v)."
  let err_cross_e006 = try {
    ignore(
      check_program(
        parse_program(src_l2),
        cl1.schemas,
        existing_l1,
        empty_check_env(),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_cross_e006, Some(NonMonotoneLatticeRead))
}

///|
test "Contract audit whitebox: concat_str zero-alloc cache hit, IntervalEmpty format, & strict inter-stratum edge" {
  // 1. ValTable::concat_str cache hit near max_string_bytes MUST succeed with 0 extra bytes!
  let vt = new_val_table(max_arena_cells=100, max_string_bytes=20)
  let sa = vt.intern_str("ab") // 4 bytes
  let sb = vt.intern_str("cd") // 4 bytes -> 8
  let sab = vt.intern_str("abcd") // 8 bytes -> 16 (remaining = 4 < 8!)
  let hit = vt.concat_str(sa, sb)
  assert_true(hit == sab)
  assert_eq(vt.string_bytes, 16)
  // Cache miss exceeding max_string_bytes still fails cleanly before allocation
  let miss_err = try {
    ignore(vt.concat_str(sb, sa)) // "cdab" not interned; 16 + 8 > 20
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(miss_err, Some(ResourceLimitExceeded))
  assert_eq(vt.string_bytes, 16)
  // Cache miss exceeding max_arena_cells also fails atomically without leaking string_bytes
  let vt_cells = new_val_table(max_arena_cells=6, max_string_bytes=1000)
  let ca = vt_cells.intern_str("a") // cells: 4 -> 5
  let cb = vt_cells.intern_str("b") // cells: 5 -> 6 (at limit!)
  let before_b = vt_cells.string_bytes
  let cell_err = try {
    ignore(vt_cells.concat_str(ca, cb)) // would need cell 7 > 6
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(cell_err, Some(ResourceLimitExceeded))
  assert_eq(vt_cells.string_bytes, before_b)

  // 2. format_val aligns with DSL keyword `IntervalEmpty`
  assert_eq(vt.format_val(val_interval_empty), "IntervalEmpty")

  // 3. Cross-stratum unused `flat_unwrap(c)` MUST mark inter-stratum edge `is_strict == true`
  let checked = check_program(
    parse_program(
      "lat F(k: Str; c: Flat<Int>). rel Out(k: Str). Out(k) :- F(k; c), let unused = flat_unwrap(c).",
    ),
    [],
    [],
    empty_check_env(),
  )
  let s_f = checked.rel_stratum[checked.name_to_id["F"]]
  let s_out = checked.rel_stratum[checked.name_to_id["Out"]]
  assert_true(s_f != s_out)
  assert_eq(checked.stratum_edges[s_f], [(s_out, true)])
}

///|
test "Wave 1 slim-wasm-generics whitebox: sort_valids_u32, SetSortMemo, str_split_set compaction, registries, and sort_strings_lex" {
  // 1. sort_valids_u32 & sort_dedup_valids_inplace: unsigned UInt32 ordering (high bit set!) across insertion & heap paths
  let empty_ids : Array[ValId] = []
  sort_dedup_valids_inplace(empty_ids)
  assert_eq(empty_ids.length(), 0)

  let single_ids : Array[ValId] = [ValId(0x8000_0000U)]
  sort_dedup_valids_inplace(single_ids)
  assert_true(single_ids == [ValId(0x8000_0000U)])

  // Boundary <= 16 (insertion sort) with high-bit UInt32 values & duplicates
  let small_ids : Array[ValId] = [
    ValId(0xFFFF_FFFFU),
    ValId(0x0000_0000U),
    ValId(0x8000_0000U),
    ValId(0x7FFF_FFFFU),
    ValId(0x8000_0001U),
    ValId(0x8000_0000U),
    ValId(0x0000_0001U),
    ValId(0xFFFF_FFFFU),
  ]
  sort_dedup_valids_inplace(small_ids)
  assert_true(
    small_ids ==
    [
      ValId(0x0000_0000U),
      ValId(0x0000_0001U),
      ValId(0x7FFF_FFFFU),
      ValId(0x8000_0000U),
      ValId(0x8000_0001U),
      ValId(0xFFFF_FFFFU),
    ],
  )

  // Boundary > 16 (heapsort) with 100 scrambled values spanning low & high UInt32 halves + dups
  let large_ids : Array[ValId] = []
  for i = 0; i < 64; i = i + 1 {
    let lo_v = (63 - i).reinterpret_as_uint()
    let hi_v = 0x8000_0000U + ((i * 37) % 64).reinterpret_as_uint()
    large_ids.push(ValId(hi_v))
    large_ids.push(ValId(lo_v))
    if i % 5 == 0 {
      large_ids.push(ValId(hi_v))
      large_ids.push(ValId(lo_v))
    }
  }
  sort_dedup_valids_inplace(large_ids)
  assert_eq(large_ids.length(), 128)
  for i = 0; i < 64; i = i + 1 {
    assert_eq(large_ids[i].0, i.reinterpret_as_uint())
    assert_eq(large_ids[64 + i].0, 0x8000_0000U + i.reinterpret_as_uint())
  }

  // 2. SetSortMemo: empty get, multi-resize growth (>50% load), and in-place overwrite
  let memo = SetSortMemo::new()
  assert_true(memo.get(0) is None)
  assert_eq(memo.slots.length(), 0)
  for k = 0; k < 40; k = k + 1 {
    memo.set(k * 7 + 3, [ValId(k.reinterpret_as_uint())])
  }
  assert_eq(memo.keys.length(), 40)
  assert_true(memo.slots.length() >= 128)
  for k = 0; k < 40; k = k + 1 {
    assert_true(memo.get(k * 7 + 3) == Some([ValId(k.reinterpret_as_uint())]))
  }
  assert_true(memo.get(99999) is None)
  // In-place overwrite must not grow keys array
  memo.set(10, [ValId(777U), ValId(888U)])
  assert_eq(memo.keys.length(), 40)
  assert_true(memo.get(10) == Some([ValId(777U), ValId(888U)]))

  // 3. str_split_set amortized compaction (> 256 parts, heavy duplicates + unique growth + empty sep)
  let vt = new_val_table()
  let dup_buf = StringBuilder()
  for i = 0; i < 600; i = i + 1 {
    if i > 0 {
      dup_buf.write_char(',')
    }
    dup_buf.write_string(if i % 2 == 0 { "a" } else { "b" })
  }
  let dup_set = vt.str_split_set(
    vt.intern_str(dup_buf.to_string()),
    vt.intern_str(","),
  )
  assert_eq(vt.materialize(dup_set), Set([Str("a"), Str("b")]))

  let uniq_buf = StringBuilder()
  for i = 0; i < 320; i = i + 1 {
    if i > 0 {
      uniq_buf.write_char(',')
    }
    uniq_buf.write_string("k")
    uniq_buf.write_string(i.to_string())
  }
  let uniq_set = vt.str_split_set(
    vt.intern_str(uniq_buf.to_string()),
    vt.intern_str(","),
  )
  match vt.materialize(uniq_set) {
    Set(xs) => assert_eq(xs.length(), 320)
    _ => fail("expected Set of 320 unique parts")
  }

  let char_buf = StringBuilder()
  for _i = 0; _i < 200; _i = _i + 1 {
    char_buf.write_string("ab")
  }
  let char_set = vt.str_split_set(
    vt.intern_str(char_buf.to_string()),
    vt.intern_str(""),
  )
  assert_eq(vt.materialize(char_set), Set([Str("a"), Str("b")]))

  // 4. sort_strings_lex lexical ordering
  assert_eq(sort_strings_lex([]), [])
  assert_eq(sort_strings_lex(["only"]), ["only"])
  assert_eq(
    sort_strings_lex(["z", "aa", "", "ab", "a", "aa"]),
    ["", "a", "aa", "aa", "ab", "z"],
  )

  // 5. CustomLatticeRegistry / CustomFnRegistry overwrite & clone deep-copy isolation
  let lreg = CustomLatticeRegistry::new()
  lreg.set("L1", LatticeOps::new(join=(a, _) => a))
  lreg.set("L1", LatticeOps::new(join=(_, b) => b))
  assert_eq(lreg.ops.length(), 1)
  let lreg2 = lreg.clone()
  lreg2.set("L2", LatticeOps::new(join=(a, _) => a))
  assert_false(lreg.contains("L2"))
  assert_true(lreg2.contains("L2"))

  let freg = CustomFnRegistry::new()
  freg.set("f1", 1, false, _ => Int(1L))
  freg.set("f1", 2, true, _ => Int(2L))
  assert_eq(freg.entries.length(), 1)
  assert_eq(freg.get("f1").unwrap().arity, 2)
  assert_true(freg.get("f1").unwrap().is_monotone)
  let freg2 = freg.clone()
  freg2.set("f2", 0, true, _ => Int(0L))
  assert_false(freg.contains("f2"))
  assert_true(freg2.contains("f2"))

  // 6. IndexRegistry linear dedup & track_counts upgrade
  let sch : RelSchema = {
    name: "R",
    id: 0,
    key_cols: [("a", Int), ("b", Int), ("c", Int)],
    lattice: None,
  }
  let ireg = new_index_registry(1)
  let i0 = ireg.register(sch, [2, 0, 2], false, track_counts=false)
  let i1 = ireg.register(sch, [0, 2], false, track_counts=true)
  let i2 = ireg.register(sch, [1], false, track_counts=false)
  assert_eq(i0, 0)
  assert_eq(i1, 0)
  assert_eq(i2, 1)
  assert_true(ireg.per_rel[0][0].track_counts)
  assert_false(ireg.per_rel[0][1].track_counts)

  // 7. Provenance bitmap reuse across multiple LatticeJoin nodes + binary search lookup_local
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|lat A(k: Str; v: SetUnion).
      #|lat B(k: Str; v: SetUnion).
      #|A("x"; set[1]). A("x"; set[2]). A("x"; set[3]).
      #|B("y"; set[10]). B("y"; set[20]).
      #|B("y"; v) :- A("x"; v).
    ),
  )
  ignore(eng.run())
  let dag = eng.explain("B", [Str("y")])
  let dag_str = dag.unwrap().stringify()
  assert_true(dag_str.contains("\"LatticeJoin\""))
  assert_true(dag_str.contains("\"RuleDerivation\""))
}

///|
test "Wave 3 whitebox: ValTable rollback_to and lookup_value across all 6 pools" {
  let vt = new_val_table()
  let base_str = vt.intern_value(Str("base_str"))
  let base_big = vt.intern_value(Int(1_000_000_000_001L))
  let base_flt = vt.intern_value(Float(3.5))
  let base_set = vt.intern_value(Set([Int(1L), Str("base_str")]))
  let base_iv = vt.intern_value(Interval(lo=Some(10L), hi=Some(20L)))
  let base_ext = vt.intern_value(Custom(tag=7, payload=b"\x01\x02"))
  let snap = vt.snapshot()

  // Trigger rehash across all 6 pools (> 48 entries forces 64 -> 128 growth)
  let added_strs : Array[Value] = []
  let added_bigs : Array[Value] = []
  let added_flts : Array[Value] = []
  let added_sets : Array[Value] = []
  let added_ivs : Array[Value] = []
  let added_exts : Array[Value] = []
  for i = 0; i < 60; i = i + 1 {
    let sv = Value::Str("tmp_\{i}")
    let bv = Value::Int(2_000_000_000_000L + i.to_int64())
    let fv = Value::Float(100.25 + i.to_double())
    let setv = Value::Set([Int(i.to_int64()), Int(i.to_int64() + 1000L)])
    let ivv = Value::Interval(lo=Some(i.to_int64()), hi=Some(i.to_int64() + 5L))
    let extv = Value::Custom(tag=100 + i, payload=b"\xAA\xBB")
    ignore(vt.intern_value(sv))
    ignore(vt.intern_value(bv))
    ignore(vt.intern_value(fv))
    ignore(vt.intern_value(setv))
    ignore(vt.intern_value(ivv))
    ignore(vt.intern_value(extv))
    added_strs.push(sv)
    added_bigs.push(bv)
    added_flts.push(fv)
    added_sets.push(setv)
    added_ivs.push(ivv)
    added_exts.push(extv)
  }
  assert_true(vt.lookup_value(added_strs[59]) is Some(_))
  assert_true(vt.lookup_value(added_bigs[59]) is Some(_))
  assert_true(vt.lookup_value(added_flts[59]) is Some(_))
  assert_true(vt.lookup_value(added_sets[59]) is Some(_))
  assert_true(vt.lookup_value(added_ivs[59]) is Some(_))
  assert_true(vt.lookup_value(added_exts[59]) is Some(_))

  // Roll back all 6 pools and confirm exact pre-snapshot survival + post-snapshot absence
  vt.rollback_to(snap)
  assert_eq(vt.arena_cells, snap.arena_cells)
  assert_eq(vt.string_bytes, snap.string_bytes)
  assert_true(vt.lookup_value(Str("base_str")) == Some(base_str))
  assert_true(vt.lookup_value(Int(1_000_000_000_001L)) == Some(base_big))
  assert_true(vt.lookup_value(Float(3.5)) == Some(base_flt))
  assert_true(
    vt.lookup_value(Set([Int(1L), Str("base_str")])) == Some(base_set),
  )
  assert_true(
    vt.lookup_value(Interval(lo=Some(10L), hi=Some(20L))) == Some(base_iv),
  )
  assert_true(
    vt.lookup_value(Custom(tag=7, payload=b"\x01\x02")) == Some(base_ext),
  )
  assert_true(vt.lookup_value(added_strs[0]) is None)
  assert_true(vt.lookup_value(added_bigs[0]) is None)
  assert_true(vt.lookup_value(added_flts[0]) is None)
  assert_true(vt.lookup_value(added_sets[0]) is None)
  assert_true(vt.lookup_value(added_ivs[0]) is None)
  assert_true(vt.lookup_value(added_exts[0]) is None)

  // Re-interning after rollback works cleanly and hits canonical slots
  let re_str = vt.intern_value(added_strs[0])
  assert_true(vt.lookup_value(added_strs[0]) == Some(re_str))
  let re_iv = vt.intern_value(added_ivs[0])
  assert_true(vt.lookup_value(added_ivs[0]) == Some(re_iv))
}

///|
test "ValTable rollback_to 0-element snapshot branch resets all 6 pools and preserves sentinels" {
  let vt = new_val_table()
  let snap0 = vt.snapshot()
  assert_eq(snap0.strings_len, 0)
  assert_eq(snap0.int64s_len, 0)
  assert_eq(snap0.floats_len, 0)
  assert_eq(snap0.sets_len, 1) // slot 0 = val_empty_set
  assert_eq(snap0.set_elems_len, 0)
  assert_eq(snap0.ivs_len, 1) // slot 0 = val_interval_top
  assert_eq(snap0.exts_len, 0)

  // No-op rollback on unmodified 0-element snapshot
  vt.rollback_to(snap0)
  assert_eq(vt.str_slots.length(), 64)
  assert_eq(vt.arena_cells, 4)

  // Grow all 6 pools past initial 64-slot rehash threshold (>= 48 entries -> 128 slots)
  let first_str = Value::Str("zero_0")
  let first_big = Value::Int(5_000_000_000_000L)
  let first_flt = Value::Float(7.25)
  let first_set = Value::Set([Int(10L), Int(20L)])
  let first_iv = Value::Interval(lo=Some(1L), hi=Some(9L))
  let first_ext = Value::Custom(tag=1, payload=b"\x01")
  for i = 0; i < 60; i = i + 1 {
    ignore(vt.intern_value(Str("zero_\{i}")))
    ignore(vt.intern_value(Int(5_000_000_000_000L + i.to_int64())))
    ignore(vt.intern_value(Float(7.25 + i.to_double())))
    ignore(vt.intern_value(Set([Int(10L + i.to_int64()), Int(20L)])))
    ignore(
      vt.intern_value(
        Interval(lo=Some(1L + i.to_int64()), hi=Some(9L + i.to_int64())),
      ),
    )
    ignore(vt.intern_value(Custom(tag=1 + i, payload=b"\x01")))
  }
  assert_true(vt.str_slots.length() >= 128)
  assert_true(vt.i64_slots.length() >= 128)
  assert_true(vt.f64_slots.length() >= 128)
  assert_true(vt.set_slots.length() >= 128)
  assert_true(vt.iv_slots.length() >= 128)
  assert_true(vt.ext_slots.length() >= 128)

  // Roll back all 6 pools to the empty snapshot (0 user entries)
  vt.rollback_to(snap0)
  assert_eq(vt.strings.length(), 0)
  assert_eq(vt.str_slots.length(), 64)
  assert_eq(vt.str_mask, 63)
  assert_eq(vt.int64s.length(), 0)
  assert_eq(vt.i64_slots.length(), 64)
  assert_eq(vt.i64_mask, 63)
  assert_eq(vt.floats.length(), 0)
  assert_eq(vt.float_bits.length(), 0)
  assert_eq(vt.f64_slots.length(), 64)
  assert_eq(vt.f64_mask, 63)
  assert_eq(vt.set_offsets.length(), 2)
  assert_eq(vt.set_elems.length(), 0)
  assert_eq(vt.set_depths.length(), 1)
  assert_eq(vt.set_tree_nodes.length(), 1)
  assert_eq(vt.set_slots.length(), 64)
  assert_eq(vt.set_mask, 63)
  assert_eq(vt.iv_flags.length(), 1)
  assert_eq(vt.iv_lo.length(), 1)
  assert_eq(vt.iv_hi.length(), 1)
  assert_eq(vt.iv_slots.length(), 64)
  assert_eq(vt.iv_mask, 63)
  assert_eq(vt.exts.length(), 0)
  assert_eq(vt.ext_slots.length(), 64)
  assert_eq(vt.ext_mask, 63)
  assert_eq(vt.arena_cells, 4)
  assert_eq(vt.string_bytes, 0)

  // Pre-populated sentinels must remain intact; rolled-back values must be absent
  assert_true(vt.lookup_value(Set([])) == Some(val_empty_set))
  assert_true(vt.lookup_value(Interval(lo=None, hi=None)) == Some(val_interval_top))
  assert_true(vt.lookup_value(first_str) is None)
  assert_true(vt.lookup_value(first_big) is None)
  assert_true(vt.lookup_value(first_flt) is None)
  assert_true(vt.lookup_value(first_set) is None)
  assert_true(vt.lookup_value(first_iv) is None)
  assert_true(vt.lookup_value(first_ext) is None)

  // Re-interning into empty pools allocates canonical slot 0 (or 1 for Set/Interval)
  let r_str = vt.intern_value(first_str)
  let r_big = vt.intern_value(first_big)
  let r_flt = vt.intern_value(first_flt)
  let r_set = vt.intern_value(first_set)
  let r_iv = vt.intern_value(first_iv)
  let r_ext = vt.intern_value(first_ext)
  assert_eq(r_str.payload(), 0)
  assert_eq(r_big.payload(), 0)
  assert_eq(r_flt.payload(), 0)
  assert_eq(r_set.payload(), 1)
  assert_eq(r_iv.payload(), 1)
  assert_eq(r_ext.payload(), 0)
  assert_true(vt.lookup_value(first_str) == Some(r_str))
  assert_true(vt.lookup_value(first_big) == Some(r_big))
  assert_true(vt.lookup_value(first_flt) == Some(r_flt))
  assert_true(vt.lookup_value(first_set) == Some(r_set))
  assert_true(vt.lookup_value(first_iv) == Some(r_iv))
  assert_true(vt.lookup_value(first_ext) == Some(r_ext))
}
