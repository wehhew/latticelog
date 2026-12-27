///|
/// Standalone pure-MoonBit offline Kubernetes YAML RBAC auditor.
///
/// Pipeline (zero Python, zero PyYAML, zero third-party deps inside `datalog/`):
///   raw multi-document Kubernetes YAML
///     -> `yuxuan-fan/moonmark/src/config::yaml_parse_all` (YAML 1.2)
///     -> `wehhew/latticelog` `ShredSpec` + `load_json_str_shred`
///     -> Lattice Datalog RBAC escalation rules + `explain_json` Proof DAGs
///     -> isolated `Engine::fork()` What-If service-account exemption check.

///|
/// Declarative Lattice Datalog rules for Kubernetes RBAC escalation auditing.
pub const K8S_RBAC_RULES : String =
  #|rel K8sObj(idx: Int, kind: Str, name: Str, ns: Str).
  #|rel RawRuleApiGroup(idx: Int, ridx: Int, api_group: Str).
  #|rel RawRuleResource(idx: Int, ridx: Int, resource: Str).
  #|rel RawRuleVerb(idx: Int, ridx: Int, verb: Str).
  #|rel RawRuleNonRes(idx: Int, ridx: Int, url: Str).
  #|rel RawRuleResName(idx: Int, ridx: Int, res_name: Str).
  #|rel RawBindingRef(idx: Int, role_kind: Str, role_name: Str).
  #|rel RawBindingSubject(idx: Int, subj_kind: Str, subj_name: Str, subj_ns: Str).
  #|rel DefaultNamespace(ns: Str).
  #|rel ExemptSA(ns: Str, name: Str).
  #|
  #|rel EffectiveObjNs(idx: Int, ns: Str).
  #|EffectiveObjNs(idx, "") :-
  #|  K8sObj(idx, kind, _, _),
  #|  (kind == "ClusterRole" || kind == "ClusterRoleBinding").
  #|EffectiveObjNs(idx, ns) :-
  #|  K8sObj(idx, kind, _, ns),
  #|  (kind == "Role" || kind == "RoleBinding"),
  #|  ns != "".
  #|EffectiveObjNs(idx, def_ns) :-
  #|  K8sObj(idx, kind, _, ""),
  #|  (kind == "Role" || kind == "RoleBinding"),
  #|  DefaultNamespace(def_ns).
  #|
  #|rel RoleRule(role_kind: Str, role_ns: Str, role_name: Str, api_group: Str, resource: Str, verb: Str).
  #|RoleRule(rk, rns, rname, ag, res, verb) :-
  #|  K8sObj(idx, rk, rname, _),
  #|  EffectiveObjNs(idx, rns),
  #|  (rk == "Role" || rk == "ClusterRole"),
  #|  RawRuleApiGroup(idx, ridx, ag),
  #|  RawRuleResource(idx, ridx, res),
  #|  RawRuleVerb(idx, ridx, verb).
  #|
  #|rel NonResRule(role_kind: Str, role_ns: Str, role_name: Str, url: Str, verb: Str).
  #|NonResRule(rk, rns, rname, url, verb) :-
  #|  K8sObj(idx, rk, rname, _),
  #|  EffectiveObjNs(idx, rns),
  #|  (rk == "Role" || rk == "ClusterRole"),
  #|  RawRuleNonRes(idx, ridx, url),
  #|  RawRuleVerb(idx, ridx, verb).
  #|
  #|rel Binding(b_kind: Str, b_ns: Str, b_name: Str, role_kind: Str, role_name: Str).
  #|Binding(bk, bns, bname, rk, rname) :-
  #|  K8sObj(idx, bk, bname, _),
  #|  EffectiveObjNs(idx, bns),
  #|  (bk == "RoleBinding" || bk == "ClusterRoleBinding"),
  #|  RawBindingRef(idx, rk, rname).
  #|
  #|rel BindingSubject(b_kind: Str, b_ns: Str, b_name: Str, subj_kind: Str, subj_ns: Str, subj_name: Str).
  #|BindingSubject(bk, bns, bname, sk, sns, sname) :-
  #|  K8sObj(idx, bk, bname, _),
  #|  EffectiveObjNs(idx, bns),
  #|  (bk == "RoleBinding" || bk == "ClusterRoleBinding"),
  #|  RawBindingSubject(idx, sk, sname, sns),
  #|  sns != "".
  #|BindingSubject("RoleBinding", bns, bname, "ServiceAccount", bns, sname) :-
  #|  K8sObj(idx, "RoleBinding", bname, _),
  #|  EffectiveObjNs(idx, bns),
  #|  RawBindingSubject(idx, "ServiceAccount", sname, "").
  #|BindingSubject(bk, bns, bname, "Group", "", sname) :-
  #|  K8sObj(idx, bk, bname, _),
  #|  EffectiveObjNs(idx, bns),
  #|  (bk == "RoleBinding" || bk == "ClusterRoleBinding"),
  #|  RawBindingSubject(idx, "Group", sname, "").
  #|BindingSubject("ClusterRoleBinding", bns, bname, "ServiceAccount", "", sname) :-
  #|  K8sObj(idx, "ClusterRoleBinding", bname, _),
  #|  EffectiveObjNs(idx, bns),
  #|  RawBindingSubject(idx, "ServiceAccount", sname, "").
  #|
  #|rel DangerousPerm(role_kind: Str, role_ns: Str, role_name: Str, risk_type: Str, resource: Str, verb: Str, severity: Int).
  #|DangerousPerm(rk, rns, rn, "wildcard_verb", res, "*", 100) :-
  #|  RoleRule(rk, rns, rn, _, res, "*").
  #|DangerousPerm(rk, rns, rn, "wildcard_resource", "*", verb, 100) :-
  #|  RoleRule(rk, rns, rn, _, "*", verb).
  #|DangerousPerm(rk, rns, rn, "wildcard_non_resource", url, "*", 95) :-
  #|  NonResRule(rk, rns, rn, url, "*").
  #|DangerousPerm(rk, rns, rn, "pods_exec", "pods/exec", verb, 90) :-
  #|  RoleRule(rk, rns, rn, _, "pods/exec", verb).
  #|DangerousPerm(rk, rns, rn, "secrets_write", "secrets", verb, 80) :-
  #|  RoleRule(rk, rns, rn, _, "secrets", verb),
  #|  (verb == "create" || verb == "update" || verb == "patch" || verb == "delete" || verb == "deletecollection" || verb == "*").
  #|DangerousPerm(rk, rns, rn, "secrets_read", "secrets", verb, 50) :-
  #|  RoleRule(rk, rns, rn, _, "secrets", verb),
  #|  (verb == "get" || verb == "list" || verb == "watch").
  #|
  #|rel EffectiveGrant(subj_kind: Str, subj_ns: Str, subj_name: Str, b_kind: Str, b_ns: Str, b_name: Str, role_kind: Str, role_name: Str, risk_type: Str, resource: Str, verb: Str, severity: Int).
  #|EffectiveGrant(sk, sns, sname, "ClusterRoleBinding", bns, bname, "ClusterRole", rname, risk, res, verb, sev) :-
  #|  Binding("ClusterRoleBinding", bns, bname, "ClusterRole", rname),
  #|  BindingSubject("ClusterRoleBinding", bns, bname, sk, sns, sname),
  #|  (sk == "ServiceAccount" || sk == "Group"),
  #|  DangerousPerm("ClusterRole", "", rname, risk, res, verb, sev).
  #|EffectiveGrant(sk, sns, sname, "RoleBinding", bns, bname, "Role", rname, risk, res, verb, sev) :-
  #|  Binding("RoleBinding", bns, bname, "Role", rname),
  #|  BindingSubject("RoleBinding", bns, bname, sk, sns, sname),
  #|  (sk == "ServiceAccount" || sk == "Group"),
  #|  DangerousPerm("Role", bns, rname, risk, res, verb, sev).
  #|EffectiveGrant(sk, sns, sname, "RoleBinding", bns, bname, "ClusterRole", rname, risk, res, verb, sev) :-
  #|  Binding("RoleBinding", bns, bname, "ClusterRole", rname),
  #|  BindingSubject("RoleBinding", bns, bname, sk, sns, sname),
  #|  (sk == "ServiceAccount" || sk == "Group"),
  #|  DangerousPerm("ClusterRole", "", rname, risk, res, verb, sev).
  #|
  #|rel HighRiskBinding(subj_kind: Str, subj_ns: Str, subj_name: Str, b_kind: Str, b_ns: Str, b_name: Str, role_kind: Str, role_name: Str, risk_type: Str, resource: Str, verb: Str).
  #|HighRiskBinding(sk, sns, sname, bk, bns, bname, rk, rname, risk, res, verb) :-
  #|  EffectiveGrant(sk, sns, sname, bk, bns, bname, rk, rname, risk, res, verb, _),
  #|  not ExemptSA(sns, sname).
  #|
  #|lat SubjectMaxRisk(subj_kind: Str, subj_ns: Str, subj_name: Str; max_sev: Max<Int>).
  #|SubjectMaxRisk(sk, sns, sname; sev) :-
  #|  EffectiveGrant(sk, sns, sname, _, _, _, _, _, _, _, _, sev),
  #|  not ExemptSA(sns, sname).

