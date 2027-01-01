# Industrial Cookbook: Five End-to-End Recipes

Five complete, copy-pasteable recipes built strictly on the public `wehhew/latticelog` API (distilled from the `T01`–`T15` end-to-end verification suite). Every snippet uses MoonBit 1.0 syntax and passes `@latticelog.validate_program(...)` with zero E003/E006 warnings.

---

## Recipe 1: Enterprise RBAC Permission Audit + Proof of "Why Allowed?"

**The real-world problem**: Users inherit roles through a hierarchy (`sre` inherits `viewer`), explicit deny rules must always override grants, you need a per-user permission count that includes users with `0` permissions, and security auditors need a machine-readable proof explaining *both* which grant matched and confirming that no deny rule blocked it.

This recipe combines recursive role expansion, staged negation (`not ExplicitDeny`), per-user counting (`agg count()`), and step-by-step explanations (`explain()`, returning `NegatedAbsence` and compact O(1) `aggregates` summaries).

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

**Why this pattern works cleanly**:
- `not ExplicitDeny(u, res, act)` records a `NegatedAbsence` node (`reason: "absent_in_stratum"`) inside `grant_proof`, giving auditors explicit evidence that no matching deny rule existed in the earlier stage.
- `let n = agg count() over Allowed(u, _, _)` is automatically scheduled in a later stage (strictly higher stratum) after `Allowed` has completely finished, and empty groups (`"carol"`) cleanly receive `0`.

---

## Recipe 2: CycloneDX SBOM Vulnerability Hops & License Contagion

**The real-world problem**: You receive a nested CycloneDX JSON software bill of materials (SBOM). You want to extract only the package metadata, dependencies, licenses, and CVEs — find the shortest dependency hop count from every app to every CVE, exclude VEX-exempted vulnerabilities, flag every package that pulls in a copyleft license (`GPL-3.0`) anywhere in its dependency graph, and export a causal explanation graph for every finding.

This recipe uses `ShredSpec` (pulling only needed fields out of nested JSON; keys containing `:`, `/`, `@`, `.` like `pkg:npm/...` need zero escaping), `Min<Int>` for shortest hop distance, `SetUnion` for merged transitive licenses, `not VexExempt` to filter exemptions, and `explain()` for full audit trails.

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

**Why this pattern works cleanly**:
- `optional=true` on the `licenses` child rule skips `"pkg:npm/legacy-util@0.1.0"` (which has no `licenses` field) without error, while still failing loudly if a license entry has a broken JSON type.
- `VulnHop` (`Min<Int>`) and `EffLicenses` (`SetUnion`) only ever improve monotonically inside their recursive rule loops (SCCs). `ActiveVuln` reads the final hop count `h` in a strictly higher stage where `not VexExempt` is safely evaluated.

---

## Recipe 3: Cyclic Microservice Mesh Latency + Live Failover (`retract`) + `FromRow`

**The real-world problem**: Services call each other in a graph that includes cycles (`payments -> gateway`). You want the lowest end-to-end latency between every pair of services, read results directly into MoonBit structs with zero JSON overhead, remove a failed primary link at runtime, and confirm via `explain()` that traffic automatically rerouted onto the backup path.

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

**Why this pattern works cleanly**:
- Even though `payments -> gateway` creates a cycle, positive link latencies always converge under `Min<Int>`: going around the cycle produces a higher latency, which `lattice_leq_vid` recognizes as no better than the stored minimum and immediately drops.
- `retract` marks only the affected `Link`/`Route` stages for exact recomputation. On the next `run()`, `Route` clears stale derived rows, re-seeds from the surviving `Link` facts, and converges to the exact backup path (`17 ms`).

---

## Recipe 4: Compiler SSA Analysis (`Flat<Int>` + `Interval` Widening) & JSON Config Audit

**The real-world problem**: Two everyday static-analysis tasks:

- **Part A (Compiler / IR analysis)**: Track which variables hold a single known constant (`Flat<Int>`, where multiplying an unknown `Top` by `0` still folds to `0`!), and bound a loop counter (`i = 0, 1, 2, ...`) using `Interval` widening so the analysis automatically generalizes `[0, 3]` to `[0, +inf]` instead of looping forever — with a `Widened` proof node showing the exact step where it widened.
- **Part B (JSON config audit)**: Inspect untyped service configs where a missing `"ciphers"` key, `"ciphers": []`, and `"ciphers": null` each represent a different security bug.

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

