///|
/// v0.3.0 prep baseline benchmarks (`test/v030_prep_bench_test.mbt`).
///
/// - B8a_retract_single_edge_reach: ~120-node cyclic Reach; retract 1 edge +
///   `run()` + re-add the same edge + `run()` (full-stratum recompute baseline).
/// - B8b_set_union_fanin_chain: ~100-node DAG/cycle propagating SetUnion taint
///   tags; retract 1 fan-in contributor + `run()` + re-add + `run()`.
///
/// Keep each body small so `moon bench` stays cheap across targets.

///|
fn build_b8a_reach_program(n : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int).\n")
  buf.write_string("rel Reach(u: Int, v: Int).\n")
  for i = 0; i < n; i = i + 1 {
    let n1 = (i + 1) % n
    let n2 = (i + 7) % n
    buf.write_string("Edge(\{i}, \{n1}).\n")
    buf.write_string("Edge(\{i}, \{n2}).\n")
  }
  buf.write_string("Reach(u, v) :- Edge(u, v).\n")
  buf.write_string("Reach(u, w) :- Reach(u, v), Edge(v, w).\n")
  buf.to_string()
}

///|
fn build_b8b_setunion_program(n : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int).\n")
  buf.write_string("rel Seed(n: Int, tag: Int).\n")
  buf.write_string("lat Tags(n: Int; s: SetUnion).\n")
  for i = 0; i < n; i = i + 1 {
    let n1 = (i + 1) % n
    let n2 = (i + 3) % n
    buf.write_string("Edge(\{i}, \{n1}).\n")
    buf.write_string("Edge(\{i}, \{n2}).\n")
    if i % 10 == 0 {
      buf.write_string("Seed(\{i}, \{i}).\n")
    }
  }
  buf.write_string("Tags(n; set[t]) :- Seed(n, t).\n")
  buf.write_string("Tags(v; s) :- Tags(u; s), Edge(u, v).\n")
  buf.to_string()
}

///|
test "B8a_retract_single_edge_reach: 120-node cyclic Reach retract/re-add" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new()
  try {
    eng.load_program(build_b8a_reach_program(120))
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    try {
      ignore(eng.retract("Edge", [Int(0L), Int(1L)]))
      ignore(eng.run())
      ignore(eng.add_fact("Edge", [Int(0L), Int(1L)]))
      b.keep(eng.run().total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B8b_set_union_fanin_chain: 100-node SetUnion taint retract/re-add" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new()
  try {
    eng.load_program(build_b8b_setunion_program(100))
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    try {
      ignore(eng.retract("Seed", [Int(0L), Int(0L)]))
      ignore(eng.run())
      ignore(eng.add_fact("Seed", [Int(0L), Int(0L)]))
      b.keep(eng.run().total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}
