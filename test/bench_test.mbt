///|
/// Stage 6 Blackbox Performance Benchmark Suite B2–B5 (`test/bench_test.mbt`).
/// Run via:
///   moon bench --release --target native|wasm-gc|wasm|js
///
/// Benchmarks:
/// - B2a: 80-node cyclic transitive closure (160 edges -> 6,400 derived pairs)
/// - B2b: Skewed Hub Andersen 3-way pointer analysis (502 AddrOf + 42 Copy/Load/Store ops)
/// - B3a: 50-variable Interval widening loop convergence (`widen_delay=3`)
/// - B3b: Non-widening true incremental vs cold `run()` (`Min<Int>` SSSP + upper-stratum skip)
/// - B4 : Provenance overhead (`enable_provenance=false` vs `true` + cold `explain()` export)
/// - B5 : 200-component CycloneDX SBOM `load_json_str_shred` + 1,000-row `RowView` vs `query_typed`

///|
#derive(Eq, @debug.Debug, @json.FromJson)
struct BenchRowJson {
  small_id : Int32
  big_id : Int64
  tag : String
  score : Double
}

///|
#derive(Eq, @debug.Debug)
struct BenchRowFast {
  small_id : Int32
  big_id : Int64
  tag : String
  score : Double
}

///|
impl @latticelog.FromRow for BenchRowFast with fn from_row(rv) {
  {
    small_id: rv.get_int32(0),
    big_id: rv.get_int64(1),
    tag: rv.get_str(2),
    score: rv.get_float(3),
  }
}

///|
fn build_b2a_tc_program(n : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int).\n")
  buf.write_string("rel Reach(u: Int, v: Int).\n")
  for i = 0; i < n; i = i + 1 {
    let n1 = (i + 1) % n
    let n2 = (i + 5) % n
    buf.write_string("Edge(\{i}, \{n1}).\n")
    buf.write_string("Edge(\{i}, \{n2}).\n")
  }
  buf.write_string("Reach(u, v) :- Edge(u, v).\n")
  buf.write_string("Reach(u, w) :- Reach(u, v), Edge(v, w).\n")
  buf.to_string()
}

///|
fn build_b2b_andersen_hub_program(n_objs : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel AddrOf(v: Int, o: Int).\n")
  buf.write_string("rel Copy(dst: Int, src: Int).\n")
  buf.write_string("rel Store(ptr: Int, src: Int).\n")
  buf.write_string("rel Load(dst: Int, ptr: Int).\n")
  buf.write_string("rel Pts(v: Int, o: Int).\n")
  // Skewed Hub pointer `0` points to all `n_objs` objects; 10 readers/writers fan through Hub `0`
  for o = 1; o <= n_objs; o = o + 1 {
    buf.write_string("AddrOf(0, \{o}).\n")
  }
  buf.write_string("AddrOf(1, 9001).\n")
  buf.write_string("AddrOf(2, 9002).\n")
  for k = 3; k < 23; k = k + 1 {
    buf.write_string("Copy(\{k}, 0).\n")
  }
  buf.write_string("Store(0, 1).\n")
  buf.write_string("Store(2, 1).\n")
  for k = 23; k < 43; k = k + 1 {
    buf.write_string("Load(\{k}, 0).\n")
  }
  buf.write_string("Pts(v, o) :- AddrOf(v, o).\n")
  buf.write_string("Pts(dst, o) :- Copy(dst, src), Pts(src, o).\n")
  buf.write_string("Pts(o1, o2) :- Store(p, q), Pts(p, o1), Pts(q, o2).\n")
  buf.write_string("Pts(dst, o2) :- Load(dst, p), Pts(p, o1), Pts(o1, o2).\n")
  buf.to_string()
}