> **Why `Folded` and `SafeNonNeg` are separate tables (stratification reminder)**: `!is_top(c)`, `flat_unwrap(c)`, and `iv_lo(r)` inspect a lattice value in a way that could flip from true to false as values keep growing (`NonMono` reads). Putting them in separate downstream tables (`Folded`, `SafeNonNeg`) ensures they only run *after* the recursive `Val` and `Range` loops finish, keeping the program 100% E006-clean.

### Part B: Schema-Free JSON Config Audit (Missing vs `[]` vs `null`)

Using `load_json_str_doc`, we load three service configs with no upfront schema and write three crisp Datalog rules that cleanly distinguish missing keys, empty arrays, and explicit `null`:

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

## Recipe 5: Isolated What-If Outage Simulation with `fork()`

**The real-world problem**: A live shortest-path engine is already serving `Dist("api", "db") == 9` through `auth`. On-call wants to ask two What-If questions — "what if the `auth -> db` hop dies?" and "what if we then add a cheaper `api -> db` bypass?" — without mutating the live engine that other requests are still querying.

`Engine::fork()` makes an isolated deep copy. Mutations on a child (`retract`, `add_fact`, `run()`) never write back to the parent. Recipe 3 applies `retract` on the live engine and fails over in place. This recipe keeps those live answers frozen and explores alternatives on disposable copies.

```moonbit
let live = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
live.load_program(
  (
    #|rel Link(u: Str, v: Str, w: Int).
    #|lat Dist(u: Str, v: Str; cost: Min<Int>).
    #|Link("api", "auth", 5).
    #|Link("auth", "db", 4).
    #|Link("api", "db", 20).
    #|Dist(u, v; w) :- Link(u, v, w).
    #|Dist(u, z; d + w) :- Dist(u, v; d), Link(v, z, w).
  ),
)
ignore(live.run())
// Dist: api->auth=5, api->db=9 (via auth), auth->db=4
let live_paths = live.query("Dist")
// Live proof for Dist("api", "db"): RuleDerivation value "9"
//   premises: Dist("api", "auth")=5 + Link("auth", "db", 4)
let live_proof = live.explain("Dist", [Str("api"), Str("db")])

// What-If 1: drop the auth -> db hop on an isolated child
let outage = live.fork()
ignore(outage.retract("Link", [Str("auth"), Str("db"), Int(4L)]))
ignore(outage.run())
// Child Dist: api->auth=5, api->db=20 (direct Link). auth->db is gone.
let outage_paths = outage.query("Dist")
// Child proof for Dist("api", "db"): RuleDerivation value "20"
//   premise: EdbFact Link("api", "db", 20)
let outage_proof = outage.explain("Dist", [Str("api"), Str("db")])
// Parent is untouched: Dist("api", "db") is still 9
let live_after_outage = live.query("Dist")

// What-If 2: chained fork adds a cheaper bypass; outage and live stay frozen
let bypass = outage.fork()
ignore(bypass.add_fact("Link", [Str("api"), Str("db"), Int(3L)]))
ignore(bypass.run())
// Grandchild Dist("api", "db") == 3; outage still 20; live still 9
let bypass_paths = bypass.query("Dist")
```

**Why this pattern works cleanly**:
- `fork()` deep-copies tables, indexes, `ValTable`, `ProofArena`, schemas, and rules. After the child retracts `Link("auth", "db", 4)` and re-runs, the parent still returns the original three `Dist` rows, including `api -> db = 9`.
- `explain("Dist", [Str("api"), Str("db")])` on the live engine walks `api -> auth -> db` and records value `"9"`. The same call on the outage child records value `"20"` from the surviving direct `Link`. Pass only the two key columns.
- A second `fork()` from the outage child can `add_fact` a cost-`3` bypass. The grandchild converges to `3`; the outage child stays at `20`; the live parent stays at `9`.
- `fork()` raises `E018` if the source engine is aborted. Call it on a healthy engine after a successful `run()`. See [Guide 06](06-architecture-and-budgets.md) for the abort/recovery playbook.

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Explanations (`explain()`), JSON Bridge & Fast `FromRow` Reads](04-provenance-json-rowview.md)
- **05** · [Industrial Recipes Cookbook](05-cookbook.md) *(you are here)*
- **06** · [How It Works: Engine Internals, Wasm32 Budgets & Crash Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
