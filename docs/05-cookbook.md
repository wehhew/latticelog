# Industrial Cookbook: Four End-to-End Recipes

Four self-contained, production-ready recipes built strictly on the public `wehhew/latticelog` API (distilled from the `T01`–`T15` verification suite). Each snippet uses MoonBit 1.0 syntax and passes `@latticelog.validate_program(...)` with zero E003/E006 warnings.

---

## Recipe 1: Enterprise RBAC Policy Audit + `NegatedAbsence` Provenance

Computes transitive role inheritance, enforces explicit deny overrides via stratified negation (`not ExplicitDeny`), aggregates allowed permission counts per user (including users with zero permissions), and exports compliance-grade Why-Provenance DAGs showing both `NegatedAbsence` and O(1) `aggregates` summaries.

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
eng.load_program(
  (
    #|rel User(u: Str).
    #|rel UserRole(u: Str, r: Str).
    #|rel RoleInherits(child: Str, parent: Str).
    #|rel RoleGrant(r: Str, res: Str, act: Str).
    #|rel ExplicitDeny(u: Str, res: Str, act: Str).
    #|rel EffRole(u: Str, r: Str).
    #|rel Allowed(u: Str, res: Str, act: Str).
    #|rel UserAllowedCount(u: Str, cnt: Int).
    #|User("alice"). User("bob"). User("carol").
    #|UserRole("alice", "sre"). UserRole("bob", "sre").
    #|RoleInherits("sre", "viewer").
    #|RoleGrant("viewer", "prod-db", "read"). RoleGrant("sre", "prod-db", "write").
    #|ExplicitDeny("bob", "prod-db", "write").
    #|EffRole(u, r) :- UserRole(u, r).
    #|EffRole(u, p) :- EffRole(u, c), RoleInherits(c, p).
    #|Allowed(u, res, act) :-
    #|  EffRole(u, r), RoleGrant(r, res, act), not ExplicitDeny(u, res, act).
    #|UserAllowedCount(u, n) :-
    #|  User(u), let n = agg count() over Allowed(u, _, _).
  ),
)
ignore(eng.run())

// Allowed: alice(read, write), bob(read); UserAllowedCount: alice=2, bob=1, carol=0
let allowed = eng.query("Allowed")
let counts = eng.query("UserAllowedCount")

