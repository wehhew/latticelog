///|
/// Dogfooding CI self-audit gate powered by `wehhew/latticelog`.
///
/// Consumes structured JSON facts via `Engine::load_json_str_rows` with
/// `enable_provenance=true`, enforces 9 zero-false-positive BLOCKING invariants
/// with full `explain()` causal Proof DAGs, and computes ADVISORY health metrics.

///|
/// Declarative Lattice Datalog rule set covering all 4 CI self-audit families:
/// 1. Package dependencies & publish manifest purity (BLOCKING)
/// 2. Kernel module layering & file cycle guardrails (BLOCKING)
/// 3. Bilingual docs site & mooncakes.io link graph (BLOCKING + ADVISORY)
/// 4. Engineering health dashboard metrics (ADVISORY)
const AUDIT_RULES_DSL : String =
  #|// =========================================================================
  #|// Input EDB Relations (populated via Engine::load_json_str_rows)
  #|// =========================================================================
  #|rel ProdPkg(pkg: Str).
  #|rel PkgDep(src: Str, dst: Str, scope: Str).
  #|rel PublishFile(path: Str).
  #|
  #|rel ProdFile(file: Str, rank: Int, total_lines: Int).
  #|rel FnDef(fn_name: Str, file: Str, is_pub: Bool, fn_lines: Int).
  #|rel FnCall(caller: Str, callee: Str).
  #|rel AbortGuard(fn_name: Str).
  #|
  #|rel DocPage(path: Str, lang: Str, slug: Str).
  #|rel DocHome(path: Str).
  #|rel DocEntry(path: Str, source: Str).
  #|rel DocLink(src: Str, raw_target: Str, resolved_target: Str, target_exists: Bool).
  #|rel PkgReadme(path: Str).
  #|
  #|// =========================================================================
  #|// Declarative Policy Facts (appear as EdbFact leaves in explain() DAGs)
  #|// =========================================================================
  #|rel ForbiddenCoreProd(prefix: Str).
  #|ForbiddenCoreProd("moonbitlang/core/bigint").
  #|ForbiddenCoreProd("moonbitlang/core/bench").
  #|ForbiddenCoreProd("moonbitlang/core/quickcheck").
  #|
  #|rel ForbiddenPublishPrefix(prefix: Str, reason: Str).
  #|ForbiddenPublishPrefix("_build/", "build_artifact").
  #|ForbiddenPublishPrefix("target/", "build_artifact").
  #|ForbiddenPublishPrefix(".mooncakes/", "build_artifact").
  #|ForbiddenPublishPrefix("docs/", "out_of_package_dir").
  #|ForbiddenPublishPrefix("tools/", "out_of_package_dir").
  #|ForbiddenPublishPrefix("tests/", "out_of_package_dir").
  #|ForbiddenPublishPrefix("scripts/", "out_of_package_dir").
  #|ForbiddenPublishPrefix(".github/", "out_of_package_dir").
  #|ForbiddenPublishPrefix("../", "parent_escape").
  #|ForbiddenPublishPrefix(".env", "secret_env_file").
  #|
  #|rel ForbiddenPublishSubstr(sub: Str, reason: Str).
  #|ForbiddenPublishSubstr("/_build/", "build_artifact").
  #|ForbiddenPublishSubstr("/target/", "build_artifact").
  #|ForbiddenPublishSubstr("/.mooncakes/", "build_artifact").
  #|ForbiddenPublishSubstr("/../", "parent_escape").
  #|ForbiddenPublishSubstr(".wasm", "binary_artifact").
  #|ForbiddenPublishSubstr(".exe", "binary_artifact").
  #|ForbiddenPublishSubstr(".zip", "archive_artifact").
  #|
  #|rel AllowedLayerException(src: Str, dst: Str, reason: Str).
  #|AllowedLayerException("provenance.mbt", "json_bridge.mbt", "export_proof_dag_json reuses encode_value_json").
  #|
  #|rel AllowedFileCycle(a: Str, b: Str, reason: Str).
  #|AllowedFileCycle("index.mbt", "table.mbt", "Table stores FlatHashIndex and FlatHashIndex probes Table").
  #|AllowedFileCycle("engine.mbt", "provenance.mbt", "Engine writes and exports ProofArena").
  #|AllowedFileCycle("engine.mbt", "json_bridge.mbt", "Engine JSON bridge methods live in json_bridge.mbt").
  #|AllowedFileCycle("json_bridge.mbt", "provenance.mbt", "3-cycle via engine -> provenance -> json_bridge -> engine").
  #|
  #|// =========================================================================
  #|// Group 1: Package Dependencies & Publish Purity (BLOCKING)
  #|// =========================================================================
  #|rel ProdDepReach(src: Str, dst: Str).
  #|ProdDepReach(src, dst) :- ProdPkg(src), PkgDep(src, dst, "prod").
  #|ProdDepReach(src, z) :- ProdDepReach(src, mid), PkgDep(mid, z, "prod").
  #|
  #|rel BlockedCoreDep(dep: Str).
  #|BlockedCoreDep(d) :- ProdDepReach(_, d), ForbiddenCoreProd(pre), str_starts_with(d, pre).
  #|
  #|rel AllowedProdDep(dep: Str).
  #|AllowedProdDep(d) :- ProdDepReach(_, d), str_starts_with(d, "moonbitlang/core/"), not BlockedCoreDep(d).
  #|AllowedProdDep(d) :- ProdDepReach(_, d), d == "moonbitlang/core".
  #|AllowedProdDep(d) :- ProdPkg(d).
  #|
  #|rel ForbiddenProdDep(src: Str, dst: Str).
  #|ForbiddenProdDep(src, dst) :- ProdDepReach(src, dst), not AllowedProdDep(dst).
  #|
  #|rel LatticePurityViolation(dst: Str).
  #|LatticePurityViolation(dst) :- ProdDepReach("wehhew/latticelog/lattice", dst), dst == "wehhew/latticelog".
  #|LatticePurityViolation(dst) :-
  #|  ProdDepReach("wehhew/latticelog/lattice", dst),
  #|  str_starts_with(dst, "wehhew/latticelog/"),
  #|  dst != "wehhew/latticelog/lattice".
  #|
  #|rel PublishManifestViolation(path: Str, reason: Str).
  #|PublishManifestViolation(p, r) :- PublishFile(p), ForbiddenPublishPrefix(pre, r), str_starts_with(p, pre).
  #|PublishManifestViolation(p, r) :- PublishFile(p), ForbiddenPublishSubstr(sub, r), str_contains(p, sub).
  #|
  #|// =========================================================================
  #|// Group 2: Kernel Module Layering & Cycle Guardrails (BLOCKING)
  #|// =========================================================================
  #|rel FileDep(src: Str, dst: Str).
  #|FileDep(sf, df) :- FnCall(caller, callee), FnDef(caller, sf, _, _), FnDef(callee, df, _, _), sf != df.
  #|
  #|rel UnexpectedLayerViolation(src: Str, dst: Str, src_rank: Int, dst_rank: Int).
  #|UnexpectedLayerViolation(sf, df, sr, dr) :-
  #|  FileDep(sf, df),
  #|  ProdFile(sf, sr, _),
  #|  ProdFile(df, dr, _),
  #|  sr < dr,
  #|  not AllowedLayerException(sf, df, _).
  #|
  #|lat FileDist(src: Str, dst: Str; hops: Min<Int>).
  #|FileDist(s, d; 1) :- FileDep(s, d).
  #|FileDist(s, z; h + 1) :- FileDist(s, m; h), FileDep(m, z).
  #|
  #|rel FileMutualCycle(a: Str, b: Str, ab_hops: Int, ba_hops: Int).
  #|FileMutualCycle(a, b, h1, h2) :- FileDist(a, b; h1), FileDist(b, a; h2), a < b.
  #|
  #|rel UnexpectedFileCycle(a: Str, b: Str, ab_hops: Int, ba_hops: Int).
  #|UnexpectedFileCycle(a, b, h1, h2) :- FileMutualCycle(a, b, h1, h2), not AllowedFileCycle(a, b, _).
  #|
  #|// =========================================================================
  #|// Group 3: Docs Site & mooncakes.io Link Graph (BLOCKING + ADVISORY)
  #|// =========================================================================
  #|rel BrokenDocLink(src: Str, raw_target: Str, resolved_target: Str).
  #|BrokenDocLink(src, raw, res) :- DocLink(src, raw, res, false).
  #|
  #|rel DocReach(path: Str).
  #|DocReach(p) :- DocEntry(p, _).
  #|DocReach(p) :- DocHome(p).
  #|DocReach(dst) :- DocReach(src), DocLink(src, _, dst, true), DocPage(dst, _, _).
  #|
  #|rel OrphanDoc(path: Str).
  #|OrphanDoc(p) :- DocPage(p, _, _), not DocReach(p).
  #|
  #|rel BrokenPackageReadmeLink(src: Str, raw_target: Str, resolved_target: Str).
  #|BrokenPackageReadmeLink(src, raw, res) :-
  #|  PkgReadme(src),
  #|  DocLink(src, raw, res, _),
  #|  !str_starts_with(res, "datalog/").
  #|
  #|rel HasLangSlug(lang: Str, slug: Str).
  #|HasLangSlug(lang, slug) :- DocPage(_, lang, slug).
  #|
  #|rel BilingualDrift(path: Str, missing_lang: Str).
  #|BilingualDrift(path, "zh") :- DocPage(path, "en", slug), not HasLangSlug("zh", slug).
  #|BilingualDrift(path, "en") :- DocPage(path, "zh", slug), not HasLangSlug("en", slug).
  #|
  #|lat DocDepth(path: Str; hops: Min<Int>).
  #|DocDepth(p; 0) :- DocHome(p).
  #|DocDepth(p; 1) :- DocEntry(p, "mkdocs_nav").
  #|DocDepth(dst; d + 1) :- DocDepth(src; d), DocLink(src, _, dst, true), DocPage(dst, _, _).
  #|
  #|// =========================================================================
  #|// Group 4: Engineering Health Dashboard (ADVISORY)
  #|// =========================================================================
  #|rel FileHasFn(file: Str).
  #|FileHasFn(f) :- FnDef(_, f, _, _).
  #|
  #|rel FileFnStats(file: Str, fn_count: Int, fn_lines: Int, max_fn_lines: Int).
  #|FileFnStats(f, c, s, mx) :-
  #|  ProdFile(f, _, _),
  #|  FileHasFn(f),
  #|  let c = agg count() over FnDef(_, f, _, _),
  #|  let s = agg sum(ln) over FnDef(_, f, _, ln),
  #|  let mx = agg max(ln) over FnDef(_, f, _, ln).
  #|FileFnStats(f, 0, 0, 0) :- ProdFile(f, _, _), not FileHasFn(f).
  #|
  #|rel FileStats(file: Str, rank: Int, total_lines: Int, fn_count: Int, fn_lines: Int, max_fn_lines: Int).
  #|FileStats(f, r, tl, c, s, mx) :- ProdFile(f, r, tl), FileFnStats(f, c, s, mx).
  #|
  #|rel FnOutEdge(caller: Str, callee: Str).
  #|FnOutEdge(c, t) :- FnCall(c, t), c != t.
  #|
  #|rel FnFanOut(fn_name: Str, file: Str, out_deg: Int).
  #|FnFanOut(f, file, d) :- FnDef(f, file, _, _), let d = agg count() over FnOutEdge(f, _), d > 0.
  #|
  #|lat ReachAbort(fn_name: Str; hops: Min<Int>).
  #|ReachAbort(f; 0) :- AbortGuard(f).
  #|ReachAbort(caller; h + 1) :- FnCall(caller, callee), ReachAbort(callee; h).
  #|
  #|rel PubCanAbort(fn_name: Str, file: Str, hops: Int).
  #|PubCanAbort(f, file, h) :- FnDef(f, file, true, _), ReachAbort(f; h).

