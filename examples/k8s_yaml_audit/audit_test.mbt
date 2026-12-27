///|
const SAMPLE_K8S_MANIFEST : String =
  #|---
  #|apiVersion: apiextensions.k8s.io/v1
  #|kind: CustomResourceDefinition
  #|metadata:
  #|  name: applications.demo.example.io
  #|spec:
  #|  versions:
  #|    - name: v1alpha1
  #|      schema:
  #|        openAPIV3Schema:
  #|          properties:
  #|            image:
  #|              description: KustomizeImage represents a Kustomize image
  #|                definition in the format [old_image_name=]<image_name>:<image_tag>
  #|              type: string
  #|---
  #|apiVersion: rbac.authorization.k8s.io/v1
  #|kind: ClusterRole
  #|metadata:
  #|  name: platform-ops
  #|rules:
  #|  - apiGroups: [""]
  #|    resources: ["secrets", "pods/exec"]
  #|    verbs: ["get", "create"]
  #|  - nonResourceURLs: ["/metrics"]
  #|    verbs: ["*"]
  #|---
  #|apiVersion: rbac.authorization.k8s.io/v1
  #|kind: ClusterRoleBinding
  #|metadata:
  #|  name: platform-ops-binding
  #|roleRef:
  #|  apiGroup: rbac.authorization.k8s.io
  #|  kind: ClusterRole
  #|  name: platform-ops
  #|subjects:
  #|  - kind: ServiceAccount
  #|    name: deploy-bot
  #|    namespace: platform
  #|---
  #|apiVersion: rbac.authorization.k8s.io/v1
  #|kind: Role
  #|metadata:
  #|  name: app-secret-reader
  #|  namespace: payments
  #|rules:
  #|  - apiGroups: [""]
  #|    resources: ["secrets"]
  #|    verbs: ["get", "list"]
  #|---
  #|apiVersion: rbac.authorization.k8s.io/v1
  #|kind: RoleBinding
  #|metadata:
  #|  name: app-secret-reader-binding
  #|  namespace: payments
  #|roleRef:
  #|  apiGroup: rbac.authorization.k8s.io
  #|  kind: Role
  #|  name: app-secret-reader
  #|subjects:
  #|  - kind: ServiceAccount
  #|    name: billing-worker

///|
test "k8s_rbac_rules_pass_static_validation" {
  let summary = @latticelog.validate_program(
    @latticelog_k8s_yaml_audit.K8S_RBAC_RULES,
  )
  assert_true(summary.relations.length() >= 14)
}

///|
test "end_to_end_k8s_yaml_audit_with_proof_and_fork_what_if" {
  let raw = @latticelog_k8s_yaml_audit.audit_k8s_yaml(
    SAMPLE_K8S_MANIFEST, "platform", "deploy-bot",
  )
  let parsed = @json.parse(raw)
  guard parsed is Object(obj) else { fail("expected JSON object response") }
  assert_eq(obj.get("ok"), Some(Json::boolean(true)))
  assert_eq(obj.get("doc_count"), Some(Json::number(5.0)))
  // platform/deploy-bot: secrets_read(get), secrets_write(create), pods_exec(get),
  // pods_exec(create), wildcard_non_resource(/metrics, *) = 5 findings
  // payments/billing-worker (inherited namespace): secrets_read(get), secrets_read(list) = 2 findings
  assert_eq(obj.get("what_if_before"), Some(Json::number(7.0)))
  assert_eq(obj.get("what_if_after"), Some(Json::number(2.0)))
  assert_eq(obj.get("parent_unchanged"), Some(Json::boolean(true)))
  assert_eq(obj.get("explained_ok"), Some(Json::number(7.0)))
  assert_eq(obj.get("explained_total"), Some(Json::number(7.0)))
  assert_true(obj.get("sample_proof") is Some(Object(_)))
  guard obj.get("subject_max_risk") is Some(Array(max_rows)) else {
    fail("expected subject_max_risk array")
  }
  assert_eq(max_rows.length(), 2)
}