///|
/// Builds the declarative `ShredSpec` extracting Kubernetes RBAC relations from
/// `{"items": [...]}` JSON produced by `yaml_to_items_json`.
pub fn build_k8s_shred_spec() -> @latticelog.ShredSpec {
  let empty_str : @latticelog.ShredExpr = Const(Str(""))
  let rule_children : Array[@latticelog.ShredRule] = [
    @latticelog.ShredRule::new(
      path=[Field("apiGroups"), EachElem],
      rel="RawRuleApiGroup",
      cols=[Ctx("idx"), Ctx("ridx"), SelfVal],
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("resources"), EachElem],
      rel="RawRuleResource",
      cols=[Ctx("idx"), Ctx("ridx"), SelfVal],
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("verbs"), EachElem],
      rel="RawRuleVerb",
      cols=[Ctx("idx"), Ctx("ridx"), SelfVal],
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("nonResourceURLs"), EachElem],
      rel="RawRuleNonRes",
      cols=[Ctx("idx"), Ctx("ridx"), SelfVal],
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("resourceNames"), EachElem],
      rel="RawRuleResName",
      cols=[Ctx("idx"), Ctx("ridx"), SelfVal],
      optional=true,
    ),
  ]
  let item_children : Array[@latticelog.ShredRule] = [
    @latticelog.ShredRule::new(
      path=[Field("rules"), EachElemIndexed("ridx")],
      children=rule_children,
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("roleRef")],
      rel="RawBindingRef",
      cols=[
        Ctx("idx"),
        Coalesce([Field("kind"), empty_str]),
        Coalesce([Field("name"), empty_str]),
      ],
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("subjects"), EachElem],
      rel="RawBindingSubject",
      cols=[
        Ctx("idx"),
        Coalesce([Field("kind"), empty_str]),
        Coalesce([Field("name"), empty_str]),
        Coalesce([Field("namespace"), empty_str]),
      ],
      optional=true,
    ),
  ]
  @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("items"), EachElemIndexed("idx")],
      rel="K8sObj",
      cols=[
        Ctx("idx"),
        Coalesce([Field("kind"), empty_str]),
        Coalesce([Path(["metadata", "name"]), empty_str]),
        Coalesce([Path(["metadata", "namespace"]), empty_str]),
      ],
      children=item_children,
      optional=true,
    ),
  ])
}

