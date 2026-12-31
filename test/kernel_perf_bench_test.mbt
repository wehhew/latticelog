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
test "BK5b_50k_point_lookup" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
    ),
  )
  let mut probe_k = 0L
  try {
    eng.load_program("rel Big(k: Int, v: Int).")
    let mut x = 123456789
    for i = 0; i < 50_000; i = i + 1 {
      x = x * 1103515245 + 12345
      let k = (((x >> 1) & 0x7FFF_FFFF) % 1_000_000 + i).to_int64()
      if i == 25_000 {
        probe_k = k
      }
      ignore(eng.add_fact("Big", [Int(k), Int(i.to_int64())]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    let hit = eng.contains_key("Big", [Int(probe_k), Int(25_000L)]) catch {
      e => abort(e.format_diagnostic())
    }
    let row = eng.query_key_row("Big", [Int(probe_k), Int(25_000L)]) catch {
      e => abort(e.format_diagnostic())
    }
    let miss = eng.contains_key("Big", [Int(-999_999L), Int(-1L)]) catch {
      e => abort(e.format_diagnostic())
    }
    b.keep((hit, row is Some(_), miss))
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

///|
fn build_bk1_int_engine(prefilter : Bool) -> @latticelog.Engine {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
    ),
  )
  let prog = if prefilter {
    (
      #|rel A(id: Int, s: Int).
      #|rel B(id: Int, y: Int).
      #|rel C(y: Int, z: Int).
      #|rel AHot(id: Int, s: Int).
      #|rel Out(id: Int, z: Int).
      #|AHot(id, s) :- A(id, s), s >= 9990.
      #|Out(id, z) :- AHot(id, _), B(id, y), C(y, z).
    )
  } else {
    (
      #|rel A(id: Int, s: Int).
      #|rel B(id: Int, y: Int).
      #|rel C(y: Int, z: Int).
      #|rel Out(id: Int, z: Int).
      #|Out(id, z) :- A(id, s), B(id, y), C(y, z), s >= 9990.
    )
  }
  try {
    eng.load_program(prog)
    for i = 0; i < 2000; i = i + 1 {
      let s = if i % 200 == 0 { 9990 + i / 200 } else { (i * 37) % 9000 }
      ignore(eng.add_fact("A", [Int(i.to_int64()), Int(s.to_int64())]))
      for k = 0; k < 25; k = k + 1 {
        let y = (i * 7 + k) % 400
        ignore(eng.add_fact("B", [Int(i.to_int64()), Int(y.to_int64())]))
      }
    }
    for y = 0; y < 400; y = y + 1 {
      ignore(eng.add_fact("C", [Int(y.to_int64()), Int((y * 3).to_int64())]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  eng
}

///|
test "BK1a_filter_int_inline" (b : @bench.T) {
  let eng = build_bk1_int_engine(false)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK1b_filter_int_prefiltered" (b : @bench.T) {
  let eng = build_bk1_int_engine(true)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
fn build_bk1_str_engine(prefilter : Bool) -> @latticelog.Engine {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
    ),
  )
  let prog = if prefilter {
    (
      #|rel A(id: Int, tag: Str).
      #|rel B(id: Int, y: Int).
      #|rel C(y: Int, z: Int).
      #|rel AHot(id: Int).
      #|rel Out(id: Int, z: Int).
      #|AHot(id) :- A(id, tag), str_starts_with(tag, "crit_").
      #|Out(id, z) :- AHot(id), B(id, y), C(y, z).
    )
  } else {
    (
      #|rel A(id: Int, tag: Str).
      #|rel B(id: Int, y: Int).
      #|rel C(y: Int, z: Int).
      #|rel Out(id: Int, z: Int).
      #|Out(id, z) :- A(id, tag), B(id, y), C(y, z), str_starts_with(tag, "crit_").
    )
  }
  try {
    eng.load_program(prog)
    for i = 0; i < 2000; i = i + 1 {
      let tag = if i % 200 == 0 { "crit_\{i}" } else { "norm_\{i}" }
      ignore(eng.add_fact("A", [Int(i.to_int64()), Str(tag)]))
      for k = 0; k < 25; k = k + 1 {
        let y = (i * 7 + k) % 400
        ignore(eng.add_fact("B", [Int(i.to_int64()), Int(y.to_int64())]))
      }
    }
    for y = 0; y < 400; y = y + 1 {
      ignore(eng.add_fact("C", [Int(y.to_int64()), Int((y * 3).to_int64())]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  eng
}

///|
test "BK1c_filter_str_inline" (b : @bench.T) {
  let eng = build_bk1_str_engine(false)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK1d_filter_str_prefiltered" (b : @bench.T) {
  let eng = build_bk1_str_engine(true)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
fn build_bk1_set_engine(prefilter : Bool) -> @latticelog.Engine {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
    ),
  )
  let prog = if prefilter {
    (
      #|rel A(id: Int, tag: Str).
      #|rel Watch(ws: Set).
      #|rel B(id: Int, y: Int).
      #|rel C(y: Int, z: Int).
      #|rel AHot(id: Int).
      #|rel Out(id: Int, z: Int).
      #|Watch(set["t0", "t200", "t400", "t600", "t800", "t1000", "t1200", "t1400", "t1600", "t1800"]).
      #|AHot(id) :- Watch(ws), A(id, tag), tag in ws.
      #|Out(id, z) :- AHot(id), B(id, y), C(y, z).
    )
  } else {
    (
      #|rel A(id: Int, tag: Str).
      #|rel Watch(ws: Set).
      #|rel B(id: Int, y: Int).
      #|rel C(y: Int, z: Int).
      #|rel Out(id: Int, z: Int).
      #|Watch(set["t0", "t200", "t400", "t600", "t800", "t1000", "t1200", "t1400", "t1600", "t1800"]).
      #|Out(id, z) :- Watch(ws), A(id, tag), B(id, y), C(y, z), tag in ws.
    )
  }
  try {
    eng.load_program(prog)
    for i = 0; i < 2000; i = i + 1 {
      ignore(eng.add_fact("A", [Int(i.to_int64()), Str("t\{i}")]))
      for k = 0; k < 25; k = k + 1 {
        let y = (i * 7 + k) % 400
        ignore(eng.add_fact("B", [Int(i.to_int64()), Int(y.to_int64())]))
      }
    }
    for y = 0; y < 400; y = y + 1 {
      ignore(eng.add_fact("C", [Int(y.to_int64()), Int((y * 3).to_int64())]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  eng
}

///|
test "BK1e_filter_set_inline" (b : @bench.T) {
  let eng = build_bk1_set_engine(false)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK1f_filter_set_prefiltered" (b : @bench.T) {
  let eng = build_bk1_set_engine(true)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
fn build_bk2_hub_engine(prov : Bool) -> @latticelog.Engine {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      enable_provenance=prov,
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
      max_proof_nodes=1_000_000,
    ),
  )
  try {
    eng.load_program(
      (
        #|rel A(x: Int, m: Int).
        #|rel B(m: Int, y: Int).
        #|rel C(y: Int, z: Int, w: Int).
        #|lat Best(x: Int, z: Int; w: Min<Int>).
        #|Best(x, z; w) :- A(x, m), B(m, y), C(y, z, w).
      ),
    )
    for x = 0; x < 50; x = x + 1 {
      for m = 0; m < 100; m = m + 1 {
        ignore(eng.add_fact("A", [Int(x.to_int64()), Int(m.to_int64())]))
      }
    }
    for m = 0; m < 100; m = m + 1 {
      for y = 0; y < 20; y = y + 1 {
        ignore(eng.add_fact("B", [Int(m.to_int64()), Int(y.to_int64())]))
      }
    }
    for y = 0; y < 20; y = y + 1 {
      for z = 0; z < 50; z = z + 1 {
        ignore(
          eng.add_fact("C", [
            Int(y.to_int64()),
            Int(z.to_int64()),
            Int((y + z).to_int64()),
          ]),
        )
      }
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  eng
}

///|
test "BK2c_hub_prov_false" (b : @bench.T) {
  let eng = build_bk2_hub_engine(false)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK2d_hub_prov_true" (b : @bench.T) {
  let eng = build_bk2_hub_engine(true)
  b.bench(count=3U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK5b_explain_1node_in_50k_arena" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      enable_provenance=true,
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
      max_proof_nodes=500_000,
    ),
  )
  try {
    eng.load_program("rel E(k: Int).\nrel Out(k: Int).\nOut(k) :- E(k).")
    for i = 0; i < 25_000; i = i + 1 {
      ignore(eng.add_fact("E", [Int(i.to_int64())]))
    }
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    b.keep(eng.explain_json_str("Out", "[0]")) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK6a_set_union_redundant_merges" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=4_000_000,
    ),
  )
  try {
    eng.load_program(
      (
        #|rel Base(k: Int, s: Set).
        #|rel Sub(k: Int, s: Set).
        #|lat Acc(k: Int; s: SetUnion).
        #|Acc(k; s) :- Base(k, s).
        #|Acc(k; s) :- Sub(k, s).
      ),
    )
    let base_elems : Array[@latticelog.Value] = Array::makei(300, i => {
      Int(i.to_int64())
    })
    ignore(eng.add_fact("Base", [Int(0L), Set(base_elems)]))
    for i = 0; i < 2000; i = i + 1 {
      let a = (i * 7) % 300
      let b_el = (i * 13 + 1) % 300
      ignore(
        eng.add_fact("Sub", [
          Int(0L),
          Set([Int(a.to_int64()), Int(b_el.to_int64())]),
        ]),
      )
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(count=5U, () => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
fn build_bk7_sbom_engine(prov : Bool) -> @latticelog.Engine {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      enable_provenance=prov,
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
      max_proof_nodes=500_000,
    ),
  )
  try {
    eng.load_program(
      (
        #|rel Dep(a: Int, b: Int).
        #|rel Vuln(p: Int, cve: Int).
        #|rel VexExempt(p: Int, cve: Int).
        #|rel Reach(a: Int, b: Int).
        #|rel Alert(p: Int, cve: Int).
        #|Reach(a, b) :- Dep(a, b).
        #|Reach(a, c) :- Dep(a, b), Reach(b, c).
        #|Alert(p, c) :- Vuln(p, c), not VexExempt(p, c).
        #|Alert(a, c) :- Reach(a, p), Vuln(p, c), not VexExempt(a, c).
      ),
    )
    for i = 0; i < 3000; i = i + 1 {
      if i % 10 != 9 && i + 1 < 3000 {
        ignore(eng.add_fact("Dep", [Int(i.to_int64()), Int((i + 1).to_int64())]))
      }
      if i % 100 == 9 {
        ignore(eng.add_fact("Vuln", [Int(i.to_int64()), Int((i / 100).to_int64())]))
      }
    }
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  eng
}

///|
test "BK7a_sbom_vex_toggle_prov_false" (b : @bench.T) {
  let eng = build_bk7_sbom_engine(false)
  b.bench(count=5U, () => {
    try {
      ignore(eng.add_fact("VexExempt", [Int(0L), Int(0L)]))
      ignore(eng.run())
      ignore(eng.retract("VexExempt", [Int(0L), Int(0L)]))
      b.keep(eng.run().total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK7b_sbom_vex_toggle_prov_true" (b : @bench.T) {
  let eng = build_bk7_sbom_engine(true)
  b.bench(count=5U, () => {
    try {
      ignore(eng.add_fact("VexExempt", [Int(0L), Int(0L)]))
      ignore(eng.run())
      ignore(eng.retract("VexExempt", [Int(0L), Int(0L)]))
      b.keep(eng.run().total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "BK_edb_retract_knuth_r" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=200_000,
      max_arena_cells=2_000_000,
      max_index_entries=1_000_000,
    ),
  )
  try {
    eng.load_program("lat Score(k: Int; v: Min<Int>).")
    for i = 0; i < 5000; i = i + 1 {
      ignore(eng.add_fact("Score", [Int(i.to_int64()), Int(10L)]))
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(count=5U, () => {
    try {
      let mut removed = 0
      for i = 0; i < 200; i = i + 1 {
        if eng.retract("Score", [Int(i.to_int64()), Int(10L)]) {
          removed += 1
        }
      }
      for i = 0; i < 200; i = i + 1 {
        ignore(eng.add_fact("Score", [Int(i.to_int64()), Int(10L)]))
      }
      b.keep(removed)
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}