///|
test "moonmark_0363_multiline_plain_scalar_regression" {
  let ok_res = @json.parse(
    @latticelog_k8s_yaml_audit.yaml_to_items_json("a: 12345\n  123456:z\n"),
  )
  guard ok_res is Object(m) else { fail("expected JSON object") }
  assert_eq(m.get("ok"), Some(Json::boolean(true)))
  assert_eq(
    m.get("items_json"),
    Some(Json::string("{\"items\":[{\"a\":\"12345 123456:z\"}]}")),
  )
  // First-line illegal `: ` followed by continuation must still be rejected.
  let bad_res = @json.parse(
    @latticelog_k8s_yaml_audit.yaml_to_items_json(
      "a: 12345: bad\n  continuation\n",
    ),
  )
  guard bad_res is Object(bm) else { fail("expected JSON object") }
  assert_eq(bm.get("ok"), Some(Json::boolean(false)))
  assert_eq(bm.get("stage"), Some(Json::string("yaml_parse_all")))
}

///|
test "omitted_namespace_rolebinding_inherits_default_ns_and_exempts_both_bindings" {
  // Mirrors official Argo CD `manifests/install.yaml`: Role and RoleBinding omit
  // `metadata.namespace` and `subject.namespace`, while ClusterRoleBinding sets
  // `subject.namespace: argocd`. Passing `default_ns="argocd"` must merge both
  // onto `argocd/controller-sa`, keep Group subjects cluster-scoped (`""`), and
  // let `--exempt argocd/controller-sa` clear BOTH RoleBinding and ClusterRoleBinding.
  let yaml =
    #|---
    #|apiVersion: rbac.authorization.k8s.io/v1
    #|kind: Role
    #|metadata:
    #|  name: controller-role
    #|rules:
    #|  - apiGroups: [""]
    #|    resources: ["secrets"]
    #|    verbs: ["get", "list"]
    #|---
    #|apiVersion: rbac.authorization.k8s.io/v1
    #|kind: RoleBinding
    #|metadata:
    #|  name: controller-rb
    #|roleRef:
    #|  apiGroup: rbac.authorization.k8s.io
    #|  kind: Role
    #|  name: controller-role
    #|subjects:
    #|  - kind: ServiceAccount
    #|    name: controller-sa
    #|  - kind: Group
    #|    name: ops-group
    #|---
    #|apiVersion: rbac.authorization.k8s.io/v1
    #|kind: ClusterRole
    #|metadata:
    #|  name: controller-cr
    #|rules:
    #|  - apiGroups: [""]
    #|    resources: ["*"]
    #|    verbs: ["*"]
    #|---
    #|apiVersion: rbac.authorization.k8s.io/v1
    #|kind: ClusterRoleBinding
    #|metadata:
    #|  name: controller-crb
    #|roleRef:
    #|  apiGroup: rbac.authorization.k8s.io
    #|  kind: ClusterRole
    #|  name: controller-cr
    #|subjects:
    #|  - kind: ServiceAccount
    #|    name: controller-sa
    #|    namespace: argocd
  let raw = @latticelog_k8s_yaml_audit.audit_k8s_yaml_in_namespace(
    yaml, "argocd", "argocd", "controller-sa",
  )
  let parsed = @json.parse(raw)
  guard parsed is Object(obj) else { fail("expected JSON object") }
  assert_eq(obj.get("ok"), Some(Json::boolean(true)))
  assert_eq(obj.get("default_namespace"), Some(Json::string("argocd")))
  // controller-sa: 2 RoleBinding secrets_read + 2 ClusterRoleBinding wildcard_* = 4
  // ops-group: 2 RoleBinding secrets_read = 2 (total = 6)
  assert_eq(obj.get("what_if_before"), Some(Json::number(6.0)))
  // Exempting argocd/controller-sa must clear ALL 4 findings (both CRB and RB),
  // leaving only ops-group's 2 findings!
  assert_eq(obj.get("what_if_after"), Some(Json::number(2.0)))
  assert_eq(obj.get("parent_unchanged"), Some(Json::boolean(true)))
  // SubjectMaxRisk merges controller-sa (RB + CRB) into 1 entry with max_sev=100,
  // and keeps ops-group with subj_ns="" (cluster-scoped Group).
  guard obj.get("subject_max_risk") is Some(Array(max_rows)) else {
    fail("expected subject_max_risk array")
  }
  assert_eq(max_rows.length(), 2)
  let mut saw_controller = false
  let mut saw_group = false
  for row in max_rows {
    guard row is Object(r) else { continue }
    if r.get("subj_name") == Some(Json::string("controller-sa")) {
      assert_eq(r.get("subj_kind"), Some(Json::string("ServiceAccount")))
      assert_eq(r.get("subj_ns"), Some(Json::string("argocd")))
      assert_eq(r.get("max_sev"), Some(Json::number(100.0)))
      saw_controller = true
    } else if r.get("subj_name") == Some(Json::string("ops-group")) {
      assert_eq(r.get("subj_kind"), Some(Json::string("Group")))
      assert_eq(r.get("subj_ns"), Some(Json::string("")))
      assert_eq(r.get("max_sev"), Some(Json::number(50.0)))
      saw_group = true
    }
  }
  assert_true(saw_controller && saw_group)
}