///|
fn wrap_non_null_items_json(docs : Array[@mmcfg.JsonValue]) -> (Int, String) {
  let non_null : Array[@mmcfg.JsonValue] = []
  for d in docs {
    match d {
      Null => ()
      _ => non_null.push(d)
    }
  }
  let root : Map[String, @mmcfg.JsonValue] = Map([])
  root["items"] = Array(non_null)
  (non_null.length(), @mmcfg.yaml_to_json(Object(root)))
}

///|
/// Parses a multi-document Kubernetes YAML string with `moonmark` (`yaml_parse_all`)
/// and serializes non-null documents into `{"items":[...]}` JSON.
#export_name("yaml_to_items_json")
pub fn yaml_to_items_json(raw_yaml : String) -> String {
  match @mmcfg.yaml_parse_all(raw_yaml) {
    Err(msg) => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("yaml_parse_all")
      m["error"] = Json::string(msg)
      Json::object(m).stringify()
    }
    Ok(docs) => {
      let (doc_count, items_json) = wrap_non_null_items_json(docs)
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(true)
      m["doc_count"] = Json::number(doc_count.to_double())
      m["items_json"] = Json::string(items_json)
      Json::object(m).stringify()
    }
  }
}

///|
/// Audits a multi-document Kubernetes YAML manifest end-to-end in pure MoonBit:
/// YAML 1.2 parsing (`moonmark`) -> `ShredSpec` ingestion -> RBAC escalation
/// fixpoint (`latticelog`) -> `explain_json` Proof DAGs -> isolated `fork()`
/// What-If exemption check (`whatif_exempt_ns`, `whatif_exempt_sa`).
///
/// `default_ns` specifies the target namespace for namespaced kinds (`Role`,
/// `RoleBinding`) whose `metadata.namespace` is omitted (matching
/// `kubectl apply -n <default_ns>`). Cluster-scoped kinds (`ClusterRole`,
/// `ClusterRoleBinding`) always remain cluster-scoped (`""`).
#export_name("audit_k8s_yaml_in_namespace")
pub fn audit_k8s_yaml_in_namespace(
  raw_yaml : String,
  default_ns : String,
  whatif_exempt_ns : String,
  whatif_exempt_sa : String,
) -> String {
  let docs = match @mmcfg.yaml_parse_all(raw_yaml) {
    Err(msg) => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("yaml_parse_all")
      m["error"] = Json::string(msg)
      return Json::object(m).stringify()
    }
    Ok(ds) => ds
  }
  let (doc_count, items_json) = wrap_non_null_items_json(docs)

  try {
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(
        enable_provenance=true,
        max_facts=500_000,
        max_proof_nodes=500_000,
      ),
    )
    eng.load_program(K8S_RBAC_RULES)
    ignore(eng.add_fact("DefaultNamespace", [Str(default_ns)]))
    let spec = build_k8s_shred_spec()
    let shredded_rows = eng.load_json_str_shred(items_json, spec)
    let st = eng.run()

    let high_risk = eng.query_json("HighRiskBinding", int_encoding=AsNumber)
    let max_risk = eng.query_json("SubjectMaxRisk", int_encoding=AsNumber)
    let mut explained_ok = 0
    let mut explained_total = 0
    let mut sample_proof : Json = Json::null()
    if high_risk is Array(rows) {
      for row in rows {
        explained_total += 1
        match eng.explain_json("HighRiskBinding", row) {
          Some(dag) => {
            explained_ok += 1
            if sample_proof is Null {
              sample_proof = dag
            }
          }
          None => ()
        }
      }
    }

    let forked = eng.fork()
    let before_n = if high_risk is Array(rows) { rows.length() } else { 0 }
    if whatif_exempt_sa.length() > 0 {
      ignore(
        forked.add_fact(
          "ExemptSA",
          [Str(whatif_exempt_ns), Str(whatif_exempt_sa)],
        ),
      )
      let _ = forked.run()
    }
    let after_n = forked.query("HighRiskBinding").length()
    let parent_after = eng.query("HighRiskBinding").length()

    let out : Map[String, Json] = Map([])
    out["ok"] = Json::boolean(true)
    out["default_namespace"] = Json::string(default_ns)
    out["doc_count"] = Json::number(doc_count.to_double())
    out["shredded_rows"] = Json::number(shredded_rows.to_double())
    out["total_facts"] = Json::number(st.total_facts().to_double())
    out["proof_nodes"] = Json::number(st.proof_nodes().to_double())
    out["explained_ok"] = Json::number(explained_ok.to_double())
    out["explained_total"] = Json::number(explained_total.to_double())
    out["what_if_before"] = Json::number(before_n.to_double())
    out["what_if_after"] = Json::number(after_n.to_double())
    out["parent_unchanged"] = Json::boolean(parent_after == before_n)
    out["high_risk_bindings"] = high_risk
    out["subject_max_risk"] = max_risk
    out["sample_proof"] = sample_proof
    Json::object(out).stringify()
  } catch {
    e => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("latticelog")
      m["code"] = Json::string(e.code())
      m["error"] = Json::string(e.format_diagnostic())
      Json::object(m).stringify()
    }
  }
}