// Denied decision -> None; allowed decision -> DAG with NegatedAbsence(ExplicitDeny)
let denied_proof = eng.explain("Allowed", [Str("bob"), Str("prod-db"), Str("write")])
let grant_proof = eng.explain("Allowed", [Str("alice"), Str("prod-db"), Str("write")])
// Aggregate decision -> O(1) `aggregates` summary (`matched_count: 2`)
let count_proof = eng.explain("UserAllowedCount", [Str("alice"), Int(2L)])
```

**Why this pattern works**:
- `not ExplicitDeny(u, res, act)` records a `NegatedAbsence` node (`reason: "absent_in_stratum"`) inside `grant_proof` proving no matching deny rule existed in the lower stratum.
- `let n = agg count() over Allowed(u, _, _)` is automatically placed in a strictly higher stratum after `Allowed` reaches fixpoint, and empty groups (`"carol"`) cleanly bind `0`.

---

## Recipe 2: CycloneDX SBOM Vulnerability Hops & License Contagion

Selectively shreds a nested CycloneDX JSON document into narrow relations via `ShredSpec` (keys with `:`, `/`, `@`, `.` in `pkg:npm/...` purls need zero escaping), propagates shortest vulnerability hop distance (`Min<Int>`) and transitive license sets (`SetUnion`), filters VEX exemptions via stratified negation, and exports causal chains with `explain()`.

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
eng.load_program(
  (
    #|rel Pkg(purl: Str, name: Str, idx: Int).
    #|rel DirectLic(purl: Str, lic: Str).
    #|rel Depends(src: Str, dst: Str).
    #|rel Advisory(purl: Str, cve: Str).
    #|rel VexExempt(purl: Str, cve: Str).
    #|
    #|lat VulnHop(purl: Str, cve: Str; hops: Min<Int>).
    #|lat EffLicenses(purl: Str; lics: SetUnion).
    #|rel ActiveVuln(purl: Str, cve: Str, hops: Int).
    #|rel CopyleftRisk(purl: Str).
    #|
    #|VulnHop(p, c; 0) :- Advisory(p, c).
    #|VulnHop(src, c; h + 1) :- Depends(src, dst), VulnHop(dst, c; h).
    #|
    #|EffLicenses(p; set[l]) :- DirectLic(p, l).
    #|EffLicenses(src; lics) :- Depends(src, dst), EffLicenses(dst; lics).
    #|
    #|ActiveVuln(p, c, h) :- VulnHop(p, c; h), not VexExempt(p, c).
    #|CopyleftRisk(p) :- EffLicenses(p; lics), "GPL-3.0" in lics.
  ),
)

let sbom_json =
  #|{
  #|  "components": [
  #|    {"bom-ref": "pkg:npm/web-app@1.0.0", "name": "web-app", "licenses": [{"license": {"id": "MIT"}}]},
  #|    {"bom-ref": "pkg:npm/http-client@2.4.0", "name": "http-client", "licenses": [{"license": {"id": "Apache-2.0"}}]},
  #|    {"bom-ref": "pkg:npm/crypto-core@0.9.1", "name": "crypto-core", "licenses": [{"license": {"id": "GPL-3.0"}}]},
  #|    {"bom-ref": "pkg:npm/legacy-util@0.1.0", "name": "legacy-util"}
  #|  ],
  #|  "dependencies": [
  #|    {"ref": "pkg:npm/web-app@1.0.0", "dependsOn": ["pkg:npm/http-client@2.4.0", "pkg:npm/legacy-util@0.1.0"]},
  #|    {"ref": "pkg:npm/http-client@2.4.0", "dependsOn": ["pkg:npm/crypto-core@0.9.1"]},
  #|    {"ref": "pkg:npm/legacy-util@0.1.0", "dependsOn": ["pkg:npm/crypto-core@0.9.1"]}
  #|  ],
  #|  "vulnerabilities": [
  #|    {"id": "CVE-2026-9999", "affects": [{"ref": "pkg:npm/crypto-core@0.9.1"}]},
  #|    {"id": "CVE-2026-1234", "affects": [{"ref": "pkg:npm/legacy-util@0.1.0"}]}
  #|  ]
  #|}

let spec = @latticelog.ShredSpec::new([
  @latticelog.ShredRule::new(
    path=[Field("components"), EachElemIndexed("idx")],
    rel="Pkg",
    cols=[Field("bom-ref"), Field("name"), Ctx("idx")],
    bind=[("p", Field("bom-ref"))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("licenses"), EachElem],
        rel="DirectLic",
        cols=[Ctx("p"), Path(["license", "id"])],
        optional=true,
      ),
    ],
  ),
  @latticelog.ShredRule::new(
    path=[Field("dependencies"), EachElem],
    bind=[("src", Field("ref"))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("dependsOn"), EachElem],
        rel="Depends",
        cols=[Ctx("src"), SelfVal],
        optional=true,
      ),
    ],
  ),
  @latticelog.ShredRule::new(
    path=[Field("vulnerabilities"), EachElem],
    bind=[("cve", Field("id"))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("affects"), EachElem],
        rel="Advisory",
        cols=[Field("ref"), Ctx("cve")],
      ),
    ],
  ),
])

let ingested : Int32 = eng.load_json_str_shred(sbom_json, spec) // 13 facts
// Mark CVE-2026-1234 as not-affected at web-app via VEX exemption
ignore(eng.add_fact("VexExempt", [Str("pkg:npm/web-app@1.0.0"), Str("CVE-2026-1234")]))
ignore(eng.run())

// ActiveVuln keeps CVE-2026-9999 (2 hops) for web-app, excluding VEX-exempt CVE-2026-1234
let active = eng.query("ActiveVuln")
// CopyleftRisk flags all 4 packages pulling in GPL-3.0 transitively
let copyleft = eng.query("CopyleftRisk")
// Causal chain: crypto-core Advisory -> Depends -> VulnHop(..., 2) + NegatedAbsence(VexExempt)
let vuln_dag = eng.explain("ActiveVuln", [Str("pkg:npm/web-app@1.0.0"), Str("CVE-2026-9999"), Int(2L)])
// Flattened SetUnion proof for web-app's merged licenses ["Apache-2.0", "GPL-3.0", "MIT"]
let lic_dag = eng.explain("EffLicenses", [Str("pkg:npm/web-app@1.0.0")])
```