///|
/// Returns the raw Lattice Datalog rule program used by the CI self-audit gate.
pub fn audit_rules_dsl() -> String {
  AUDIT_RULES_DSL
}

///|
/// Statically validates `AUDIT_RULES_DSL` via `@latticelog.validate_program`.
pub fn validate_audit_rules() -> @latticelog.PlanSummary raise @latticelog.DatalogError {
  @latticelog.validate_program(AUDIT_RULES_DSL)
}

///|
/// Returns the underlying `wehhew/latticelog` version string.
#export_name("audit_engine_version")
pub fn audit_engine_version() -> String {
  @latticelog.version()
}

///|
fn make_datalog_err_json(e : @latticelog.DatalogError) -> String {
  let err_obj : Map[String, Json] = Map([])
  err_obj["code"] = Json::string(e.code())
  err_obj["message"] = Json::string(e.message())
  err_obj["diagnostic"] = Json::string(e.format_diagnostic())
  match e.hint() {
    Some(h) => err_obj["hint"] = Json::string(h)
    None => ()
  }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(false)
  out["passed"] = Json::boolean(false)
  out["error"] = Json::object(err_obj)
  Json::object(out).stringify()
}

///|
fn make_parse_err_json(msg : String) -> String {
  let err_obj : Map[String, Json] = Map([])
  err_obj["code"] = Json::string("E013")
  err_obj["message"] = Json::string(msg)
  err_obj["diagnostic"] = Json::string("error[E013]: \{msg}")
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(false)
  out["passed"] = Json::boolean(false)
  out["error"] = Json::object(err_obj)
  Json::object(out).stringify()
}

