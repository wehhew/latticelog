///|
fn parse_j(s : String) -> Json {
  try! @json.parse(s)
}

///|
fn parse_report(raw : String) -> Map[String, Json] raise Error {
  let j = @json.parse(raw)
  match j {
    Object(m) => m
    _ => fail("expected report JSON object")
  }
}

///|
fn get_blocking_items(report : Map[String, Json]) -> Array[Json] raise Error {
  match report.get("blocking") {
    Some(Array(xs)) => xs
    _ => fail("missing blocking array in report")
  }
}

///|
fn assert_has_violation_with_proof(
  report : Map[String, Json],
  expected_rel : String,
  require_negation? : Bool = false,
) -> Unit raise Error {
  assert_eq(report.get("ok"), Some(Json::boolean(true)))
  assert_eq(report.get("passed"), Some(Json::boolean(false)))
  let items = get_blocking_items(report)
  let mut found = false
  for item in items {
    match item {
      Object(m) =>
        if m.get("relation") == Some(Json::string(expected_rel)) {
          found = true
          match m.get("proof") {
            Some(Object(dag)) => {
              assert_eq(dag.get("version"), Some(Json::number(1.0)))
              match dag.get("nodes") {
                Some(Object(nodes)) => {
                  assert_true(nodes.length() > 0)
                  if require_negation {
                    let mut has_neg = false
                    for _, nv in nodes {
                      match nv {
                        Object(nm) =>
                          if nm.get("type") ==
                            Some(Json::string("NegatedAbsence")) {
                            has_neg = true
                          }
                        _ => ()
                      }
                    }
                    assert_true(has_neg)
                  }
                }
                _ => fail("proof DAG missing nodes object for \{expected_rel}")
              }
            }
            _ => fail("violation \{expected_rel} missing explain() proof DAG")
          }
        }
      _ => ()
    }
  }
  assert_true(found)
}