**Why this pattern works**:
- `optional=true` on the `licenses` child rule skips `"pkg:npm/legacy-util@0.1.0"` without error, while still failing loudly if a license field has an invalid JSON type.
- `VulnHop` (`Min<Int>`) and `EffLicenses` (`SetUnion`) both stay monotone inside recursive SCCs; `ActiveVuln` reads the converged hop distance `h` in a strictly higher stratum where `not VexExempt` is evaluated.

---

## Recipe 3: Cyclic Microservice Mesh Latency + Live Failover (`retract`) + `FromRow`

Models a cyclic service mesh with `Min<Int>` shortest latency, extracts typed MoonBit structs directly via zero-JSON `FromRow`, simulates a primary link outage with `retract` + `run()`, and inspects `explain()` to confirm rerouting onto the backup path.

```moonbit
#derive(Eq, @debug.Debug)
struct RouteRow {
  src : String
  dst : String
  best_ms : Int64
}

impl @latticelog.FromRow for RouteRow with fn from_row(rv) {
  {
    src: rv.get_str(0),
    dst: rv.get_str(1),
    best_ms: rv.get_int64(2), // col 2 is the `Min<Int>` lattice value column
  }
}

let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
eng.load_program(
  (
    #|rel Link(src: Str, dst: Str, lat_ms: Int).
    #|lat Route(src: Str, dst: Str; best_ms: Min<Int>).
    #|Link("gateway", "auth", 4). Link("auth", "payments", 6).
    #|Link("gateway", "fallback", 8). Link("fallback", "payments", 9).
    #|Link("payments", "gateway", 3).
    #|Route(u, v; ms) :- Link(u, v, ms).
    #|Route(u, w; d + ms) :- Route(u, v; d), Link(v, w, ms).
  ),
)
ignore(eng.run())

// Typed zero-JSON query: Route("gateway", "payments") == 10 ms (via "auth")
let initial_routes : Array[RouteRow] = eng.query_typed_rows("Route")

// Live outage: remove primary auth -> payments link and re-converge
let removed = eng.retract("Link", [Str("auth"), Str("payments"), Int(6L)])
ignore(eng.run())

// Rerouted automatically to backup path: gateway -> fallback -> payments (17 ms)
let failover_routes : Array[RouteRow] = eng.query_typed_rows("Route")
let reroute_proof = eng.explain("Route", [Str("gateway"), Str("payments")])
// `reroute_proof` shows cost "17" through "fallback" with 0 `LatticeJoin` nodes
```

**Why this pattern works**:
- Positive edge weights over cyclic links (`payments -> gateway`) always terminate under `Min<Int>` because any cycle increases latency and is dropped by `lattice_leq_vid`.
- `retract` marks the `Link`/`Route` dependency closure for exact stratum recomputation; on `run()`, `Route` clears derived rows, re-seeds from EDB, and converges to the exact backup path (`17 ms`).

---

## Recipe 4: Compiler SSA `Flat<Int>` + `Interval` Widening + JSON Config Audit

Combines two classic static-analysis domains (`Flat<Int>` constant propagation with zero-absorption and `Interval` loop widening with `Widened` provenance) alongside a schema-free `load_json_str_doc` audit catching subtle JSON configuration bugs.