///|
fn build_b3a_interval_program(n_vars : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Step(v: Int, delta: Int).\n")
  buf.write_string("rel Chain(src: Int, dst: Int).\n")
  buf.write_string("lat Range(v: Int; r: Interval).\n")
  for i = 0; i < n_vars; i = i + 1 {
    let d = 1 + i % 3
    buf.write_string("Range(\{i}; iv(0, \{d})).\n")
    buf.write_string("Step(\{i}, \{d}).\n")
    if i + 1 < n_vars {
      buf.write_string("Chain(\{i}, \{i + 1}).\n")
    }
  }
  buf.write_string(
    "Range(v; iv_add(r, iv(d, d))) :- Range(v; r), Step(v, d).\n",
  )
  buf.write_string(
    "Range(dst; iv_add(r, iv(0, 1))) :- Range(src; r), Chain(src, dst).\n",
  )
  buf.to_string()
}

///|
fn build_b3b_multistratum_sssp(n : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int, w: Int).\n")
  buf.write_string("lat Dist(u: Int, v: Int; c: Min<Int>).\n")
  buf.write_string("rel HotNode(u: Int, tag_id: Int).\n")
  buf.write_string("rel HotReach(u: Int, v: Int, c: Int, tag_id: Int).\n")
  for i = 0; i < n; i = i + 1 {
    let n1 = (i + 1) % n
    let n2 = (i + 4) % n
    buf.write_string("Edge(\{i}, \{n1}, 100000).\n")
    buf.write_string("Edge(\{i}, \{n2}, 250000).\n")
  }
  buf.write_string("HotNode(0, 0).\n")
  buf.write_string("Dist(u, v; w) :- Edge(u, v, w).\n")
  buf.write_string("Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).\n")
  buf.write_string(
    "HotReach(u, v, c, t) :- Dist(u, v; c), HotNode(u, t), c == 100000.\n",
  )
  buf.to_string()
}

///|
fn build_b4_provenance_program(n : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Edge(u: Int, v: Int, w: Int).\n")
  buf.write_string("lat Dist(u: Int, v: Int; c: Min<Int>).\n")
  buf.write_string("lat Tags(u: Int; s: SetUnion).\n")
  for i = 0; i < n; i = i + 1 {
    let n1 = (i + 1) % n
    let n2 = (i + 3) % n
    buf.write_string("Edge(\{i}, \{n1}, 3).\n")
    buf.write_string("Edge(\{i}, \{n2}, 7).\n")
    if i % 8 == 0 {
      buf.write_string("Tags(\{i}; set[\"t\{i}\"]).\n")
    }
  }
  buf.write_string("Dist(u, v; w) :- Edge(u, v, w).\n")
  buf.write_string("Dist(u, z; d + w) :- Dist(u, v; d), Edge(v, z, w).\n")
  buf.write_string("Tags(v; s) :- Tags(u; s), Edge(u, v, _).\n")
  buf.to_string()
}

///|
fn build_b5_sbom_json(n_comps : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("{\"components\":[")
  for i = 0; i < n_comps; i = i + 1 {
    if i > 0 {
      buf.write_char(',')
    }
    buf.write_string("{\"bom-ref\":\"pkg:mbt/c\{i}@1.0\",\"name\":\"c\{i}\"}")
  }
  buf.write_string("],\"dependencies\":[")
  for i = 0; i < n_comps - 1; i = i + 1 {
    if i > 0 {
      buf.write_char(',')
    }
    buf.write_string(
      "{\"ref\":\"pkg:mbt/c\{i}@1.0\",\"dependsOn\":[\"pkg:mbt/c\{i + 1}@1.0\"]}",
    )
  }
  buf.write_string(
    "],\"vulnerabilities\":[{\"id\":\"CVE-2026-0001\",\"affects\":[{\"ref\":\"pkg:mbt/c\{n_comps - 1}@1.0\"}]}]}",
  )
  buf.to_string()
}