///|
fn base_clean_facts() -> Map[String, Json] {
  let m : Map[String, Json] = Map([])
  m["ProdPkg"] = parse_j(
    (
      #|[{"pkg":"wehhew/latticelog"},{"pkg":"wehhew/latticelog/lattice"}]
    ),
  )
  m["PkgDep"] = parse_j(
    (
      #|[
      #|  {"src":"wehhew/latticelog","dst":"moonbitlang/core/builtin","scope":"prod"},
      #|  {"src":"wehhew/latticelog","dst":"moonbitlang/core/json","scope":"prod"},
      #|  {"src":"wehhew/latticelog","dst":"moonbitlang/core/bigint","scope":"wbtest"},
      #|  {"src":"wehhew/latticelog/lattice","dst":"moonbitlang/core/builtin","scope":"prod"}
      #|]
    ),
  )
  m["PublishFile"] = parse_j(
    (
      #|[
      #|  {"path":"LICENSE"},
      #|  {"path":"README.md"},
      #|  {"path":"moon.mod"},
      #|  {"path":"moon.pkg"},
      #|  {"path":"engine.mbt"},
      #|  {"path":"lattice/README.md"},
      #|  {"path":"lattice/builtins.mbt"}
      #|]
    ),
  )
  m["ProdFile"] = parse_j(
    (
      #|[
      #|  {"file":"error.mbt","rank":0,"total_lines":400},
      #|  {"file":"arith.mbt","rank":1,"total_lines":380},
      #|  {"file":"value.mbt","rank":2,"total_lines":1800},
      #|  {"file":"json_codec.mbt","rank":3,"total_lines":900},
      #|  {"file":"table.mbt","rank":5,"total_lines":990},
      #|  {"file":"index.mbt","rank":5,"total_lines":339},
      #|  {"file":"provenance.mbt","rank":7,"total_lines":648},
      #|  {"file":"engine.mbt","rank":8,"total_lines":1200},
      #|  {"file":"json_rows.mbt","rank":10,"total_lines":450},
      #|  {"file":"extends.mbt","rank":11,"total_lines":41}
      #|]
    ),
  )
  m["FnDef"] = parse_j(
    (
      #|[
      #|  {"fn_name":"DatalogError::engine_aborted","file":"error.mbt","is_pub":true,"fn_lines":8},
      #|  {"fn_name":"checked_add_i64","file":"arith.mbt","is_pub":false,"fn_lines":20},
      #|  {"fn_name":"ValTable::materialize","file":"value.mbt","is_pub":false,"fn_lines":40},
      #|  {"fn_name":"Table::clear_release","file":"table.mbt","is_pub":false,"fn_lines":15},
      #|  {"fn_name":"FlatHashIndex::clear_release","file":"index.mbt","is_pub":false,"fn_lines":12},
      #|  {"fn_name":"export_proof_dag_json","file":"provenance.mbt","is_pub":false,"fn_lines":80},
      #|  {"fn_name":"Engine::ensure_not_aborted","file":"engine.mbt","is_pub":false,"fn_lines":5},
      #|  {"fn_name":"Engine::run","file":"engine.mbt","is_pub":true,"fn_lines":120},
      #|  {"fn_name":"encode_value_json","file":"json_codec.mbt","is_pub":false,"fn_lines":60},
      #|  {"fn_name":"Engine::load_json_rows","file":"json_rows.mbt","is_pub":true,"fn_lines":50}
      #|]
    ),
  )
  m["FnCall"] = parse_j(
    (
      #|[
      #|  {"caller":"checked_add_i64","callee":"DatalogError::engine_aborted"},
      #|  {"caller":"Table::clear_release","callee":"FlatHashIndex::clear_release"},
      #|  {"caller":"FlatHashIndex::clear_release","callee":"Table::clear_release"},
      #|  {"caller":"Engine::ensure_not_aborted","callee":"DatalogError::engine_aborted"},
      #|  {"caller":"Engine::run","callee":"Engine::ensure_not_aborted"},
      #|  {"caller":"Engine::run","callee":"export_proof_dag_json"},
      #|  {"caller":"export_proof_dag_json","callee":"encode_value_json"},
      #|  {"caller":"export_proof_dag_json","callee":"ValTable::materialize"},
      #|  {"caller":"Engine::load_json_rows","callee":"Engine::ensure_not_aborted"}
      #|]
    ),
  )
  m["AbortGuard"] = parse_j(
    (
      #|[{"fn_name":"Engine::ensure_not_aborted"},{"fn_name":"DatalogError::engine_aborted"}]
    ),
  )
  m["DocPage"] = parse_j(
    (
      #|[
      #|  {"path":"README.md","lang":"en","slug":"index"},
      #|  {"path":"README.zh-CN.md","lang":"zh","slug":"index"},
      #|  {"path":"docs/01-getting-started.md","lang":"en","slug":"guide:01-getting-started.md"},
      #|  {"path":"docs/zh/01-getting-started.md","lang":"zh","slug":"guide:01-getting-started.md"},
      #|  {"path":"datalog/README.md","lang":"en","slug":"datalog-reference"},
      #|  {"path":"docs/zh/datalog-reference.md","lang":"zh","slug":"datalog-reference"}
      #|]
    ),
  )
  m["DocHome"] = parse_j(
    (
      #|[{"path":"README.md"},{"path":"README.zh-CN.md"}]
    ),
  )
  m["DocEntry"] = parse_j(
    (
      #|[
      #|  {"path":"README.md","source":"mkdocs_nav"},
      #|  {"path":"README.zh-CN.md","source":"mkdocs_nav"},
      #|  {"path":"docs/01-getting-started.md","source":"mkdocs_nav"},
      #|  {"path":"docs/zh/01-getting-started.md","source":"mkdocs_nav"},
      #|  {"path":"datalog/README.md","source":"mkdocs_nav"},
      #|  {"path":"docs/zh/datalog-reference.md","source":"mkdocs_nav"}
      #|]
    ),
  )
  m["DocLink"] = parse_j(
    (
      #|[
      #|  {"src":"README.md","raw_target":"docs/01-getting-started.md","resolved_target":"docs/01-getting-started.md","target_exists":true},
      #|  {"src":"README.zh-CN.md","raw_target":"docs/zh/01-getting-started.md","resolved_target":"docs/zh/01-getting-started.md","target_exists":true},
      #|  {"src":"datalog/README.md","raw_target":"LICENSE","resolved_target":"datalog/LICENSE","target_exists":true}
      #|]
    ),
  )
  m["PkgReadme"] = parse_j(
    (
      #|[{"path":"datalog/README.md"},{"path":"datalog/lattice/README.md"}]
    ),
  )
  m
}