///|
/// Convenience wrapper over `audit_k8s_yaml_in_namespace` with empty `default_ns`.
#export_name("audit_k8s_yaml")
pub fn audit_k8s_yaml(
  raw_yaml : String,
  whatif_exempt_ns : String,
  whatif_exempt_sa : String,
) -> String {
  audit_k8s_yaml_in_namespace(raw_yaml, "", whatif_exempt_ns, whatif_exempt_sa)
}

///|
/// Stateful interactive browser session keeping an immutable base `Engine` so
/// clicking rows for `explain()` and toggling `fork()` ServiceAccount exemptions
/// run in sub-millisecond time without re-parsing large YAML manifests.
priv struct K8sSession {
  mut base_engine : @latticelog.Engine?
  mut active_engine : @latticelog.Engine?
  mut default_ns : String
  mut doc_count : Int
  mut shredded_rows : Int
  mut base_high_risk_count : Int
  mut base_subjects : Json
  exempt_sas : Array[(String, String)]
}

///|
let k8s_session : K8sSession = {
  base_engine: None,
  active_engine: None,
  default_ns: "",
  doc_count: 0,
  shredded_rows: 0,
  base_high_risk_count: 0,
  base_subjects: Json::array([]),
  exempt_sas: [],
}

///|
fn k8s_exempt_list_json(items : Array[(String, String)]) -> Json {
  let arr : Array[Json] = []
  for pair in items {
    let obj : Map[String, Json] = Map([])
    obj["ns"] = Json::string(pair.0)
    obj["sa"] = Json::string(pair.1)
    arr.push(Json::object(obj))
  }
  Json::array(arr)
}