///|
fn stats_to_json(st : @latticelog.RunStats) -> Json {
  let m : Map[String, Json] = Map([])
  m["iterations"] = Json::number(st.iterations().to_double())
  m["strata_evaluated"] = Json::number(st.strata_evaluated().to_double())
  m["total_facts"] = Json::number(st.total_facts().to_double())
  m["proof_nodes"] = Json::number(st.proof_nodes().to_double())
  m["arena_cells"] = Json::number(st.arena_cells().to_double())
  m["index_entries"] = Json::number(st.index_entries().to_double())
  m["string_bytes"] = Json::number(st.string_bytes().to_double())
  m["widening_applied"] = Json::number(st.widening_applied().to_double())
  m["narrowing_applied"] = Json::number(st.narrowing_applied().to_double())
  Json::object(m)
}

///|
fn opt_bound_str(x : Int64?, neg_inf : Bool) -> String {
  match x {
    Some(v) => v.to_string()
    None => if neg_inf { "-inf" } else { "+inf" }
  }
}

///|
fn value_to_simple_json(v : @latticelog.Value) -> Json {
  match v {
    Int(i) => Json::number(i.to_double())
    Float(d) => Json::number(d)
    Bool(b) => Json::boolean(b)
    Str(s) => Json::string(s)
    Set(elems) => Json::array(elems.map(value_to_simple_json))
    IntervalEmpty => Json::string("IntervalEmpty")
    Interval(lo~, hi~) =>
      Json::string(
        "[\{opt_bound_str(lo, true)}, \{opt_bound_str(hi, false)}]",
      )
    Top => Json::string("Top")
    Custom(tag~, ..) => Json::string("Custom(\{tag})")
  }
}

