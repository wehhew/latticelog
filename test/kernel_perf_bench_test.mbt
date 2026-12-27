///|
/// Kernel hot-path performance benchmarks (`test/kernel_perf_bench_test.mbt`).
/// Run via:
///   moon bench --release --target native|wasm|wasm-gc|js --package test --file kernel_perf_bench_test.mbt
///
/// Benchmarks:
/// - BK3_join_dos_120_cubed   : 120^3 join + comparison hot loop (`a < b, b < c, c < a`, 1.728M steps)
/// - BK5a_50k_canonical_sort  : 50,000-row canonical `Int` query sort (`query_rows`)
/// - BK_iv_interval_arith_loop: 200-key Interval arithmetic loop (`iv_add`, `iv_meet`, `iv_le`, `iv`)

///|
fn build_bk3_join_dos_engine() -> @latticelog.Engine {
  let eng = @latticelog.Engine::new()
  try {
    eng.load_program(
      (
        #|rel A(a: Int).
        #|rel B(b: Int).
        #|rel C(c: Int).
        #|rel Out(a: Int).
        #|Out(a) :- A(a), B(b), C(c), a < b, b < c, c < a.
      ),
    )
    for i = 0; i < 120; i = i + 1 {
      let v = i.to_int64()
      ignore(eng.add_fact("A", [Int(v)]))
      ignore(eng.add_fact("B", [Int(v)]))
      ignore(eng.add_fact("C", [Int(v)]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  eng
}

///|
test "BK3_join_dos_120_cubed" (b : @bench.T) {
  let eng = build_bk3_join_dos_engine()
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK5a_50k_canonical_sort" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
    ),
  )
  try {
    eng.load_program("rel Big(k: Int, v: Int).")
    let mut x = 123456789
    for i = 0; i < 50_000; i = i + 1 {
      x = x * 1103515245 + 12345
      let k = ((x >> 1) & 0x7FFF_FFFF) % 1_000_000 + i
      ignore(eng.add_fact("Big", [Int(k.to_int64()), Int(i.to_int64())]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(count=3U, () => {
    let mut cnt = 0
    eng.query_rows("Big", rv => cnt += rv.len()) catch {
      e => abort(e.format_diagnostic())
    }
    b.keep(cnt)
  })
}

///|
test "BK_iv_interval_arith_loop" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=100, narrow_iterations=0),
  )
  try {
    eng.load_program(
      (
        #|rel Seed(k: Int, lo: Int, hi: Int).
        #|rel Delta(k: Int, d: Int).
        #|lat R(k: Int; r: Interval).
        #|R(k; iv(lo, hi)) :- Seed(k, lo, hi).
        #|R(k; iv_add(iv_meet(r, iv_le(50)), iv(1, 2))) :- R(k; r), Delta(k, _).
      ),
    )
    for k = 0; k < 200; k = k + 1 {
      ignore(eng.add_fact("Seed", [Int(k.to_int64()), Int(0L), Int(1L)]))
      ignore(eng.add_fact("Delta", [Int(k.to_int64()), Int(1L)]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}