///|
test "validate_program succeeds on AUDIT_RULES_DSL" {
  let summary = @ci_audit.validate_audit_rules()
  let direct = @latticelog.validate_program(@ci_audit.audit_rules_dsl())
  assert_eq(summary, direct)
  assert_true(summary.rule_count >= 25)
  assert_true(summary.strata.length() >= 4)
  assert_true(@ci_audit.audit_engine_version().length() > 0)
}

///|
test "clean baseline passes with zero blocking violations and populates advisory tables" {
  let raw = @ci_audit.run_ci_audit(Json::object(base_clean_facts()).stringify())
  let rep = parse_report(raw)
  assert_eq(rep.get("ok"), Some(Json::boolean(true)))
  assert_eq(rep.get("passed"), Some(Json::boolean(true)))
  assert_eq(rep.get("blocking_count"), Some(Json::number(0.0)))

  match rep.get("advisory") {
    Some(Object(adv)) => {
      // Verify 0-fn file extends.mbt still appears in FileStats (no empty-group Skip drop)
      match adv.get("file_stats") {
        Some(Array(fs)) => assert_eq(fs.length(), 10)
        _ => fail("expected file_stats array")
      }
      match adv.get("pub_can_abort") {
        Some(Array(pa)) => assert_true(pa.length() >= 3)
        _ => fail("expected pub_can_abort array")
      }
      match adv.get("doc_depth") {
        Some(Array(dd)) => assert_eq(dd.length(), 6)
        _ => fail("expected doc_depth array")
      }
      // Whitelisted core cycle (index.mbt <-> table.mbt) is visible in advisory.known_cycles
      match adv.get("known_cycles") {
        Some(Array(kc)) => assert_eq(kc.length(), 1)
        _ => fail("expected known_cycles array")
      }
    }
    _ => fail("missing advisory object")
  }
}

