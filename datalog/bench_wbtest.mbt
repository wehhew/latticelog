///|
/// Stage 6 Whitebox Benchmark B1 (`datalog/bench_wbtest.mbt`):
/// Apples-to-apples Semi-Naive `Engine` vs clean-room Naive Jacobi `RefOracle`
/// on a 35-node cyclic weighted graph (105 directed edges, 1,225 `Dist` pairs).

///|
fn build_b1_cyclic_sssp_program(n : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int, w: Int).\n")
  buf.write_string("lat Dist(u: Int, v: Int; c: Min<Int>).\n")
  for i = 0; i < n; i = i + 1 {
    let next1 = (i + 1) % n
    let next2 = (i + 3) % n
    let next3 = (i + 7) % n
    let w1 = 2 + i % 5
    let w2 = 5 + i % 7
    let w3 = 9 + i % 11
    buf.write_string("Edge(\{i}, \{next1}, \{w1}).\n")
    buf.write_string("Edge(\{i}, \{next2}, \{w2}).\n")
    buf.write_string("Edge(\{i}, \{next3}, \{w3}).\n")
  }
  buf.write_string("Dist(u, v; w) :- Edge(u, v, w).\n")
  buf.write_string("Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).\n")
  buf.to_string()
}

///|
test "B1a: Semi-Naive Engine cyclic SSSP (35 nodes, 105 edges)" (b : @bench.T) {
  let prog = build_b1_cyclic_sssp_program(35)
  b.bench(() => {
    let eng = Engine::new()
    try {
      eng.load_program(prog)
      let st = eng.run()
      b.keep(st.total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B1b: Naive RefOracle cyclic SSSP (35 nodes, 105 edges)" (b : @bench.T) {
  let prog = build_b1_cyclic_sssp_program(35)
  b.bench(count=5U, () => {
    let oracle = new_ref_oracle()
    try {
      oracle.load_program(prog)
      let st = oracle.run()
      b.keep(st.total_facts)
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}
