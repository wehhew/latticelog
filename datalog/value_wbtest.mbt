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
    assert_eq(vt.intern_int(x), id)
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
  assert_eq(s1, s2)
  assert_eq(vt.as_str(s1), Some("hello"))

  // Float canonicalization & NaN/Inf rejection
  let f0 = vt.intern_float(-0.0)
  let f1 = vt.intern_float(0.0)
  assert_eq(f0, f1)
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
  assert_eq(set1, set2)
  assert_eq(vt.set_len(set1), 2)
  assert_true(vt.set_contains(set1, a))
  assert_false(vt.set_contains(set1, c))
  let set3 = vt.intern_set([b, c])
  let u = vt.set_union(set1, set3)
  assert_eq(vt.set_len(u), 3)
  assert_eq(vt.set_union(u, set1), u) // subsumption fast-path
  assert_eq(vt.set_intersect(set1, set3), vt.intern_set([b]))
  assert_eq(vt.set_diff(u, set3), vt.intern_set([a]))

  // Interval normalization (lo > hi -> VAL_INTERVAL_EMPTY) & Cousot widen
  let emp = vt.intern_interval(Some(10L), Some(5L))
  assert_eq(emp, val_interval_empty)
  let iv1 = vt.intern_interval(Some(8L), Some(10L))
  let iv2 = vt.intern_interval(Some(7L), Some(10L))
  let w = vt.interval_widen(iv1, iv2)
  assert_eq(vt.materialize(w), Interval(lo=None, hi=Some(10L)))
  assert_eq(vt.interval_join(emp, iv1), iv1)

  // Custom hash-consing
  let c1 = vt.intern_custom(1, b"abc")
  let c2 = vt.intern_custom(1, b"abc")
  let c3 = vt.intern_custom(2, b"abc")
  assert_eq(c1, c2)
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
  assert_true(vt.semantic_compare(aa, z) < 0)
  assert_true(vt.semantic_compare(z, aa) > 0)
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
  env.custom_fns["is_valid"] = (1, false)
  let ast = parse_program(
    "rel Input(x: Str). rel Good(x: Str). Good(x) :- Input(x), is_valid(x).",
  )
  let checked = check_program(ast, [], env)
  assert_eq(checked.rules.length(), 1)
  assert_true(checked.rules[0].body[0] is PosAtom(_))
  assert_true(checked.rules[0].body[1] is Filter(Call("is_valid", _, _)))

  // Unverified custom function on active lattice var still triggers E006
  let err_e006 = try {
    let ast2 = parse_program(
      "lat Dist(a: Str; c: Min<Int>). Dist(a; is_valid(d)) :- Dist(a; d).",
    )
    ignore(check_program(ast2, [], env))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_e006, Some(NonMonotoneLatticeRead))

  // UTF-16 surrogate pair escape decodes to exact Unicode scalar U+1F600
  let toks = tokenize("\"\\uD83D\\uDE00\"")
  assert_eq(toks[0].kind, StrLit("😀"))
}