### Part A: SSA Constant Propagation & Loop-Invariant Widening

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(widen_delay=2, enable_provenance=true),
)
eng.load_program(
  (
    #|rel ConstDef(v: Str, k: Int).
    #|rel AddInst(dst: Str, a: Str, b: Str).
    #|rel MulInst(dst: Str, a: Str, b: Str).
    #|lat Val(v: Str; c: Flat<Int>).
    #|rel Folded(v: Str, k: Int).
    #|
    #|lat Range(v: Str; r: Interval).
    #|rel SafeNonNeg(v: Str).
    #|
    #|ConstDef("x", 10). ConstDef("y", 20). ConstDef("z", 0).
    #|ConstDef("phi", 1). ConstDef("phi", 2).
    #|AddInst("sum", "x", "y").
    #|MulInst("zeroed", "phi", "z").
    #|MulInst("unknown", "phi", "x").
    #|
    #|Val(v; flat(k)) :- ConstDef(v, k).
    #|Val(dst; flat_add(va, vb)) :- AddInst(dst, a, b), Val(a; va), Val(b; vb).
    #|Val(dst; flat_mul(va, vb)) :- MulInst(dst, a, b), Val(a; va), Val(b; vb).
    #|
    #|// Cross-stratum extraction: `!is_top(c)` (NOT `not is_top(c)`) + `flat_unwrap(c)`
    #|Folded(v, k) :- Val(v; c), !is_top(c), let k = flat_unwrap(c).
    #|
    #|Range("i"; iv(0, 0)).
    #|Range("neg"; iv(-5, -1)).
    #|Range("i"; iv_add(r, iv(1, 1))) :- Range("i"; r).
    #|Range("scaled"; iv_mul(r, iv(2, 2))) :- Range("i"; r).
    #|
    #|// Cross-stratum lower-bound check (`iv_lo(r)` returns Skip on `-inf` / empty)
    #|SafeNonNeg(v) :- Range(v; r), iv_lo(r) >= 0.
  ),
)
let stats = eng.run()

// `Val`: phi=Top, unknown=Top, sum=30, zeroed=0 (`flat_mul(Top, 0) == 0`!)
// `Folded`: [["sum", 30], ["x", 10], ["y", 20], ["z", 0], ["zeroed", 0]]
let folded = eng.query("Folded")

// `Range`: i=[0, +inf], scaled=[0, +inf], neg=[-5, -1]; stats.widening_applied() >= 1
// `SafeNonNeg`: [["i"], ["scaled"]]
let safe_vars = eng.query("SafeNonNeg")

// `widened_dag` root has type "Widened" with:
//   prev_value:    {"$interval": {"lo": "0", "hi": "2"}}
//   trigger_value: {"$interval": {"lo": "1", "hi": "3"}}
//   joined_value:  {"$interval": {"lo": "0", "hi": "3"}}
//   widened_value: {"$interval": {"lo": "0", "hi": null}}
//   upgrades_count: 3, threshold_k: 2
let widened_dag = eng.explain("Range", [Str("i")])
```

> **Stratification reminder**: `!is_top(c)`, `flat_unwrap(c)`, and `iv_lo(r)` are non-monotone reads (`NonMono`). Placing them in separate higher-stratum relations (`Folded`, `SafeNonNeg`) keeps the recursive `Val` and `Range` SCCs 100% E006-clean.

### Part B: Schema-Free JSON Config Audit (Missing vs `[]` vs `null`)

```moonbit
let cfg_eng = @latticelog.Engine::new()
ignore(cfg_eng.load_json_str_doc("{\"service\":\"edge\",\"ciphers\":[]}", prefix="cfg_"))
ignore(cfg_eng.load_json_str_doc("{\"service\":\"auth\",\"ciphers\":null}", prefix="cfg_"))
ignore(cfg_eng.load_json_str_doc("{\"service\":\"billing\"}", prefix="cfg_"))

cfg_eng.load_program(
  (
    #|rel RootDoc(id: Int, svc: Str).
    #|rel ConfigFinding(svc: Str, issue: Str).
    #|RootDoc(root, svc) :- cfg_j_prop(root, "service", sid), cfg_j_val(sid, svc).
    #|ConfigFinding(svc, "missing_ciphers") :-
    #|  RootDoc(root, svc), not cfg_j_prop(root, "ciphers", _).
    #|ConfigFinding(svc, "empty_ciphers") :-
    #|  RootDoc(root, svc), cfg_j_prop(root, "ciphers", cid), cfg_j_node(cid, "array", 0).
    #|ConfigFinding(svc, "null_ciphers") :-
    #|  RootDoc(root, svc), cfg_j_prop(root, "ciphers", cid), cfg_j_node(cid, "null", 0).
  ),
)
ignore(cfg_eng.run())
// [["auth", "null_ciphers"], ["billing", "missing_ciphers"], ["edge", "empty_ciphers"]]
let findings = cfg_eng.query("ConfigFinding")
```

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md) *(you are here)*
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
