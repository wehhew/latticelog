///|
/// Whitebox Stage 10 (`v0.2.0` Issue #23) verification suite:
/// - Built-in registry completeness (51 built-ins) & `expr_can_skip` parity
/// - Micro-Decision 1: `str_split_set(s, "")` Unicode scalar units + lone surrogates
/// - Micro-Decision 2: `ShredExpr::Coalesce` 3-way `Found | BranchMiss | SkipRule`
/// - Micro-Decision 3: `parse_int` strict pure-ASCII `^[+-]?[0-9]+$` + Kleene 3VL E006
/// - All 7 P0 fixes: UTF-16 `unsafe_view` Int64 clamping, lone-surrogate-safe JSON
///   string escaping, live `cap_units` `to_str(set)` DAG OOM guard, `MAX_SET_DEPTH = 64`
///   with `set_depths` rollback & `fork()` clone, zero-alloc identity/cache-hit case
///   folding, `AggProofSummary` for `count_distinct`/`collect_set`, Tier-0 scheduling
/// - 20-round zero-leak soak + 100U VbC randomized differential vs `RefOracle`

///|
fn assert_engine_eq_oracle_s10(
  src : String,
  rels : Array[String],
  cfg? : EngineConfig,
) -> Unit raise DatalogError {
  let eng = match cfg {
    Some(c) => Engine::new(config=c)
    None => Engine::new()
  }
  let ora = new_ref_oracle()
  eng.load_program(src)
  ora.load_program(src)
  ignore(eng.run())
  ignore(ora.run())
  if !ora.verify_fixpoint_closure() {
    abort("RefOracle fixpoint closure failed for Stage 10 program")
  }
  for r in rels {
    let erows = eng.query(r)
    let orows = ora.query(r)
    if erows != orows {
      abort(
        "Engine vs RefOracle mismatch on `\{r}`:\nEngine: \{oracle_format_rows(r, erows)}\nOracle: \{oracle_format_rows(r, orows)}",
      )
    }
  }
}

///|
fn make_deep_set_val(depth : Int32) -> Value {
  let mut cur : Value = Set([])
  for _i = 1; _i < depth; _i = _i + 1 {
    cur = Set([cur])
  }
  cur
}

///|
fn make_deep_coalesce(depth : Int32, leaf : ShredExpr) -> ShredExpr {
  let mut cur = leaf
  for _i = 0; _i < depth; _i = _i + 1 {
    cur = Coalesce([cur])
  }
  cur
}

///|
test "stage10 wb: 51 builtins registry completeness & no duplicates" {
  let names = all_builtin_fn_names()
  assert_eq(names.length(), 51)
  let seen : Map[String, Bool] = Map([])
  for nm in names {
    assert_true(!seen.contains(nm))
    seen[nm] = true
    assert_true(lookup_builtin_arity(nm) is Some(_))
  }
  // Verify exact arities of the 11 new Stage 10 builtins
  assert_eq(lookup_builtin_arity("is_subset"), Some(2))
  assert_eq(lookup_builtin_arity("str_ends_with"), Some(2))
  assert_eq(lookup_builtin_arity("str_lower"), Some(1))
  assert_eq(lookup_builtin_arity("str_upper"), Some(1))
  assert_eq(lookup_builtin_arity("str_trim"), Some(1))
  assert_eq(lookup_builtin_arity("str_index_of"), Some(2))
  assert_eq(lookup_builtin_arity("str_last_index_of"), Some(2))
  assert_eq(lookup_builtin_arity("str_slice"), Some(3))
  assert_eq(lookup_builtin_arity("str_split_set"), Some(2))
  assert_eq(lookup_builtin_arity("to_str"), Some(1))
  assert_eq(lookup_builtin_arity("parse_int"), Some(1))
}

///|
test "stage10 wb: P0-1 str_slice Int64 clamping before to_int and raw UTF-16 unsafe_view" {
  let vt = new_val_table()
  let emoji = "a😀b" // UTF-16 code units: ['a', 0xD83D, 0xDE00, 'b'], length 4
  let eid = vt.intern_str(emoji)
  let bytes_before = vt.string_bytes

  // Identity fast path: full span returns identical ValId with zero allocation
  let id_same = vt.str_slice_utf16(eid, -999999999999L, 999999999999L)
  assert_eq(id_same.0, eid.0)
  assert_eq(vt.string_bytes, bytes_before)

  // Int64 values that would wrap to 0 or 2 if `.to_int()` were called before clamping!
  let wrap_start : Int64 = 1L << 32 // 4294967296L -> to_int() == 0!
  let wrap_end : Int64 = (1L << 32) + 2L // 4294967298L -> to_int() == 2!
  let s_hi = vt.str_slice_utf16(eid, wrap_start, wrap_end)
  assert_eq(vt.as_str(s_hi), Some(""))
  let s_min_max = vt.str_slice_utf16(eid, @int64.MIN_VALUE, @int64.MAX_VALUE)
  assert_eq(s_min_max.0, eid.0)
  let s_rev = vt.str_slice_utf16(eid, 3L, 1L)
  assert_eq(vt.as_str(s_rev), Some(""))

  // Surrogate splitting: MUST slice raw UTF-16 code units via `unsafe_view` (NEVER `clamped_view`)
  let high_only = vt.str_slice_utf16(eid, 1L, 2L)
  let low_only = vt.str_slice_utf16(eid, 2L, 3L)
  let hs = vt.as_str(high_only).unwrap()
  let ls = vt.as_str(low_only).unwrap()
  assert_eq(hs.length(), 1)
  assert_eq(hs.unsafe_get(0), 0xD83DU.to_uint16())
  assert_eq(ls.length(), 1)
  assert_eq(ls.unsafe_get(0), 0xDE00U.to_uint16())

  // Parity with RefOracle on the exact same emoji + Int64 boundary inputs
  let src =
    #|rel S(k: Str, s: Str, a: Int, b: Int).
    #|rel Out(k: Str, r: Str, ln: Int).
    #|S("full", "a😀b", -9223372036854775808, 9223372036854775807).
    #|S("wrap", "a😀b", 4294967296, 4294967298).
    #|S("hi", "a😀b", 1, 2).
    #|S("lo", "a😀b", 2, 3).
    #|S("rev", "a😀b", 3, 1).
    #|S("empty", "", 0, 10).
    #|Out(k, sl, str_len(sl)) :- S(k, s, a, b), let sl = str_slice(s, a, b).
  assert_engine_eq_oracle_s10(src, ["Out"])
}