///|
fn collect_blocking_with_proofs(
  eng : @latticelog.Engine,
  group : String,
  rel_name : String,
  col_names : Array[String],
  out : Array[Json],
) -> Unit raise @latticelog.DatalogError {
  eng.query_rows(rel_name, rv => {
    let vals = rv.to_values()
    let row_obj : Map[String, Json] = Map([])
    let n = col_names.length()
    for i = 0; i < n; i = i + 1 {
      row_obj[col_names[i]] = value_to_simple_json(vals[i])
    }
    let proof_json = match eng.explain(rel_name, vals) {
      Some(dag) => dag
      None => Json::null()
    }
    let item : Map[String, Json] = Map([])
    item["group"] = Json::string(group)
    item["relation"] = Json::string(rel_name)
    item["row"] = Json::object(row_obj)
    item["proof"] = proof_json
    out.push(Json::object(item))
  })
}

///|
/// Runs the full 4-group self-audit over structured JSON facts and returns a
/// JSON report containing blocking violations (each with its `explain()` DAG),
/// advisory dashboard tables, plan summary, and `RunStats`.
#export_name("run_ci_audit")
pub fn run_ci_audit(facts_json_str : String) -> String {
  let root_json = try {
    @json.parse(facts_json_str, preserve_number_repr=true)
  } catch {
    e => return make_parse_err_json("failed to parse audit facts JSON: \{e}")
  }
  let tables = match root_json {
    Object(m) => m
    _ => return make_parse_err_json("audit facts root must be a JSON object")
  }

  let input_rels : Array[String] = [
    "ProdPkg",
    "PkgDep",
    "PublishFile",
    "ProdFile",
    "FnDef",
    "FnCall",
    "AbortGuard",
    "DocPage",
    "DocHome",
    "DocEntry",
    "DocLink",
    "PkgReadme",
  ]

  try {
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(enable_provenance=true),
    )
    eng.load_program(AUDIT_RULES_DSL)

    for rel in input_rels {
      match tables.get(rel) {
        Some(rows_json) =>
          ignore(
            eng.load_json_str_rows(
              rel,
              rows_json.stringify(),
              strict_keys=true,
            ),
          )
        None => ()
      }
    }

    let stats = eng.run()
    let plan = eng.explain_plan()

    let blocking : Array[Json] = []
    let blocking_specs : Array[(String, String, Array[String])] = [
      ("pkg_purity", "ForbiddenProdDep", ["src", "dst"]),
      ("pkg_purity", "LatticePurityViolation", ["dst"]),
      ("pkg_purity", "PublishManifestViolation", ["path", "reason"]),
      (
        "layer_cycles",
        "UnexpectedLayerViolation",
        ["src", "dst", "src_rank", "dst_rank"],
      ),
      (
        "layer_cycles",
        "UnexpectedFileCycle",
        ["a", "b", "ab_hops", "ba_hops"],
      ),
      ("docs_links", "BrokenDocLink", ["src", "raw_target", "resolved_target"]),
      ("docs_links", "OrphanDoc", ["path"]),
      (
        "docs_links",
        "BrokenPackageReadmeLink",
        ["src", "raw_target", "resolved_target"],
      ),
      ("docs_links", "BilingualDrift", ["path", "missing_lang"]),
    ]

    for spec in blocking_specs {
      collect_blocking_with_proofs(eng, spec.0, spec.1, spec.2, blocking)
    }

    let advisory : Map[String, Json] = Map([])
    advisory["doc_depth"] = eng.query_json("DocDepth", int_encoding=AsNumber)
    advisory["file_stats"] = eng.query_json("FileStats", int_encoding=AsNumber)
    advisory["fn_fan_out"] = eng.query_json("FnFanOut", int_encoding=AsNumber)
    advisory["pub_can_abort"] = eng.query_json(
      "PubCanAbort",
      int_encoding=AsNumber,
    )
    advisory["known_cycles"] = eng.query_json(
      "FileMutualCycle",
      int_encoding=AsNumber,
    )

    let plan_obj : Map[String, Json] = Map([])
    plan_obj["relations"] = Json::number(plan.relations.length().to_double())
    plan_obj["strata"] = Json::number(plan.strata.length().to_double())
    plan_obj["rules"] = Json::number(plan.rule_count.to_double())
    plan_obj["indexes"] = Json::number(plan.indexes.length().to_double())

    let out : Map[String, Json] = Map([])
    out["ok"] = Json::boolean(true)
    out["passed"] = Json::boolean(blocking.length() == 0)
    out["engine_version"] = Json::string(@latticelog.version())
    out["plan"] = Json::object(plan_obj)
    out["stats"] = stats_to_json(stats)
    out["blocking_count"] = Json::number(blocking.length().to_double())
    out["blocking"] = Json::array(blocking)
    out["advisory"] = Json::object(advisory)
    Json::object(out).stringify()
  } catch {
    e => make_datalog_err_json(e)
  }
}