///|
fn k8s_build_session_response(
  eng : @latticelog.Engine,
  st : @latticelog.RunStats,
  parent_unchanged : Bool,
) -> String raise @latticelog.DatalogError {
  let high_risk = eng.query_json("HighRiskBinding", int_encoding=AsNumber)
  let max_risk = eng.query_json("SubjectMaxRisk", int_encoding=AsNumber)
  let current_n = if high_risk is Array(rows) { rows.length() } else { 0 }
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["default_namespace"] = Json::string(k8s_session.default_ns)
  out["doc_count"] = Json::number(k8s_session.doc_count.to_double())
  out["shredded_rows"] = Json::number(k8s_session.shredded_rows.to_double())
  out["total_facts"] = Json::number(st.total_facts().to_double())
  out["proof_nodes"] = Json::number(st.proof_nodes().to_double())
  out["iterations"] = Json::number(st.iterations().to_double())
  out["strata"] = Json::number(st.strata_evaluated().to_double())
  out["base_high_risk_count"] = Json::number(
    k8s_session.base_high_risk_count.to_double(),
  )
  out["high_risk_count"] = Json::number(current_n.to_double())
  out["parent_unchanged"] = Json::boolean(parent_unchanged)
  out["exempt_sas"] = k8s_exempt_list_json(k8s_session.exempt_sas)
  out["base_subjects"] = k8s_session.base_subjects
  out["high_risk_bindings"] = high_risk
  out["subject_max_risk"] = max_risk
  Json::object(out).stringify()
}

///|
/// Returns the underlying `wehhew/latticelog` engine version string.
#export_name("engine_version")
pub fn engine_version() -> String {
  @latticelog.version()
}

///|
/// Returns the declarative Lattice Datalog RBAC policy rules used by this auditor.
#export_name("k8s_rules_dsl")
pub fn k8s_rules_dsl() -> String {
  K8S_RBAC_RULES
}

///|
/// Loads and audits a multi-document Kubernetes YAML manifest into the stateful
/// browser session (preserving an immutable base engine for instant `fork()`
/// What-If toggles and on-demand `k8s_explain()` Proof DAG queries).
#export_name("k8s_load")
pub fn k8s_load(raw_yaml : String, default_ns : String) -> String {
  let docs = match @mmcfg.yaml_parse_all(raw_yaml) {
    Err(msg) => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("yaml_parse_all")
      m["error"] = Json::string(msg)
      return Json::object(m).stringify()
    }
    Ok(ds) => ds
  }
  let (doc_count, items_json) = wrap_non_null_items_json(docs)
  try {
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(
        enable_provenance=true,
        max_facts=500_000,
        max_proof_nodes=500_000,
      ),
    )
    eng.load_program(K8S_RBAC_RULES)
    ignore(eng.add_fact("DefaultNamespace", [Str(default_ns)]))
    let spec = build_k8s_shred_spec()
    let shredded_rows = eng.load_json_str_shred(items_json, spec)
    let st = eng.run()
    let base_high_risk = eng.query("HighRiskBinding").length()
    let base_subjects = eng.query_json("SubjectMaxRisk", int_encoding=AsNumber)

    k8s_session.base_engine = Some(eng)
    k8s_session.active_engine = Some(eng)
    k8s_session.default_ns = default_ns
    k8s_session.doc_count = doc_count
    k8s_session.shredded_rows = shredded_rows
    k8s_session.base_high_risk_count = base_high_risk
    k8s_session.base_subjects = base_subjects
    k8s_session.exempt_sas.clear()
    k8s_build_session_response(eng, st, true)
  } catch {
    e => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("latticelog")
      m["code"] = Json::string(e.code())
      m["error"] = Json::string(e.format_diagnostic())
      Json::object(m).stringify()
    }
  }
}