///|
test "stage10 wb: P0-2 lone-surrogate-safe JSON string escaping in to_str, Show, and RefOracle" {
  let vt = new_val_table()
  let emoji = "a😀b"
  let lone_hi = emoji.unsafe_view(start=1, end=2).to_owned() // \uD83D
  let lone_lo = emoji.unsafe_view(start=2, end=3).to_owned() // \uDE00
  // Patterns that crash stdlib `Json::string(s).stringify()` via `exact_view`:
  let s1 = "\"" + lone_lo
  let s2 = lone_hi + "\""
  let s3 = lone_hi + "\n\t\r\b\u{000C}\u{0001}\u{001F}\\" + lone_lo

  for raw in [s1, s2, s3] {
    let vid = vt.intern_str(raw)
    // Top-level to_str(Str) returns identity ValId unquoted
    assert_eq(vt.val_to_str(vid).0, vid.0)
    // Inside a Set, strings are JSON-escaped via raw UTF-16 escaper without panic!
    let sid = vt.intern_sorted_set([vid])
    let set_str_id = vt.val_to_str(sid)
    let eng_str = vt.as_str(set_str_id).unwrap()
    let show_str = Value::Set([Str(raw)]).to_string()
    let ora_str = oracle_format_val(Set([Str(raw)]))
    assert_eq(eng_str, show_str)
    assert_eq(eng_str, ora_str)
  }

  // Control character escapes match RFC 8259 lowercase hex exactly
  let ctrl_id = vt.intern_str("\u{0000}\b\u{000C}\n\r\t\u{001F}\"\\")
  let ctrl_set = vt.val_to_str(vt.intern_sorted_set([ctrl_id]))
  assert_eq(
    vt.as_str(ctrl_set),
    Some("set[\"\\u0000\\b\\f\\n\\r\\t\\u001f\\\"\\\\\"]"),
  )

  // End-to-end Engine == RefOracle with sliced lone surrogates inside `to_str(collect_set(...))`
  let src =
    #|rel Raw(id: Int, s: Str).
    #|rel Parts(id: Int, s: Str).
    #|rel Out(s: Str).
    #|Raw(1, "a😀b").
    #|Parts(1, str_concat("\"", str_slice(s, 2, 3))) :- Raw(1, s).
    #|Parts(2, str_concat(str_slice(s, 1, 2), "\"")) :- Raw(1, s).
    #|Out(to_str(cs)) :- let cs = agg collect_set(p) over Parts(_, p).
  assert_engine_eq_oracle_s10(src, ["Out"])
}