///|
test "negative: ForbiddenProdDep blocks third-party and transitive bigint prod deps with proof" {
  let facts = base_clean_facts()
  facts["PkgDep"] = parse_j(
    (
      #|[
      #|  {"src":"wehhew/latticelog","dst":"moonbitlang/core/builtin","scope":"prod"},
      #|  {"src":"wehhew/latticelog","dst":"evil/thirdparty","scope":"prod"},
      #|  {"src":"wehhew/latticelog","dst":"wehhew/latticelog/lattice","scope":"prod"},
      #|  {"src":"wehhew/latticelog/lattice","dst":"moonbitlang/core/bigint","scope":"prod"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(
    rep,
    "ForbiddenProdDep",
    require_negation=true,
  )
  assert_true(get_blocking_items(rep).length() >= 3)
}

///|
test "negative: LatticePurityViolation blocks lattice depending on root package with proof" {
  let facts = base_clean_facts()
  facts["PkgDep"] = parse_j(
    (
      #|[
      #|  {"src":"wehhew/latticelog/lattice","dst":"wehhew/latticelog","scope":"prod"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(rep, "LatticePurityViolation")
}

///|
test "negative: PublishManifestViolation blocks _build, docs, tools, tests with proof" {
  let facts = base_clean_facts()
  facts["PublishFile"] = parse_j(
    (
      #|[
      #|  {"path":"README.md"},
      #|  {"path":"_build/js/debug/foo.js"},
      #|  {"path":"docs/01-getting-started.md"},
      #|  {"path":"tools/ci_audit/audit.mbt"},
      #|  {"path":"tests/test_ci_self_audit.py"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(rep, "PublishManifestViolation")
  assert_eq(get_blocking_items(rep).length(), 4)
}

///|
test "negative: UnexpectedLayerViolation blocks non-whitelisted reverse dependency with proof" {
  let facts = base_clean_facts()
  facts["FnCall"] = parse_j(
    (
      #|[
      #|  {"caller":"checked_add_i64","callee":"Engine::run"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(
    rep,
    "UnexpectedLayerViolation",
    require_negation=true,
  )
}

///|
test "negative: UnexpectedFileCycle blocks new base-file cycle with proof" {
  let facts = base_clean_facts()
  facts["FnCall"] = parse_j(
    (
      #|[
      #|  {"caller":"checked_add_i64","callee":"ValTable::materialize"},
      #|  {"caller":"ValTable::materialize","callee":"checked_add_i64"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(
    rep,
    "UnexpectedFileCycle",
    require_negation=true,
  )
}

///|
test "negative: BrokenDocLink blocks missing relative markdown target with proof" {
  let facts = base_clean_facts()
  facts["DocLink"] = parse_j(
    (
      #|[
      #|  {"src":"README.md","raw_target":"docs/missing-page.md","resolved_target":"docs/missing-page.md","target_exists":false}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(rep, "BrokenDocLink")
}

///|
test "negative: OrphanDoc blocks unreachable page with NegatedAbsence proof" {
  let facts = base_clean_facts()
  facts["DocPage"] = parse_j(
    (
      #|[
      #|  {"path":"README.md","lang":"en","slug":"index"},
      #|  {"path":"README.zh-CN.md","lang":"zh","slug":"index"},
      #|  {"path":"docs/99-orphan.md","lang":"en","slug":"guide:99-orphan.md"},
      #|  {"path":"docs/zh/99-orphan.md","lang":"zh","slug":"guide:99-orphan.md"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(rep, "OrphanDoc", require_negation=true)
}

///|
test "negative: BrokenPackageReadmeLink blocks datalog README escaping package dir with proof" {
  let facts = base_clean_facts()
  facts["DocLink"] = parse_j(
    (
      #|[
      #|  {"src":"datalog/README.md","raw_target":"../docs/01-getting-started.md","resolved_target":"docs/01-getting-started.md","target_exists":true}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(rep, "BrokenPackageReadmeLink")
}

///|
test "negative: BilingualDrift blocks unpaired EN or ZH docs with NegatedAbsence proof" {
  let facts = base_clean_facts()
  facts["DocPage"] = parse_j(
    (
      #|[
      #|  {"path":"README.md","lang":"en","slug":"index"},
      #|  {"path":"README.zh-CN.md","lang":"zh","slug":"index"},
      #|  {"path":"docs/07-only-en.md","lang":"en","slug":"guide:07-only-en.md"},
      #|  {"path":"docs/zh/08-only-zh.md","lang":"zh","slug":"guide:08-only-zh.md"}
      #|]
    ),
  )
  facts["DocEntry"] = parse_j(
    (
      #|[
      #|  {"path":"README.md","source":"mkdocs_nav"},
      #|  {"path":"README.zh-CN.md","source":"mkdocs_nav"},
      #|  {"path":"docs/07-only-en.md","source":"mkdocs_nav"},
      #|  {"path":"docs/zh/08-only-zh.md","source":"mkdocs_nav"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(rep, "BilingualDrift", require_negation=true)
  assert_eq(get_blocking_items(rep).length(), 2)
}

///|
test "negative: removed json_bridge.mbt exemption blocks stale provenance -> json_bridge upward edge" {
  let facts = base_clean_facts()
  facts["ProdFile"] = parse_j(
    (
      #|[
      #|  {"file":"provenance.mbt","rank":7,"total_lines":648},
      #|  {"file":"json_bridge.mbt","rank":10,"total_lines":500}
      #|]
    ),
  )
  facts["FnDef"] = parse_j(
    (
      #|[
      #|  {"fn_name":"export_proof_dag_json","file":"provenance.mbt","is_pub":false,"fn_lines":80},
      #|  {"fn_name":"legacy_encode","file":"json_bridge.mbt","is_pub":false,"fn_lines":40}
      #|]
    ),
  )
  facts["FnCall"] = parse_j(
    (
      #|[
      #|  {"caller":"export_proof_dag_json","callee":"legacy_encode"}
      #|]
    ),
  )
  let rep = parse_report(@ci_audit.run_ci_audit(Json::object(facts).stringify()))
  assert_has_violation_with_proof(
    rep,
    "UnexpectedLayerViolation",
    require_negation=true,
  )
}