///|
test "invalid_yaml_fails_closed" {
  let raw = @latticelog_k8s_yaml_audit.audit_k8s_yaml(
    "kind: Role\n  bad: [unterminated\n", "", "",
  )
  let parsed = @json.parse(raw)
  guard parsed is Object(obj) else { fail("expected JSON object") }
  assert_eq(obj.get("ok"), Some(Json::boolean(false)))
  assert_eq(obj.get("stage"), Some(Json::string("yaml_parse_all")))
}

///|
test "interactive_session_load_explain_and_fork_toggle_roundtrip" {
  assert_eq(@latticelog_k8s_yaml_audit.engine_version(), @latticelog.version())
  assert_true(@latticelog_k8s_yaml_audit.k8s_rules_dsl().length() > 100)

  let loaded = @json.parse(
    @latticelog_k8s_yaml_audit.k8s_load(SAMPLE_K8S_MANIFEST, ""),
  )
  guard loaded is Object(lobj) else { fail("expected JSON object from k8s_load") }
  assert_eq(lobj.get("ok"), Some(Json::boolean(true)))
  assert_eq(lobj.get("base_high_risk_count"), Some(Json::number(7.0)))
  assert_eq(lobj.get("high_risk_count"), Some(Json::number(7.0)))

  // Explain a SubjectMaxRisk lattice tuple (Max<Int> LatticeJoin proof)
  let exp_sub = @json.parse(
    @latticelog_k8s_yaml_audit.k8s_explain(
      "SubjectMaxRisk",
      "{\"subj_kind\":\"ServiceAccount\",\"subj_ns\":\"platform\",\"subj_name\":\"deploy-bot\"}",
    ),
  )
  guard exp_sub is Object(eobj) else { fail("expected proof response") }
  assert_eq(eobj.get("ok"), Some(Json::boolean(true)))
  assert_true(eobj.get("proof") is Some(Object(_)))

  // Toggle exemption on isolated fork() -> 7 drops to 2, parent remains 7
  let ex1 = @json.parse(
    @latticelog_k8s_yaml_audit.k8s_toggle_exempt("platform", "deploy-bot", 1),
  )
  guard ex1 is Object(o1) else { fail("expected toggle response") }
  assert_eq(o1.get("ok"), Some(Json::boolean(true)))
  assert_eq(o1.get("base_high_risk_count"), Some(Json::number(7.0)))
  assert_eq(o1.get("high_risk_count"), Some(Json::number(2.0)))
  assert_eq(o1.get("parent_unchanged"), Some(Json::boolean(true)))

  // Reset all exemptions (-1) -> restores 7/7 cleanly
  let ex2 = @json.parse(
    @latticelog_k8s_yaml_audit.k8s_toggle_exempt("", "", -1),
  )
  guard ex2 is Object(o2) else { fail("expected reset response") }
  assert_eq(o2.get("ok"), Some(Json::boolean(true)))
  assert_eq(o2.get("high_risk_count"), Some(Json::number(7.0)))
  assert_eq(o2.get("parent_unchanged"), Some(Json::boolean(true)))
}