///|
test "stage10 wb: P0-3 to_str(set) exponential DAG OOM guard & cache-hit consistency" {
  // Build a 28-level Set DAG: S0 = set["a"], S_{i+1} = set[S_i, set[S_i, i]]
  // Depth = 29 <= 64, only ~57 sets in ValTable, but formatting expands > 2^28 chars!
  let eng = Engine::new(
    config=EngineConfig::new(max_string_bytes=2048, max_arena_cells=200_000),
  )
  eng.load_program(
    (
      #|rel Step(i: Int).
      #|rel Dag(i: Int, s: Set).
      #|rel Boom(out: Str).
      #|Step(1). Step(2). Step(3). Step(4). Step(5).
      #|Step(6). Step(7). Step(8). Step(9). Step(10).
      #|Step(11). Step(12). Step(13). Step(14). Step(15).
      #|Step(16). Step(17). Step(18). Step(19). Step(20).
      #|Step(21). Step(22). Step(23). Step(24). Step(25).
      #|Step(26). Step(27). Step(28).
      #|Dag(0, set["a"]).
      #|Dag(i, set[prev, set[prev, i]]) :- Step(i), let p = i - 1, Dag(p, prev).
      #|Boom(to_str(s)) :- Dag(28, s).
    ),
  )
  let err_k = try {
    ignore(eng.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(err_k, Some(ResourceLimitExceeded))
  assert_true(eng.is_aborted())
  // Recovery works cleanly after aborted budget hit
  eng.clear_derived()
  assert_true(!eng.is_aborted())

  // Cache-hit consistency: already-interned `"set[1, 2]"` succeeds even with 0 remaining bytes!
  let vt = new_val_table(max_string_bytes=18) // exact size of "set[1, 2]" (9 units * 2 = 18 bytes)
  let cached = vt.intern_str("set[1, 2]")
  assert_eq(vt.string_bytes, 18)
  let set12 = vt.intern_set([pack_inline_int(1L), pack_inline_int(2L)])
  assert_eq(vt.val_to_str(set12).0, cached.0)
  // Brand-new set string exceeds max_string_bytes=18 cleanly
  let set13 = vt.intern_set([pack_inline_int(1L), pack_inline_int(3L)])
  let miss_err = try {
    ignore(vt.val_to_str(set13))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(miss_err, Some(ResourceLimitExceeded))
}

///|
test "stage10 wb: P0-4 MAX_SET_DEPTH=64 across all entry points, rollback_to, and fork" {
  let vt = new_val_table()
  let d64 = make_deep_set_val(64)
  let d65 = make_deep_set_val(65)

  // Depth 64 succeeds in intern_value & lookup_value
  let id64 = vt.intern_value(d64)
  assert_eq(vt.set_depths[id64.payload()], 64)
  assert_true(vt.lookup_value(d64) == Some(id64))
  assert_eq(vt.materialize(id64), d64)

  // Depth 65 fails cleanly in intern_value, lookup_value, and intern_sorted_set
  let e_in = try {
    ignore(vt.intern_value(d65))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_in, Some(ResourceLimitExceeded))

  let e_lk = try {
    ignore(vt.lookup_value(d65))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_lk, Some(ResourceLimitExceeded))

  // lookup_value MUST still reject depth-65 sibling even when an earlier sibling is absent!
  let e_lk_sib = try {
    ignore(vt.lookup_value(Set([Str("absent_str"), d64]))) // outer Set makes depth 65
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_lk_sib, Some(ResourceLimitExceeded))

  // Wrapping id64 inside another set triggers depth 65 in intern_sorted_set
  let e_wrap = try {
    ignore(vt.intern_sorted_set([id64]))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_wrap, Some(ResourceLimitExceeded))

  // Snapshot / rollback_to preserves exact `set_depths.length() == set_offsets.length() - 1`
  let snap = vt.snapshot()
  ignore(vt.intern_set([pack_inline_int(7L), pack_inline_int(8L)]))
  ignore(vt.intern_set([pack_inline_int(9L)]))
  assert_eq(vt.set_depths.length(), vt.set_offsets.length() - 1)
  vt.rollback_to(snap)
  assert_eq(vt.set_depths.length(), vt.set_offsets.length() - 1)
  assert_eq(vt.set_depths.length(), snap.sets_len)

  // Engine::fork() deep-clones `set_depths` independently; `agg collect_set` enforces depth 64
  let eng = Engine::new()
  eng.load_program(
    (
      #|rel Seed(k: Str, s: Set).
      #|rel Collected(k: Str, out: Set).
      #|Collected(k, cs) :- Seed(k, _), let cs = agg collect_set(s) over Seed(k, s).
    ),
  )
  ignore(eng.add_fact("Seed", [Str("ok"), make_deep_set_val(63)]))
  let child = eng.fork()
  ignore(child.add_fact("Seed", [Str("too_deep"), make_deep_set_val(64)]))
  // Parent runs fine (63 -> collect_set -> 64)
  ignore(eng.run())
  assert_eq(eng.query("Collected"), [[Str("ok"), make_deep_set_val(64)]])
  // Child fails cleanly (64 -> collect_set -> 65 > MAX_SET_DEPTH)
  let child_err = try {
    ignore(child.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(child_err, Some(ResourceLimitExceeded))
  // Parent's set_depths remain completely untouched
  assert_eq(eng.vt.set_depths.length(), eng.vt.set_offsets.length() - 1)
}

///|
test "stage10 wb: P0-5 str_lower/str_upper/str_trim pure ASCII, identity, cache-hit & budget" {
  let vt = new_val_table(max_string_bytes=512)
  let low = vt.intern_str("abc_ÄÉßİΩ_123")
  let b0 = vt.string_bytes
  let c0 = vt.arena_cells

  // Identity fast path: already lowercase -> identical ValId, 0 bytes / 0 cells charged
  assert_eq(vt.str_ascii_case(low, false).0, low.0)
  assert_eq(vt.string_bytes, b0)
  assert_eq(vt.arena_cells, c0)

  // Uppercase only touches ASCII 'a'..'z', leaves non-ASCII intact
  let up = vt.str_ascii_case(low, true)
  assert_eq(vt.as_str(up), Some("ABC_ÄÉßİΩ_123"))

  // Cache-hit fast path: lowercasing `up` finds `low` with 0 extra allocation even when budget tight
  let b1 = vt.string_bytes
  let c1 = vt.arena_cells
  assert_eq(vt.str_ascii_case(up, false).0, low.0)
  assert_eq(vt.string_bytes, b1)
  assert_eq(vt.arena_cells, c1)

  // Budget enforcement BEFORE allocating on cache miss
  let tight = new_val_table(max_string_bytes=12) // holds "ABCDEF" (12 bytes), no room for "abcdef"
  let src_up = tight.intern_str("ABCDEF")
  let e_ovf = try {
    ignore(tight.str_ascii_case(src_up, false))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_ovf, Some(ResourceLimitExceeded))

  // Lone surrogates preserved across str_lower / str_upper / str_trim
  let emoji = "a😀b"
  let hi = emoji.unsafe_view(start=1, end=2).to_owned()
  let lo = emoji.unsafe_view(start=2, end=3).to_owned()
  let mixed = vt.intern_str(" \t" + hi + "AbC" + lo + "\r\n")
  let trimmed = vt.str_trim_ascii(mixed)
  assert_eq(vt.as_str(trimmed), Some(hi + "AbC" + lo))
  assert_eq(vt.str_trim_ascii(trimmed).0, trimmed.0) // identity fast path
  let lowered = vt.str_ascii_case(trimmed, false)
  assert_eq(vt.as_str(lowered), Some(hi + "abc" + lo))

  // Non-ASCII whitespace (NBSP \u00A0, vertical tab \u000B, form feed \u000C, ideographic \u3000) NOT trimmed
  let non_ascii_ws = "\u{000B}\u{000C}\u{00A0}\u{3000}hi\u{00A0}"
  let nws_id = vt.intern_str(non_ascii_ws)
  assert_eq(vt.str_trim_ascii(nws_id).0, nws_id.0)

  // Exact ASCII case boundaries: '@'(0x40), 'A', 'Z', '['(0x5B), '`'(0x60), 'a', 'z', '{'(0x7B)
  let bounds_id = vt.intern_str("@AZ[`az{")
  assert_eq(vt.as_str(vt.str_ascii_case(bounds_id, false)), Some("@az[`az{"))
  assert_eq(vt.as_str(vt.str_ascii_case(bounds_id, true)), Some("@AZ[`AZ{"))
}

///|
test "stage10 wb: Decision 1 str_split_set empty sep, surrogate pairs, lone surrogates & dedup" {
  let vt = new_val_table()
  let empty = vt.intern_str("")
  let comma = vt.intern_str(",")
  let single = vt.intern_str("solo")
  let emoji = vt.intern_str("a😀b😀")

  // sep == ""
  assert_eq(vt.str_split_set(empty, empty).0, val_empty_set.0)
  assert_eq(vt.materialize(vt.str_split_set(vt.intern_str("😀"), empty)), Set([Str("😀")]))
  assert_eq(
    vt.materialize(vt.str_split_set(emoji, empty)),
    Set([Str("a"), Str("b"), Str("😀")]),
  )

  // Lone surrogates with sep == "" stay 1 UTF-16 code unit each!
  let hi = "a😀b".unsafe_view(start=1, end=2).to_owned()
  let lo = "a😀b".unsafe_view(start=2, end=3).to_owned()
  let lone_str = vt.intern_str(hi + "x" + lo)
  let split_lone = vt.materialize(vt.str_split_set(lone_str, empty))
  assert_eq(split_lone, Set([Str("x"), Str(hi), Str(lo)]))

  // sep != ""
  assert_eq(vt.materialize(vt.str_split_set(empty, comma)), Set([Str("")]))
  let b_before = vt.string_bytes
  let s_solo = vt.str_split_set(single, comma)
  assert_eq(vt.string_bytes, b_before) // single-element fast path allocates 0 string bytes
  assert_eq(vt.materialize(s_solo), Set([Str("solo")]))
  assert_eq(vt.materialize(vt.str_split_set(comma, comma)), Set([Str("")]))
  assert_eq(
    vt.materialize(vt.str_split_set(vt.intern_str("a,b,"), comma)),
    Set([Str(""), Str("a"), Str("b")]),
  )
  assert_eq(
    vt.materialize(vt.str_split_set(vt.intern_str("aaa"), vt.intern_str("aa"))),
    Set([Str(""), Str("a")]),
  )

  // Engine == RefOracle across all cases (including lone surrogates & splitting inside surrogate pairs)
  let src =
    #|rel In(k: Str, s: Str, sep: Str).
    #|rel Out(k: Str, parts: Set, idx: Int, lidx: Int, ew: Bool).
    #|In("ee", "", "").
    #|In("ec", "", ",").
    #|In("cc", ",", ",").
    #|In("trail", "a,b,a,", ",").
    #|In("overlap", "aaa", "aa").
    #|In("emoji", "a😀b😀", "").
    #|In("nomatch", "hello", "::").
    #|Out(k, str_split_set(s, sep), str_index_of(s, sep), str_last_index_of(s, sep), str_ends_with(s, sep)) :- In(k, s, sep).
  assert_engine_eq_oracle_s10(src, ["Out"])

  let eng_surr = Engine::new()
  let ora_surr = new_ref_oracle()
  let surr_prog =
    #|rel In(k: Str, s: Str, sep: Str).
    #|rel Out(k: Str, parts: Set, idx: Int, lidx: Int, ew: Bool).
    #|Out(k, str_split_set(s, sep), str_index_of(s, sep), str_last_index_of(s, sep), str_ends_with(s, sep)) :- In(k, s, sep).
  eng_surr.load_program(surr_prog)
  ora_surr.load_program(surr_prog)
  let surr_rows : Array[Array[Value]] = [
    [Str("pair_hi"), Str("a😀b😀"), Str(hi)],
    [Str("pair_lo"), Str("a😀b😀"), Str(lo)],
    [Str("end_lo"), Str("😀"), Str(lo)],
    [Str("hi_hi_lo"), Str(hi + hi + lo), Str("")],
    [Str("lo_hi"), Str(lo + hi), Str("")],
  ]
  for row in surr_rows {
    ignore(eng_surr.add_fact("In", row))
    ignore(ora_surr.add_fact("In", row))
  }
  ignore(eng_surr.run())
  ignore(ora_surr.run())
  assert_eq(eng_surr.query("Out"), ora_surr.query("Out"))
}

///|
test "stage10 wb: Decision 2 ShredExpr::Coalesce iterative validation & Found/BranchMiss/SkipRule" {
  let eng = Engine::new()
  eng.load_program(
    (
      #|rel R(k: Str, v: Any).
      #|rel N(n: Int).
    ),
  )

  // 1. Static validation: empty Coalesce([]) -> DecodeError
  let e_empty = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([
          ShredRule::new(rel="N", cols=[Coalesce([])]),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_empty, Some(DecodeError))

  // 2. Depth 64 allowed vs depth 65 rejected (DecodeError)
  let ok_64 = ShredSpec::new([
    ShredRule::new(rel="N", cols=[make_deep_coalesce(64, Const(Int(7L)))]),
  ])
  assert_eq(eng.load_json_str_shred("{}", ok_64), 1)
  let bad_65 = ShredSpec::new([
    ShredRule::new(rel="N", cols=[make_deep_coalesce(65, Const(Int(7L)))]),
  ])
  let e_65 = try {
    ignore(eng.load_json_str_shred("{}", bad_65))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_65, Some(DecodeError))

  // 3. DAG-shared exponential Coalesce (depth 13, 2^14 - 1 = 16383 > 4096 nodes) -> DecodeError
  let mut dag_e : ShredExpr = Const(Int(1L))
  for _i = 0; _i < 13; _i = _i + 1 {
    dag_e = Coalesce([dag_e, dag_e])
  }
  let e_nodes = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([ShredRule::new(rel="N", cols=[dag_e])]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_nodes, Some(DecodeError))

  // 4. Nested unbound Ctx and nested invalid Const (NaN / depth-65 Set) rejected upfront
  let e_ctx = try {
    ignore(
      eng.load_json_str_shred(
        "{\"a\":1}",
        ShredSpec::new([
          ShredRule::new(rel="N", cols=[Coalesce([Field("a"), Ctx("nope")])]),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_ctx, Some(DecodeError))

  let e_nan = try {
    ignore(
      eng.load_json_str_shred(
        "{\"a\":1}",
        ShredSpec::new([
          ShredRule::new(rel="R", cols=[
            Const(Str("x")),
            Coalesce([Field("a"), Const(Float(0.0 / 0.0))]),
          ]),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_nan, Some(FloatNonFinite))

  // Nested non-finite floats inside Const(Set(...)) MUST also be rejected statically before touching JSON
  for bad_const_set in [
    Value::Set([Float(0.0 / 0.0)]),
    Set([Set([Float(1.0 / 0.0)])]),
  ] {
    let e_nested_nan = try {
      ignore(
        eng.load_json_str_shred(
          "{\"a\":1}",
          ShredSpec::new([
            ShredRule::new(rel="R", cols=[
              Const(Str("x")),
              Coalesce([Field("a"), Const(bad_const_set)]),
            ]),
          ]),
        ),
      )
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(e_nested_nan, Some(FloatNonFinite))
  }

  let e_d65 = try {
    ignore(
      eng.load_json_str_shred(
        "{\"a\":1}",
        ShredSpec::new([
          ShredRule::new(rel="R", cols=[
            Const(Str("x")),
            Coalesce([Field("a"), Const(make_deep_set_val(65))]),
          ]),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_d65, Some(ResourceLimitExceeded))

  // 5. Decision 2 Option A: cur == Null with Field/Path -> SkipRule (NEVER fabricates Const!)
  let eng2 = Engine::new()
  eng2.load_program("rel Out(k: Str, v: Str). rel Num(n: Int). rel Single(s: Str).")
  // 5a. Field-only rule: cur == Null MUST return SkipRule (distinct input from {} so dedup cannot mask fabrication!)
  let spec_field_only_opt = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Single",
      cols=[Coalesce([Field("k"), Const(Str("FABRICATED_FIELD"))])],
      optional=true,
    ),
  ])
  assert_eq(
    eng2.load_json_str_shred("[null, {\"k\":\"ok\"}]", spec_field_only_opt),
    1,
  )
  ignore(eng2.run())
  assert_eq(eng2.query("Single"), [[Str("ok")]])
  // Real empty object {} DOES fall back via BranchMiss:
  assert_eq(eng2.load_json_str_shred("[{}]", spec_field_only_opt), 1)
  ignore(eng2.run())
  assert_eq(
    eng2.query("Single"),
    [[Str("FABRICATED_FIELD")], [Str("ok")]],
  )
  // 5b. Path-only rule: cur == Null MUST return SkipRule (not masked by Field or dedup!)
  let eng2b = Engine::new()
  eng2b.load_program("rel Single(s: Str).")
  let spec_path_only_opt = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Single",
      cols=[Coalesce([Path(["license", "id"]), Const(Str("NONE"))])],
      optional=true,
    ),
  ])
  assert_eq(
    eng2b.load_json_str_shred(
      "[null, {\"license\":{\"id\":\"MIT\"}}]",
      spec_path_only_opt,
    ),
    1,
  )
  ignore(eng2b.run())
  assert_eq(eng2b.query("Single"), [[Str("MIT")]])
  // Mid-Path null on a real object {"license":null} DOES fall back via BranchMiss:
  assert_eq(
    eng2b.load_json_str_shred("[{\"license\":null}]", spec_path_only_opt),
    1,
  )
  ignore(eng2b.run())
  assert_eq(eng2b.query("Single"), [[Str("MIT")], [Str("NONE")]])

  // 5c. Combined Field + Path rule
  let spec_field_opt = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Out",
      cols=[
        Coalesce([Field("k"), Const(Str("FABRICATED"))]),
        Coalesce([Path(["license", "id"]), Const(Str("NONE"))]),
      ],
      optional=true,
    ),
  ])
  assert_eq(
    eng2.load_json_str_shred(
      "[null, {\"k\":\"ok\",\"license\":null}, {\"k\":\"mit\",\"license\":{\"id\":\"MIT\"}}]",
      spec_field_opt,
    ),
    2,
  )
  ignore(eng2.run())
  assert_eq(
    eng2.query("Out"),
    [[Str("mit"), Str("MIT")], [Str("ok"), Str("NONE")]],
  )

  // cur == Null with optional=false -> InvalidJson (both Field and Path)
  let spec_field_req = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Out",
      cols=[
        Coalesce([Field("k"), Const(Str("DEF"))]),
        Const(Str("x")),
      ],
      optional=false,
    ),
  ])
  let e_null_req = try {
    ignore(eng2.load_json_str_shred("[null]", spec_field_req))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_null_req, Some(InvalidJson))
  let spec_path_req = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Single",
      cols=[Coalesce([Path(["license", "id"]), Const(Str("DEF"))])],
      optional=false,
    ),
  ])
  let e_null_path_req = try {
    ignore(eng2.load_json_str_shred("[null]", spec_path_req))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_null_path_req, Some(InvalidJson))

  // cur == Null with Coalesce([SelfVal, Const(0)]) falls back normally!
  let spec_self = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Num",
      cols=[Coalesce([SelfVal, Const(Int(0L))])],
    ),
  ])
  assert_eq(eng2.load_json_str_shred("[null, 42]", spec_self), 2)
  ignore(eng2.run())
  assert_eq(eng2.query("Num"), [[Int(0L)], [Int(42L)]])

  // Mid-Path non-null wrong type ({"license": 123}) MUST raise InvalidJson even with optional=true!
  let e_mid_bad = try {
    ignore(
      eng2.load_json_str_shred(
        "[{\"k\":\"bad\",\"license\":123}]",
        spec_field_opt,
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_mid_bad, Some(InvalidJson))

  // TypeMismatch and JsonPrecisionError are NEVER swallowed by Coalesce!
  let spec_num_fb = ShredSpec::new([
    ShredRule::new(
      rel="Num",
      cols=[Coalesce([Field("n"), Const(Int(0L))])],
      optional=true,
    ),
  ])
  let e_prec = try {
    ignore(
      eng2.load_json_str_shred("{\"n\":99999999999999999999}", spec_num_fb),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_prec, Some(JsonPrecisionError))

  let spec_const_tm = ShredSpec::new([
    ShredRule::new(
      rel="Num",
      cols=[Coalesce([Field("missing"), Const(Str("wrong_type"))])],
      optional=true,
    ),
  ])
  let e_tm = try {
    ignore(eng2.load_json_str_shred("{}", spec_const_tm))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_tm, Some(TypeMismatch))
}

///|
test "stage10 wb: Decision 3 parse_int boundaries, Kleene 3VL, E006 skip-hazard & Any TypeMismatch" {
  // Exact boundary + invalid inputs vs RefOracle
  let src =
    #|rel S(k: Str, raw: Str).
    #|rel Parsed(k: Str, v: Int).
    #|rel Rescued(k: Str).
    #|S("zero", "0").
    #|S("neg0", "-0").
    #|S("pos0", "+0").
    #|S("leadz", "0000000000000000000000042").
    #|S("max", "9223372036854775807").
    #|S("pmax", "+9223372036854775807").
    #|S("min", "-9223372036854775808").
    #|S("ovf_pos", "9223372036854775808").
    #|S("ovf_neg", "-9223372036854775809").
    #|S("ovf_20", "99999999999999999999").
    #|S("empty", "").
    #|S("plus", "+").
    #|S("minus", "-").
    #|S("ws_l", " 42").
    #|S("ws_r", "42 ").
    #|S("ws_t", "\t1").
    #|S("hex", "0x10").
    #|S("us", "1_000").
    #|S("flt", "3.14").
    #|S("exp", "1e2").
    #|Parsed(k, parse_int(raw)) :- S(k, raw).
    #|Rescued(k) :- S(k, raw), (parse_int(raw) > 0 || k == "ws_l").
  assert_engine_eq_oracle_s10(src, ["Parsed", "Rescued"])

  // E006 Kleene skip-hazard: parse_int combined with BoolOr && or BoolAnd || in same SCC MUST fail E006!
  let bad_and =
    #|rel Tag(k: Str, s: Str).
    #|lat B(k: Str; f: BoolOr).
    #|Tag("a", "bad").
    #|B("a"; false).
    #|B(k; (parse_int(s) > 0) && f) :- Tag(k, s), B(k; f).
  let e1 = try {
    ignore(validate_program(bad_and))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e1, Some(NonMonotoneLatticeRead))

  let bad_or =
    #|rel Tag(k: Str, s: Str).
    #|lat B(k: Str; f: BoolAnd).
    #|Tag("a", "bad").
    #|B("a"; true).
    #|B(k; (parse_int(s) > 0) || f) :- Tag(k, s), B(k; f).
  let e2 = try {
    ignore(validate_program(bad_or))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e2, Some(NonMonotoneLatticeRead))

  // Safe counterpart: (parse_int(s) > 0) || f on BoolOr is monotone!
  let ok_or =
    #|rel Tag(k: Str, s: Str).
    #|lat B(k: Str; f: BoolOr).
    #|Tag("a", "bad").
    #|B("a"; false).
    #|B(k; (parse_int(s) > 0) || f) :- Tag(k, s), B(k; f).
  assert_eq(validate_program(ok_or).rule_count, 1)

  // ColType::Any non-Str -> TypeMismatch
  let eng_any = Engine::new()
  eng_any.load_program(
    (
      #|rel A(v: Any).
      #|rel O(n: Int).
      #|A(123).
      #|O(parse_int(v)) :- A(v).
    ),
  )
  let e_any = try {
    ignore(eng_any.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_any, Some(TypeMismatch))
}

///|
test "stage10 wb: count_distinct Tier-0 scheduling, collect_set Tier-1, ZonePred, and AggProofSummary" {
  // Tier-0 guard test: count_distinct runs before fallible `10 / x`, while collect_set stays Tier-1
  let tier_src =
    #|rel K(k: Str, d: Int).
    #|rel Items(k: Str, rid: Int, tag: Str).
    #|rel ResCD(k: Str, cd: Int, q: Int).
    #|rel ResCS(k: Str, cs: Set).
    #|K("a", 2). K("b", 0).
    #|Items("a", 1, "x"). Items("a", 2, "x"). Items("a", 3, "y").
    #|ResCD(k, cd, q) :-
    #|  K(k, d),
    #|  let cd = agg count_distinct(t) over Items(k, _, t),
    #|  cd > 0,
    #|  let q = 10 / d.
    #|ResCS(k, cs) :-
    #|  K(k, _),
    #|  let cs = agg collect_set(t) over Items(k, _, t).
  assert_engine_eq_oracle_s10(tier_src, ["ResCD", "ResCS"])

  // Verify AggProofSummary JSON fields (`op: "count_distinct"`, `op: "collect_set"`, `matched_count`)
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(tier_src)
  ignore(eng.run())

  // Group "a" has 3 matched rows ("x", "x", "y") -> count_distinct=2, matched_count=3
  let dag_cd = eng.explain("ResCD", [Str("a"), Int(2L), Int(5L)]).unwrap()
  let dag_cd_str = dag_cd.stringify()
  assert_true(dag_cd_str.contains("\"op\":\"count_distinct\""))
  assert_true(dag_cd_str.contains("\"matched_count\":3"))
  assert_true(dag_cd_str.contains("\"result\":\"2\""))

  // Group "a" collect_set -> matched_count=3, result=["x","y"]
  let dag_cs_a = eng.explain("ResCS", [Str("a"), Set([Str("x"), Str("y")])]).unwrap()
  let dag_cs_a_str = dag_cs_a.stringify()
  assert_true(dag_cs_a_str.contains("\"op\":\"collect_set\""))
  assert_true(dag_cs_a_str.contains("\"matched_count\":3"))

  // Empty group "b" collect_set -> matched_count=0, result=[]
  let dag_cs_b = eng.explain("ResCS", [Str("b"), Set([])]).unwrap()
  let dag_cs_b_str = dag_cs_b.stringify()
  assert_true(dag_cs_b_str.contains("\"op\":\"collect_set\""))
  assert_true(dag_cs_b_str.contains("\"matched_count\":0"))
  assert_true(dag_cs_b_str.contains("\"result\":[]"))

  // ZonePred + DedupCut soundness with `is_subset` and `str_ends_with` on Any vs typed cols
  let opt_src =
    #|rel Row(id: Int, s: Str, tags: Set).
    #|rel Hit(id: Int).
    #|Row(1, "foo.mbt", set["a", "b"]).
    #|Row(50, "bar.txt", set["a"]).
    #|Row(100, "baz.mbt", set["a", "b", "c"]).
    #|Hit(id) :- Row(id, s, tags), id >= 10, str_ends_with(s, ".mbt"), is_subset(set["a", "b"], tags).
  assert_engine_eq_oracle_s10(opt_src, ["Hit"])
}

///|
test "stage10 wb: Coalesce nested SkipRule, bind/children, lattice col, Path([]), 4096/4097 & rollback" {
  // 1. Nested Coalesce: inner Field on cur == Null returns SkipRule and MUST abort outer Coalesce fallback!
  let eng = Engine::new()
  eng.load_program("rel Single(s: Str). rel Out(p: Str, t: Str). rel Num(n: Int). lat Scores(k: Str; s: Max<Int>).")
  let spec_nested = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Single",
      cols=[
        Coalesce([
          Coalesce([SelfVal, Field("k")]),
          Const(Str("OUTER_FALLBACK")),
        ]),
      ],
      optional=true,
    ),
  ])
  // cur == Null -> SelfVal is BranchMiss, then Field("k") is SkipRule -> aborts OUTER_FALLBACK!
  assert_eq(eng.load_json_str_shred("[null, \"direct\"]", spec_nested), 1)
  ignore(eng.run())
  assert_eq(eng.query("Single"), [[Str("direct")]])
  // Nested all-BranchMiss on real object {} DOES fall back to outer Coalesce!
  let spec_nested_obj = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Single",
      cols=[
        Coalesce([
          Coalesce([Field("a"), Field("b")]),
          Const(Str("OUTER_OK")),
        ]),
      ],
      optional=true,
    ),
  ])
  assert_eq(eng.load_json_str_shred("[{}]", spec_nested_obj), 1)
  ignore(eng.run())
  assert_eq(eng.query("Single"), [[Str("OUTER_OK")], [Str("direct")]])

  // 2. ShredRule.bind STATIC validation (path=[Field("never_present")] never runs at runtime!)
  //    AND runtime Coalesce + children
  let e_bind_empty = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([
          ShredRule::new(
            path=[Field("never_present")],
            bind=[("p", Coalesce([]))],
            optional=true,
          ),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_bind_empty, Some(DecodeError))

  let e_bind_ctx = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([
          ShredRule::new(
            path=[Field("never_present")],
            bind=[("p", Coalesce([Field("id"), Ctx("missing_var")]))],
            optional=true,
          ),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_bind_ctx, Some(DecodeError))

  let spec_bind = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      bind=[("pid", Coalesce([Field("id"), Const(Str("anon"))]))],
      children=[
        ShredRule::new(
          path=[Field("tags"), EachElem],
          rel="Out",
          cols=[Ctx("pid"), SelfVal],
          optional=true,
        ),
      ],
      optional=true,
    ),
  ])
  assert_eq(
    eng.load_json_str_shred(
      "[null, {\"tags\":[\"t1\"]}, {\"id\":\"u1\",\"tags\":[\"t2\"]}]",
      spec_bind,
    ),
    2,
  )
  ignore(eng.run())
  assert_eq(eng.query("Out"), [[Str("anon"), Str("t1")], [Str("u1"), Str("t2")]])

  // 3. Coalesce in lattice value column (fallback, SkipRule, TypeMismatch, JsonPrecisionError)
  let spec_lat = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Scores",
      cols=[
        Field("k"),
        Coalesce([Field("score"), Const(Int(0L))]),
      ],
      optional=true,
    ),
  ])
  assert_eq(
    eng.load_json_str_shred(
      "[null, {\"k\":\"a\",\"score\":null}, {\"k\":\"a\",\"score\":7}]",
      spec_lat,
    ),
    2,
  )
  ignore(eng.run())
  assert_eq(eng.query("Scores"), [[Str("a"), Int(7L)]])
  let e_lat_ij = try {
    ignore(eng.load_json_str_shred("[{\"k\":\"b\",\"score\":\"oops\"}]", spec_lat))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_lat_ij, Some(InvalidJson))
  let spec_lat_const_tm = ShredSpec::new([
    ShredRule::new(
      rel="Scores",
      cols=[
        Const(Str("b")),
        Coalesce([Field("missing"), Const(Str("wrong_lat_type"))]),
      ],
      optional=true,
    ),
  ])
  let e_lat_tm = try {
    ignore(eng.load_json_str_shred("{}", spec_lat_const_tm))
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_lat_tm, Some(TypeMismatch))
  let e_lat_prec = try {
    ignore(
      eng.load_json_str_shred(
        "[{\"k\":\"b\",\"score\":99999999999999999999}]",
        spec_lat,
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_lat_prec, Some(JsonPrecisionError))

  // 4. Coalesce([Path([]), Const(99)]) on [null, 42] + all-miss optional=false -> InvalidJson
  let spec_path_empty = ShredSpec::new([
    ShredRule::new(
      path=[EachElem],
      rel="Num",
      cols=[Coalesce([Path([]), Const(Int(99L))])],
    ),
  ])
  assert_eq(eng.load_json_str_shred("[null, 42]", spec_path_empty), 2)
  ignore(eng.run())
  assert_eq(eng.query("Num"), [[Int(42L)], [Int(99L)]])
  let e_all_miss = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([
          ShredRule::new(
            rel="Single",
            cols=[Coalesce([Field("a"), Path(["b", "c"])])],
            optional=false,
          ),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_all_miss, Some(InvalidJson))

  // 5. Exact MAX_SHRED_EXPR_NODES boundary: 4096 allowed, 4097 rejected, and stack-budget
  //    invariant (`nodes + stack.length() + cands.length() <= 4096`) enforced BEFORE pushing
  //    children (verified deterministically via a NaN sentinel leaf that would raise
  //    `FloatNonFinite` instead of `DecodeError` if `- stack.length()` were omitted).
  let cands_4095 : Array[ShredExpr] = Array::make(4095, Const(Int(1L)))
  assert_eq(
    eng.load_json_str_shred(
      "{}",
      ShredSpec::new([ShredRule::new(rel="Num", cols=[Coalesce(cands_4095)])]),
    ),
    1,
  )
  let cands_4096 : Array[ShredExpr] = Array::make(4096, Const(Int(1L)))
  let e_4097 = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([ShredRule::new(rel="Num", cols=[Coalesce(cands_4096)])]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_4097, Some(DecodeError))
  let nested_4093 : Array[ShredExpr] = Array::make(4093, Const(Int(2L)))
  assert_eq(
    eng.load_json_str_shred(
      "{}",
      ShredSpec::new([
        ShredRule::new(rel="Num", cols=[
          Coalesce([Coalesce(nested_4093), Const(Int(2L))]),
        ]),
      ]),
    ),
    1,
  )
  let nested_4094 : Array[ShredExpr] = Array::make(4094, Const(Int(1L)))
  nested_4094[0] = Const(Float(0.0 / 0.0))
  let e_nested_4097 = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([
          ShredRule::new(rel="Num", cols=[
            Coalesce([Coalesce(nested_4094), Const(Int(1L))]),
          ]),
        ]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_nested_4097, Some(DecodeError))
  let mut wide_dag : ShredExpr = Const(Float(0.0 / 0.0))
  for _i = 0; _i < 63; _i = _i + 1 {
    wide_dag = Coalesce(Array::make(4000, wide_dag))
  }
  let e_wide = try {
    ignore(
      eng.load_json_str_shred(
        "{}",
        ShredSpec::new([ShredRule::new(rel="Num", cols=[wide_dag])]),
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_wide, Some(DecodeError))

  // 6. Atomic ValTable rollback on mid-doc Coalesce error
  let bytes_before = eng.vt.string_bytes
  let cells_before = eng.vt.arena_cells
  let e_rb = try {
    ignore(
      eng.load_json_str_shred(
        "[{\"k\":\"brand_new_rollback_str\",\"score\":1}, {\"k\":\"bad\",\"score\":\"not_int\"}]",
        spec_lat,
      ),
    )
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_rb, Some(InvalidJson))
  assert_eq(eng.vt.string_bytes, bytes_before)
  assert_eq(eng.vt.arena_cells, cells_before)
}

///|
test "stage10 wb: Tier-0 count_distinct reorder, Tier-1 collect_set/Any ZoneMap fences & empty agg proofs" {
  // 1. Real Tier-0 reordering: `let q = 10 / d` appears BEFORE `count_distinct` in source order!
  //    Tier-0 MUST promote `count_distinct` + `cd != 0` before `10 / d` so `K("b", 0)` does NOT divide by zero.
  let cd_reorder_src =
    #|rel K(k: Str, d: Int).
    #|rel Items(k: Str, rid: Int, tag: Str).
    #|rel ResCD(k: Str, cd: Int, q: Int).
    #|K("a", 2). K("b", 0).
    #|Items("a", 1, "x"). Items("a", 2, "x"). Items("a", 3, "y").
    #|ResCD(k, cd, q) :-
    #|  K(k, d),
    #|  let q = 10 / d,
    #|  let cd = agg count_distinct(t) over Items(k, _, t),
    #|  cd != 0.
  assert_engine_eq_oracle_s10(cd_reorder_src, ["ResCD"])

  // 2. CollectSet MUST remain Tier-1: `let q = 10 / d` before `collect_set` MUST raise DivisionByZero!
  let cs_tier1_src =
    #|rel K(k: Str, d: Int).
    #|rel Items(k: Str, rid: Int, tag: Str).
    #|rel ResCS(k: Str, cs: Set, q: Int).
    #|K("a", 2). K("b", 0).
    #|Items("a", 1, "x").
    #|ResCS(k, cs, q) :-
    #|  K(k, d),
    #|  let q = 10 / d,
    #|  let cs = agg collect_set(t) over Items(k, _, t),
    #|  cs != set[].
  let eng_cs1 = Engine::new()
  eng_cs1.load_program(cs_tier1_src)
  let e_cs1 = try {
    ignore(eng_cs1.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_cs1, Some(DivisionByZero))
  let ora_cs1 = new_ref_oracle()
  ora_cs1.load_program(cs_tier1_src)
  let o_cs1 = try {
    ignore(ora_cs1.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(o_cs1, Some(DivisionByZero))

  // 3. 2-page ZoneMap (>1024 rows) fence for `is_subset` & `str_ends_with` on `Any` columns:
  //    Other arg is a typed infallible column (`s: Set` / `st: Str`) AND page 1 (`id=2000`) has
  //    a VALID matching type so ONLY scanning page 0 (`id=0..1023`, `x=123`) can raise TypeMismatch!
  let zm_cases : Array[(String, Value)] = [
    ("is_subset(s, x)", Set([])),
    ("is_subset(x, s)", Set([])),
    ("str_ends_with(st, x)", Str("ok.mbt")),
    ("str_ends_with(x, st)", Str("ok.mbt")),
  ]
  for pair in zm_cases {
    let (rule_filter, valid_p1) = pair
    let eng_zm = Engine::new()
    eng_zm.load_program(
      (
        $|rel Row(id: Int, s: Set, st: Str, x: Any).
        $|rel Hit(id: Int).
        $|Hit(id) :- Row(id, s, st, x), \{rule_filter}, id >= 2000.
      ),
    )
    for i = 0; i < 1024; i = i + 1 {
      ignore(
        eng_zm.add_fact("Row", [Int(i.to_int64()), Set([]), Str(".mbt"), Int(123L)]),
      )
    }
    ignore(
      eng_zm.add_fact("Row", [Int(2000L), Set([]), Str(".mbt"), valid_p1]),
    )
    let e_zm = try {
      ignore(eng_zm.run())
      None
    } catch {
      e => Some(e.kind())
    }
    assert_eq(e_zm, Some(TypeMismatch))
  }

  // 4. 2-page ZoneMap (>1024 rows) fence for Tier-1 `collect_set`:
  //    Page 0 has key `"deep"` triggering depth-65 `ResourceLimitExceeded`; MUST NOT be skipped by `id >= 2000`!
  let eng_cs_zm = Engine::new()
  eng_cs_zm.load_program(
    (
      #|rel Row(id: Int, k: Str).
      #|rel Deep(k: Str, s: Set).
      #|rel Out(id: Int, cs: Set).
      #|Out(id, cs) :- Row(id, k), let cs = agg collect_set(s) over Deep(k, s), id >= 2000.
    ),
  )
  ignore(eng_cs_zm.add_fact("Deep", [Str("deep"), make_deep_set_val(64)]))
  ignore(eng_cs_zm.add_fact("Deep", [Str("ok"), Set([Int(1L)])]))
  for i = 0; i < 1024; i = i + 1 {
    ignore(eng_cs_zm.add_fact("Row", [Int(i.to_int64()), Str("deep")]))
  }
  ignore(eng_cs_zm.add_fact("Row", [Int(2000L), Str("ok")]))
  let e_cs_zm = try {
    ignore(eng_cs_zm.run())
    None
  } catch {
    e => Some(e.kind())
  }
  assert_eq(e_cs_zm, Some(ResourceLimitExceeded))

  // 5. Ungrouped empty-relation `count_distinct` (0) & `collect_set` (set[]), empty-group `count_distinct`
  //    `AggProofSummary`, group-by var as agg col, and lattice-column (`Flat<Int>` incl. `Top`) aggregation!
  let agg_edge_src =
    #|rel Empty(x: Str).
    #|rel Base(k: Str).
    #|lat L(k: Str; v: Flat<Int>).
    #|rel Ungrouped(cd: Int, cs: Set).
    #|rel GroupedEmpty(k: Str, cd: Int, cs: Set).
    #|rel LatAgg(k: Str, cd: Int, cs: Set).
    #|Base("a"). Base("b").
    #|L("a"; 1). L("a"; 2).
    #|Ungrouped(cd, cs) :- let cd = agg count_distinct(x) over Empty(x), let cs = agg collect_set(x) over Empty(x).
    #|GroupedEmpty(k, cd, cs) :- Base(k), let cd = agg count_distinct(k) over Empty(k), let cs = agg collect_set(k) over Empty(k).
    #|LatAgg(k, cd, cs) :- Base(k), let cd = agg count_distinct(v) over L(k; v), let cs = agg collect_set(v) over L(k; v).
  assert_engine_eq_oracle_s10(
    agg_edge_src,
    ["Ungrouped", "GroupedEmpty", "LatAgg"],
  )
  assert_engine_eq_oracle_s10(
    agg_edge_src,
    ["Ungrouped", "GroupedEmpty", "LatAgg"],
    cfg=EngineConfig::new(enable_provenance=true),
  )
  let eng_p = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng_p.load_program(agg_edge_src)
  ignore(eng_p.run())
  let dag_empty_cd = eng_p.explain("GroupedEmpty", [Str("b"), Int(0L), Set([])]).unwrap()
  let dag_s = dag_empty_cd.stringify()
  assert_true(dag_s.contains("\"op\":\"count_distinct\""))
  assert_true(dag_s.contains("\"matched_count\":0"))
  assert_true(dag_s.contains("\"result\":\"0\""))
}

///|
test "stage10 wb: 20-round zero-leak soak with Stage 10 builtins, aggs & provenance" {
  let eng = Engine::new(config=EngineConfig::new(enable_provenance=true))
  eng.load_program(
    (
      #|rel Raw(g: Str, line: Str).
      #|rel Tok(g: Str, tok: Str).
      #|rel Summary(g: Str, cd: Int, cs: Set, text: Str).
      #|Tok(g, str_lower(str_trim(t))) :- Raw(g, ln), let parts = str_split_set(ln, ","), let t = to_str(parts).
      #|Summary(g, cd, cs, to_str(cs)) :-
      #|  Raw(g, _),
      #|  let cd = agg count_distinct(t) over Tok(g, t),
      #|  let cs = agg collect_set(t) over Tok(g, t).
    ),
  )
  ignore(eng.add_fact("Raw", [Str("base"), Str("Alpha, Beta")]))
  ignore(eng.run())
  let base_facts = eng.stats().total_facts()
  let base_index = eng.stats().index_entries()

  for r = 0; r < 20; r = r + 1 {
    ignore(eng.add_fact("Raw", [Str("tmp"), Str("Foo, Bar, Foo")]))
    ignore(eng.run())
    assert_true(eng.retract("Raw", [Str("tmp"), Str("Foo, Bar, Foo")]))
    ignore(eng.run())
  }
  assert_eq(eng.stats().total_facts(), base_facts)
  assert_eq(eng.stats().index_entries(), base_index)
  assert_eq(eng.query("Summary").length(), 1)
}

///|
test "stage10 wb: 100U VbC randomized differential vs RefOracle across all 11 builtins & 2 aggs" {
  let rng = @splitmix.RandomState(seed=0x57A6_E10D_CAFE_BEEFUL)
  let pool_words = ["Foo", "BAR", "  baz ", "a,b,a", "x::y", "123", "-42", "bad", "9223372036854775808", "a😀b", ""]
  let pool_seps = [",", "::", "", "b", " "]
  let pool_sufs = ["o", "AR", " ", "", "b", "😀b"]

  for seed = 0; seed < 100; seed = seed + 1 {
    let buf = StringBuilder()
    let n_groups = 2 + vbc_rng_int(rng, 3) // 2..4 groups
    let n_items = 4 + vbc_rng_int(rng, 6) // 4..9 items
    buf.write_string("rel Grp(g: Int).\n")
    buf.write_string("rel Item(g: Int, id: Int, s: Str, sep: Str, suf: Str, lo: Int, hi: Int).\n")
    buf.write_string("rel Tag(g: Int, tag: Str).\n")
    buf.write_string("lat ReachSet(g: Int; s: SetUnion).\n")
    buf.write_string("lat HasTarget(g: Int; ok: BoolOr).\n")
    buf.write_string("rel Edge(u: Int, v: Int).\n")
    buf.write_string("rel StrOut(g: Int, id: Int, lo_s: Str, up_s: Str, tr_s: Str, sl_s: Str, idx: Int, lidx: Int, ew: Bool, ps: Set, ts: Str).\n")
    buf.write_string("rel Parsed(g: Int, id: Int, n: Int).\n")
    buf.write_string("rel AggOut(g: Int, cd: Int, cs: Set, cs_str: Str, sub_ok: Bool).\n")

    for g = 0; g < n_groups; g = g + 1 {
      buf.write_string("Grp(\{g}).\n")
      let next_g = (g + 1) % n_groups
      if vbc_rng_int(rng, 100) < 70 {
        buf.write_string("Edge(\{g}, \{next_g}).\n")
      }
      if vbc_rng_int(rng, 100) < 60 {
        let t0 = vbc_rng_int(rng, 4)
        buf.write_string("ReachSet(\{g}; set[\"t\{t0}\"]).\n")
      }
    }
    for i = 0; i < n_items; i = i + 1 {
      let g = vbc_rng_int(rng, n_groups)
      let w = pool_words[vbc_rng_int(rng, pool_words.length())]
      let sep = pool_seps[vbc_rng_int(rng, pool_seps.length())]
      let suf = pool_sufs[vbc_rng_int(rng, pool_sufs.length())]
      let lo = vbc_rng_int(rng, 9) - 2 // -2..6
      let hi = vbc_rng_int(rng, 10) - 1 // -1..8
      let w_esc = oracle_format_val(Str(w))
      let sep_esc = oracle_format_val(Str(sep))
      let suf_esc = oracle_format_val(Str(suf))
      buf.write_string("Item(\{g}, \{i}, \{w_esc}, \{sep_esc}, \{suf_esc}, \{lo}, \{hi}).\n")
      if vbc_rng_int(rng, 100) < 75 {
        let tag_idx = vbc_rng_int(rng, 4)
        buf.write_string("Tag(\{g}, \"t\{tag_idx}\").\n")
      }
    }
    // Recursive SetUnion + same-SCC monotone is_subset(discrete, Mono(SetUnion)) -> Mono(BoolOr)!
    buf.write_string("ReachSet(v; s) :- ReachSet(u; s), Edge(u, v).\n")
    buf.write_string("HasTarget(g; is_subset(set[\"t0\", \"t1\"], s)) :- ReachSet(g; s).\n")
    // All 10 string/conversion builtins
    buf.write_string(
      "StrOut(g, id, str_lower(s), str_upper(s), str_trim(s), str_slice(s, lo, hi), str_index_of(s, suf), str_last_index_of(s, suf), str_ends_with(s, suf), str_split_set(s, sep), to_str(id)) :- Item(g, id, s, sep, suf, lo, hi).\n",
    )
    // parse_int with Skip + Kleene 3VL
    buf.write_string(
      "Parsed(g, id, parse_int(str_trim(s))) :- Item(g, id, s, _, _, _, _).\n",
    )
    // Both new aggs (including empty groups for groups with no Tag rows!) + to_str(set) + is_subset
    buf.write_string(
      "AggOut(g, cd, cs, to_str(cs), is_subset(set[\"t0\"], cs)) :- Grp(g), let cd = agg count_distinct(t) over Tag(g, t), let cs = agg collect_set(t) over Tag(g, t).\n",
    )
    let src = buf.to_string()
    assert_engine_eq_oracle_s10(
      src,
      ["ReachSet", "HasTarget", "StrOut", "Parsed", "AggOut"],
    )
  }
}