///|
/// Toggles a counterfactual `ExemptSA(ns, sa)` fact on an isolated `Engine::fork()`
/// of the base session without mutating the base engine (`exempt = 1` adds,
/// `exempt = 0` removes, `exempt < 0` clears all active exemptions).
#export_name("k8s_toggle_exempt")
pub fn k8s_toggle_exempt(ns : String, sa : String, exempt : Int) -> String {
  guard k8s_session.base_engine is Some(base) else {
    let m : Map[String, Json] = Map([])
    m["ok"] = Json::boolean(false)
    m["stage"] = Json::string("session")
    m["error"] = Json::string("No Kubernetes manifest loaded in session.")
    return Json::object(m).stringify()
  }
  if exempt < 0 {
    k8s_session.exempt_sas.clear()
  } else if exempt > 0 {
    let mut exists = false
    for pair in k8s_session.exempt_sas {
      if pair.0 == ns && pair.1 == sa {
        exists = true
        break
      }
    }
    if !exists && sa.length() > 0 {
      k8s_session.exempt_sas.push((ns, sa))
    }
  } else {
    let kept : Array[(String, String)] = []
    for pair in k8s_session.exempt_sas {
      if !(pair.0 == ns && pair.1 == sa) {
        kept.push(pair)
      }
    }
    k8s_session.exempt_sas.clear()
    for pair in kept {
      k8s_session.exempt_sas.push(pair)
    }
  }

  try {
    let forked = base.fork()
    for pair in k8s_session.exempt_sas {
      ignore(forked.add_fact("ExemptSA", [Str(pair.0), Str(pair.1)]))
    }
    let st = forked.run()
    let parent_now = base.query("HighRiskBinding").length()
    k8s_session.active_engine = Some(forked)
    k8s_build_session_response(
      forked,
      st,
      parent_now == k8s_session.base_high_risk_count,
    )
  } catch {
    e => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("latticelog")
      m["code"] = Json::string(e.code())
      m["error"] = Json::string(e.format_diagnostic())
      Json::object(m).stringify()
    }
  }
}

///|
/// Explains any derived tuple (`HighRiskBinding` or `SubjectMaxRisk`) on the
/// active session engine, returning its causal Proof DAG JSON.
#export_name("k8s_explain")
pub fn k8s_explain(rel : String, key_json : String) -> String {
  guard k8s_session.active_engine is Some(eng) else {
    let m : Map[String, Json] = Map([])
    m["ok"] = Json::boolean(false)
    m["stage"] = Json::string("session")
    m["error"] = Json::string("No Kubernetes manifest loaded in session.")
    return Json::object(m).stringify()
  }
  try {
    match eng.explain_json_str(rel, key_json, strict_keys=false) {
      Some(dag) => {
        let m : Map[String, Json] = Map([])
        m["ok"] = Json::boolean(true)
        m["proof"] = dag
        Json::object(m).stringify()
      }
      None => {
        let m : Map[String, Json] = Map([])
        m["ok"] = Json::boolean(false)
        m["stage"] = Json::string("explain")
        m["error"] = Json::string("No proof found for requested tuple.")
        Json::object(m).stringify()
      }
    }
  } catch {
    e => {
      let m : Map[String, Json] = Map([])
      m["ok"] = Json::boolean(false)
      m["stage"] = Json::string("explain")
      m["code"] = Json::string(e.code())
      m["error"] = Json::string(e.format_diagnostic())
      Json::object(m).stringify()
    }
  }
}