///|
test "B2a: 80-node cyclic Transitive Closure (6,400 facts)" (b : @bench.T) {
  let eng = @latticelog.Engine::new()
  eng.load_program(build_b2a_tc_program(80)) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B2b: Skewed Hub Andersen 3-way pointer analysis (500 objs)" (b : @bench.T) {
  let eng = @latticelog.Engine::new()
  eng.load_program(build_b2b_andersen_hub_program(500)) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B3a: 50-variable Interval widening convergence (widen_delay=3)" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=3),
  )
  eng.load_program(build_b3a_interval_program(50)) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B3b-1: Cold 50-node multi-stratum Min<Int> SSSP + HotReach" (b : @bench.T) {
  let eng = @latticelog.Engine::new()
  eng.load_program(build_b3b_multistratum_sssp(50)) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B3b-2: Incremental Min<Int> SSSP single shortcut add_fact + run" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new()
  try {
    eng.load_program(build_b3b_multistratum_sssp(50))
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  let mut step = 0
  b.bench(count=5U, () => {
    let u = step * 7 % 50
    let v = (u + 13) % 50
    // Strictly positive weight in [10_001, 90_000] (never forms a negative cycle)
    let w = 90_000 - step % 80_000
    step += 1
    try {
      ignore(
        eng.add_fact("Edge", [
          Int(u.to_int64()),
          Int(v.to_int64()),
          Int(w.to_int64()),
        ]),
      )
      b.keep(eng.run().total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B3b-3: Incremental upper-stratum add_fact skipping lower SSSP" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      max_facts=2_000_000,
      max_arena_cells=16_000_000,
      max_index_entries=8_000_000,
    ),
  )
  try {
    eng.load_program(build_b3b_multistratum_sssp(50))
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  let mut step = 1
  b.bench(count=3U, () => {
    let u = step % 50
    let tid = step
    step += 1
    try {
      ignore(eng.add_fact("HotNode", [Int(u.to_int64()), Int(tid.to_int64())]))
      b.keep(eng.run().strata_evaluated())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B4-off: 40-node SSSP + SetUnion with enable_provenance=false" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=false),
  )
  eng.load_program(build_b4_provenance_program(40)) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B4-on: 40-node SSSP + SetUnion with enable_provenance=true" (b : @bench.T) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(build_b4_provenance_program(40)) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().total_facts()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B4-explain: cold explain() JSON Proof DAG export (8-hop SSSP 0->20)" (
  b : @bench.T,
) {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  try {
    eng.load_program(build_b4_provenance_program(40))
    ignore(eng.run())
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    b.keep(eng.explain("Dist", [Int(0L), Int(20L)])) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B5-shred: 200-component CycloneDX SBOM shred + transitive impact" (
  b : @bench.T,
) {
  let sbom = build_b5_sbom_json(200)
  let prog =
    #|rel Pkg(purl: Str, name: Str, idx: Int).
    #|rel Dep(src: Str, dst: Str).
    #|rel Adv(purl: Str, cve: Str).
    #|rel Impact(purl: Str, cve: Str).
    #|Impact(p, c) :- Adv(p, c).
    #|Impact(src, c) :- Dep(src, dst), Impact(dst, c).
  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("components"), EachElemIndexed("idx")],
      rel="Pkg",
      cols=[Field("bom-ref"), Field("name"), Ctx("idx")],
    ),
    @latticelog.ShredRule::new(
      path=[Field("dependencies"), EachElem],
      bind=[("src", Field("ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("dependsOn"), EachElem],
          rel="Dep",
          cols=[Ctx("src"), SelfVal],
        ),
      ],
    ),
    @latticelog.ShredRule::new(
      path=[Field("vulnerabilities"), EachElem],
      bind=[("cve", Field("id"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("affects"), EachElem],
          rel="Adv",
          cols=[Field("ref"), Ctx("cve")],
        ),
      ],
    ),
  ])
  b.bench(() => {
    let eng = @latticelog.Engine::new()
    try {
      eng.load_program(prog)
      ignore(eng.load_json_str_shred(sbom, spec))
      b.keep(eng.run().total_facts())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B5-rowview: 1,000-row typed query via RowView/FromRow" (b : @bench.T) {
  let eng = @latticelog.Engine::new()
  try {
    eng.load_program(
      "rel Audit(small_id: Int, big_id: Int, tag: Str, score: Float).",
    )
    for i = 0; i < 1000; i = i + 1 {
      ignore(
        eng.add_fact("Audit", [
          Int(i.to_int64()),
          Int(9_007_199_254_740_993L + i.to_int64()),
          Str("svc_\{i}"),
          Float(i.to_double() * 0.25),
        ]),
      )
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    try {
      let rows : Array[BenchRowFast] = eng.query_typed_rows("Audit")
      b.keep(rows.length())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B5-query-typed: 1,000-row typed query via JSON query_typed" (b : @bench.T) {
  let eng = @latticelog.Engine::new()
  try {
    eng.load_program(
      "rel Audit(small_id: Int, big_id: Int, tag: Str, score: Float).",
    )
    for i = 0; i < 1000; i = i + 1 {
      ignore(
        eng.add_fact("Audit", [
          Int(i.to_int64()),
          Int(9_007_199_254_740_993L + i.to_int64()),
          Str("svc_\{i}"),
          Float(i.to_double() * 0.25),
        ]),
      )
    }
  } catch {
    e => abort(e.format_diagnostic())
  }
  let encs : Map[String, @latticelog.JsonIntEncoding] = Map([])
  encs["small_id"] = AsNumber
  b.bench(() => {
    try {
      let rows : Array[BenchRowJson] = eng.query_typed(
        "Audit",
        int_encoding=AsString,
        col_encodings=encs,
      )
      b.keep(rows.length())
    } catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
fn build_b7_guarded_interval_program(vars : Int32) -> String {
  let buf = StringBuilder()
  buf.write_string("rel Guard(v: Int, cap: Int).\n")
  buf.write_string("rel Next(u: Int, v: Int).\n")
  buf.write_string("lat Range(v: Int; iv_val: Interval).\n")
  for i = 0; i < vars; i = i + 1 {
    let cap = 20 + i * 3
    buf.write_string("Guard(\{i}, \{cap}).\n")
    if i + 1 < vars {
      buf.write_string("Next(\{i}, \{i + 1}).\n")
    }
  }
  buf.write_string("Range(0; iv(0, 0)).\n")
  buf.write_string(
    "Range(v; iv_add(iv_meet(r, iv_le(c)), iv(1, 1))) :- Range(v; r), Guard(v, c).\n",
  )
  buf.write_string(
    "Range(dst; iv_meet(r, iv_le(c))) :- Next(src, dst), Range(src; r), Guard(dst, c).\n",
  )
  buf.to_string()
}

///|
test "B7-widen-only: 50-var guarded interval analysis (narrow_iterations=0)" (
  b : @bench.T,
) {
  let prog = build_b7_guarded_interval_program(50)
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=3, narrow_iterations=0),
  )
  eng.load_program(prog) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().widening_applied()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B7-narrow: 50-var guarded interval analysis (narrow_iterations=4)" (
  b : @bench.T,
) {
  let prog = build_b7_guarded_interval_program(50)
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=3, narrow_iterations=4),
  )
  eng.load_program(prog) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().narrowing_applied()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}

///|
test "B7-thresh-narrow: 50-var guarded interval (thresholds + narrow_iterations=4)" (
  b : @bench.T,
) {
  let prog = build_b7_guarded_interval_program(50)
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(
      widen_delay=3,
      narrow_iterations=4,
      widen_thresholds=[0L, 16L, 64L, 256L],
    ),
  )
  eng.load_program(prog) catch {
    e => abort(e.format_diagnostic())
  }
  b.bench(() => {
    eng.clear_derived()
    b.keep(eng.run().narrowing_applied()) catch {
      e => abort(e.format_diagnostic())
    }
  })
}
