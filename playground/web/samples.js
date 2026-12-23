// Built-in offline sample fixtures for Lockfile/SBOM Auditor & Datalog Playground.

export const SAMPLE_NPM_LOCKFILE = {
  name: 'fintech-checkout',
  version: '2.4.0',
  lockfileVersion: 3,
  requires: true,
  packages: {
    '': {
      name: 'fintech-checkout',
      version: '2.4.0',
      license: 'MIT',
      dependencies: {
        'api-gateway': '^3.1.0',
        'auth-core': '^2.0.0',
        'invoice-pdf': '^1.5.0',
        'crypto-utils': '^2.1.0',
      },
      devDependencies: {
        'dev-gpl-lint': '^1.0.0',
        'axios': '0.21.1',
      },
    },
    'node_modules/api-gateway': {
      version: '3.1.2',
      license: 'Apache-2.0',
      dependencies: {
        'auth-core': '^2.0.0',
        'report-gen': '^1.4.0',
        'xml-adapter': '^1.1.0',
      },
    },
    'node_modules/auth-core': {
      version: '2.0.4',
      license: 'MIT',
      dependencies: {
        'session-store': '^2.0.1',
        'jwt-lite': '^1.2.0',
      },
    },
    'node_modules/session-store': {
      version: '2.0.1',
      license: 'BSD-3-Clause',
      dependencies: {
        'auth-core': '^2.0.0', // Intentional production cycle!
        'redis-wire': '^4.0.0',
      },
    },
    'node_modules/jwt-lite': {
      version: '1.2.0',
      license: 'MIT',
      dependencies: {
        'crypto-utils': '^2.1.0',
      },
    },
    'node_modules/redis-wire': {
      version: '4.0.0',
      license: 'ISC',
      dependencies: {},
    },
    'node_modules/report-gen': {
      version: '1.4.0',
      license: 'MIT',
      dependencies: {
        'crypto-utils': '0.9.3', // Resolves to nested vulnerable 0.9.3!
        'fast-zip': '0.4.1',
        'xml-adapter': '^1.1.0',
      },
    },
    'node_modules/report-gen/node_modules/crypto-utils': {
      version: '0.9.3',
      license: 'MIT',
      dependencies: {},
    },
    'node_modules/crypto-utils': {
      version: '2.1.0',
      license: 'MIT',
      dependencies: {},
    },
    'node_modules/fast-zip': {
      version: '0.4.1',
      license: 'MIT',
      dependencies: {},
    },
    'node_modules/xml-adapter': {
      version: '1.1.0',
      license: 'Apache-2.0',
      dependencies: {
        'legacy-xml': '1.2.0',
      },
    },
    'node_modules/legacy-xml': {
      version: '1.2.0',
      license: '(MIT OR Apache-2.0)',
      dependencies: {},
    },
    'node_modules/invoice-pdf': {
      version: '1.5.0',
      license: 'Apache-2.0',
      dependencies: {
        'layout-kit': '^0.9.0',
      },
    },
    'node_modules/layout-kit': {
      version: '0.9.0',
      license: 'BSD-2-Clause',
      dependencies: {
        'font-shaper-gpl': '^1.2.0',
      },
    },
    'node_modules/font-shaper-gpl': {
      version: '1.2.0',
      license: 'GPL-3.0-only',
      dependencies: {
        'binary-stream': '^0.5.0',
      },
    },
    'node_modules/binary-stream': {
      version: '0.5.0',
      license: 'MIT',
      dependencies: {},
    },
    // Dev-only packages: MUST be filtered out of ProdDist, LicenseConflict & VulnImpact!
    'node_modules/dev-gpl-lint': {
      version: '1.0.0',
      license: 'GPL-2.0-only',
      dev: true,
      dependencies: {},
    },
    'node_modules/axios': {
      version: '0.21.1',
      license: 'MIT',
      dev: true,
      dependencies: {},
    },
  },
};

export const SAMPLE_CYCLONEDX_SBOM = {
  bomFormat: 'CycloneDX',
  specVersion: '1.5',
  version: 1,
  metadata: {
    component: {
      'bom-ref': 'pkg:npm/%40acme/payment-api@4.1.0',
      type: 'application',
      name: '@acme/payment-api',
      version: '4.1.0',
      licenses: [{ license: { id: 'Apache-2.0' } }],
    },
  },
  components: [
    {
      'bom-ref': 'pkg:npm/%40acme/ledger-sdk@2.3.0',
      type: 'library',
      name: '@acme/ledger-sdk',
      version: '2.3.0',
      licenses: [{ license: { id: 'MIT' } }],
    },
    {
      'bom-ref': 'pkg:npm/%40acme/audit-trail@1.1.0',
      type: 'library',
      name: '@acme/audit-trail',
      version: '1.1.0',
      licenses: [{ license: { id: 'BSD-3-Clause' } }],
    },
    {
      'bom-ref': 'pkg:npm/crypto-utils@0.9.3',
      type: 'library',
      name: 'crypto-utils',
      version: '0.9.3',
      licenses: [{ license: { id: 'MIT' } }],
    },
    {
      'bom-ref': 'pkg:npm/legacy-xml@1.2.0',
      type: 'library',
      name: 'legacy-xml',
      version: '1.2.0',
      licenses: [{ license: null }, { expression: '(MIT OR Apache-2.0)' }],
    },
    {
      'bom-ref': 'pkg:npm/crdt-sync-agpl@0.4.2',
      type: 'library',
      name: 'crdt-sync-agpl',
      licenses: [{ license: { id: 'AGPL-3.0-only' } }],
    },
  ],
  dependencies: [
    {
      ref: 'pkg:npm/%40acme/payment-api@4.1.0',
      dependsOn: [
        'pkg:npm/%40acme/ledger-sdk@2.3.0',
        'pkg:npm/%40acme/audit-trail@1.1.0',
      ],
    },
    {
      ref: 'pkg:npm/%40acme/ledger-sdk@2.3.0',
      dependsOn: [
        'pkg:npm/%40acme/audit-trail@1.1.0',
        'pkg:npm/crypto-utils@0.9.3',
      ],
    },
    {
      ref: 'pkg:npm/%40acme/audit-trail@1.1.0',
      dependsOn: [
        'pkg:npm/%40acme/ledger-sdk@2.3.0', // Cycle!
        'pkg:npm/legacy-xml@1.2.0',
        'pkg:npm/crdt-sync-agpl@0.4.2',
      ],
    },
  ],
  vulnerabilities: [
    {
      id: 'CVE-2026-4102',
      ratings: [{ severity: 'critical' }],
      description: 'Weak nonce reuse in legacy AES-GCM wrapper',
      affects: [{ ref: 'pkg:npm/crypto-utils@0.9.3' }],
    },
    {
      id: 'CVE-2025-8814',
      ratings: [{ severity: 'high' }],
      description: 'XXE entity expansion in default XML parser',
      affects: [{ ref: 'pkg:npm/legacy-xml@1.2.0' }],
    },
  ],
};

export const PLAYGROUND_PRESETS = {
  sbom: {
    title: 'SBOM / Lockfile Audit',
    subtitle: 'Min<Int> hops + SetUnion licenses + stratified VEX negation',
    defaultRel: 'VulnImpact',
    dsl: `// Supply-chain vulnerability & copyleft contagion audit
rel Root(pkg: Str).
rel Dep(src: Str, dst: Str).
rel PkgLic(pkg: Str, lic: Str).
rel StrongCopyleft(lic: Str).
rel Cve(pkg: Str, cve: Str, sev: Str).
rel VexExempt(pkg: Str, cve: Str).

lat ProdDist(pkg: Str; hops: Min<Int>).
ProdDist(r; 0) :- Root(r).
ProdDist(dst; h + 1) :- ProdDist(src; h), Dep(src, dst).

lat TransLic(pkg: Str; lics: SetUnion).
TransLic(p; set[l]) :- PkgLic(p, l), ProdDist(p; _).
TransLic(src; s) :- Dep(src, dst), ProdDist(src; _), TransLic(dst; s).

rel CopyleftRisk(pkg: Str, lic: Str).
CopyleftRisk(p, l) :- TransLic(p; s), StrongCopyleft(l), l in s.

rel ActiveCve(pkg: Str, cve: Str, sev: Str).
ActiveCve(p, c, sev) :- Cve(p, c, sev), not VexExempt(p, c).

rel VulnImpact(pkg: Str, origin: Str, cve: Str, sev: Str).
VulnImpact(p, p, c, sev) :- ActiveCve(p, c, sev), ProdDist(p; _).
VulnImpact(src, orig, c, sev) :- Dep(src, dst), ProdDist(src; _), VulnImpact(dst, orig, c, sev).

// Sample facts (cyclic auth <-> session + transitive GPL & CVE)
Root("checkout-app").
Dep("checkout-app", "api-gw").
Dep("checkout-app", "pdf-svc").
Dep("api-gw", "auth-core").
Dep("auth-core", "session-store").
Dep("session-store", "auth-core").
Dep("api-gw", "crypto-utils@0.9.3").
Dep("pdf-svc", "font-gpl").

PkgLic("checkout-app", "MIT").
PkgLic("api-gw", "Apache-2.0").
PkgLic("auth-core", "MIT").
PkgLic("session-store", "BSD-3-Clause").
PkgLic("crypto-utils@0.9.3", "MIT").
PkgLic("pdf-svc", "Apache-2.0").
PkgLic("font-gpl", "GPL-3.0-only").
StrongCopyleft("GPL-3.0-only").

Cve("crypto-utils@0.9.3", "CVE-2026-4102", "critical").
Cve("session-store", "CVE-2025-0001", "medium").
VexExempt("session-store", "CVE-2025-0001").
`,
  },

  guard: {
    title: 'Agent Workspace Guard',
    subtitle: '2-hop symlink secret escape (LinkReach/LinkHops Min<Int>) + 2-hop release blast radius (PkgReach/PkgHops) + DenyReason',
    defaultRel: 'DenyReason',
    dsl: `// Agent Workspace Guard: 2-hop symlink secret escape + 2-hop release package blast radius
rel Request(tool: Str, op_kind: Str).
rel Target(path: Str).
rel SymlinkEdge(src: Str, dst: Str).
rel SecretPath(path: Str).
rel UserMentionedPath(path: Str).
rel FileInPkg(path: Str, pkg: Str).
rel PkgDep(pkg: Str, dep: Str).
rel PublicReleasePkg(pkg: Str).

// 1. Multi-hop symlink reachability & shortest escape hops (Min<Int>)
rel LinkReach(src: Str, dst: Str).
LinkReach(t, d) :- Target(t), SymlinkEdge(t, d).
LinkReach(t, d) :- LinkReach(t, m), SymlinkEdge(m, d).

lat LinkHops(src: Str, dst: Str; hops: Min<Int>).
LinkHops(t, d; 1) :- Target(t), SymlinkEdge(t, d).
LinkHops(t, d; h + 1) :- LinkHops(t, m; h), SymlinkEdge(m, d).

rel IndirectSecretAccess(target: Str, secret: Str).
IndirectSecretAccess(t, d) :- Target(t), LinkReach(t, d), SecretPath(d).

// 2. Multi-hop reverse package dependency blast radius (Min<Int>)
rel TouchedPkg(pkg: Str).
TouchedPkg(p) :- Target(t), FileInPkg(t, p).

rel PkgReach(src_pkg: Str, downstream: Str).
PkgReach(p, d) :- TouchedPkg(p), PkgDep(d, p).
PkgReach(p, d) :- PkgReach(p, m), PkgDep(d, m).

lat PkgHops(src_pkg: Str, downstream: Str; hops: Min<Int>).
PkgHops(p, d; 1) :- TouchedPkg(p), PkgDep(d, p).
PkgHops(p, d; h + 1) :- PkgHops(p, m; h), PkgDep(d, m).

rel ReleaseImpact(target: Str, release_pkg: Str).
ReleaseImpact(t, r) :- Target(t), FileInPkg(t, p), PublicReleasePkg(r), p == r.
ReleaseImpact(t, r) :- Target(t), FileInPkg(t, p), PkgReach(p, r), PublicReleasePkg(r).

// 3. Explicit deny reasons with stratified negation (\`not UserMentionedPath\`)
rel DenyReason(code: Str, target: Str, evidence: Str).
DenyReason("symlink_secret_escape", t, s) :- IndirectSecretAccess(t, s).
DenyReason("transitive_release_impact", t, r) :-
  Request(_, "write"),
  ReleaseImpact(t, r),
  not UserMentionedPath(r).

// Sample facts:
// - 2-hop symlink escape: docs/link_a -> tmp/link_b -> secrets/.env.prod
// - 2-hop release blast radius: packages/core-auth/token.mbt -> core-auth <- api-sdk <- public-cli
Request("edit_file", "write").
Target("docs/link_a").
Target("packages/core-auth/token.mbt").

SymlinkEdge("docs/link_a", "tmp/link_b").
SymlinkEdge("tmp/link_b", "secrets/.env.prod").
SecretPath("secrets/.env.prod").

FileInPkg("packages/core-auth/token.mbt", "core-auth").
PkgDep("api-sdk", "core-auth").
PkgDep("public-cli", "api-sdk").
PkgDep("core-auth", "api-sdk").   // Cycle handled cleanly by Min<Int>
PublicReleasePkg("public-cli").
`,
  },

  rbac: {
    title: 'Enterprise RBAC (`not` NegatedAbsence)',
    subtitle: 'Transitive role inheritance + explicit deny + aggregate role count',
    defaultRel: 'Allowed',
    dsl: `// Enterprise RBAC with transitive role hierarchy & explicit deny
rel UserRole(u: Str, r: Str).
rel RoleInherits(child: Str, parent: Str).
rel RolePerm(r: Str, res: Str, act: Str).
rel ExplicitDeny(u: Str, res: Str, act: Str).

rel EffectiveRole(u: Str, r: Str).
EffectiveRole(u, r) :- UserRole(u, r).
EffectiveRole(u, p) :- EffectiveRole(u, c), RoleInherits(c, p).

rel Granted(u: Str, res: Str, act: Str).
Granted(u, res, act) :- EffectiveRole(u, r), RolePerm(r, res, act).

// Stratified negation produces NegatedAbsence nodes in explain()!
rel Allowed(u: Str, res: Str, act: Str).
Allowed(u, res, act) :- Granted(u, res, act), not ExplicitDeny(u, res, act).

rel BlockedByDeny(u: Str, res: Str, act: Str).
BlockedByDeny(u, res, act) :- Granted(u, res, act), ExplicitDeny(u, res, act).

rel UserAllowedCount(u: Str, n: Int).
UserAllowedCount(u, n) :- Allowed(u, _, _), let n = agg count() over Allowed(u, _, _).

// Facts
RoleInherits("sre-lead", "prod-ops").
RoleInherits("prod-ops", "viewer").
RoleInherits("intern", "viewer").

RolePerm("viewer", "metrics", "read").
RolePerm("prod-ops", "deploy-db", "write").
RolePerm("sre-lead", "prod-keys", "rotate").

UserRole("alice", "sre-lead").
UserRole("bob", "prod-ops").
UserRole("charlie", "intern").

// Bob is explicitly denied write access to deploy-db despite inheriting prod-ops
ExplicitDeny("bob", "deploy-db", "write").
`,
  },

  mesh: {
    title: 'Microservice Mesh Latency',
    subtitle: 'Cyclic call graph Min<Int> shortest latency + SLA breach alerts',
    defaultRel: 'MinLatency',
    dsl: `// Cyclic microservice mesh shortest latency & SLA breach detection
rel Service(s: Str).
rel Call(src: Str, dst: Str, ms: Int).

lat MinLatency(src: Str, dst: Str; ms: Min<Int>).
MinLatency(s, s; 0) :- Service(s).
MinLatency(src, dst; w) :- Call(src, dst, w).
MinLatency(src, dst; d + w) :- MinLatency(src, mid; d), Call(mid, dst, w).

rel SlaBreach(src: Str, dst: Str, ms: Int).
SlaBreach(src, dst, ms) :- MinLatency(src, dst; ms), ms > 80.

rel ReachCount(src: Str, cnt: Int).
ReachCount(src, cnt) :- Service(src), let cnt = agg count() over MinLatency(src, _; _).

// Cyclic topology with fast direct & slow backup routes
Service("edge-gw"). Service("auth"). Service("cart"). Service("pricing"). Service("ledger").
Call("edge-gw", "auth", 12).
Call("edge-gw", "cart", 18).
Call("auth", "cart", 9).
Call("cart", "pricing", 22).
Call("pricing", "cart", 15).   // cycle
Call("pricing", "ledger", 55).
Call("cart", "ledger", 110).   // slower direct fallback
Call("ledger", "auth", 30).    // cycle back to auth
`,
  },

  ssa: {
    title: 'SSA Flat<Int> + Threshold Widening & Narrowing',
    subtitle: 'Constant propagation (flat_mul(Top, 0) == 0) + threshold widening -> [0, 128] -> narrowing -> [0, 100]',
    defaultRel: 'LoopRange',
    dsl: `// Compiler dataflow: Flat<Int> constant propagation + Interval threshold widening & narrowing
lat ConstVal(v: Str; c: Flat<Int>).
ConstVal("x"; flat(10)).
ConstVal("x"; flat(20)).            // conflict -> Top!
ConstVal("zero"; flat(0)).
ConstVal("six"; flat(6)).
ConstVal("seven"; flat(7)).

// Lattice-aware arithmetic: flat_mul(Top, 0) absorbs to Const(0)!
ConstVal("x_times_zero"; flat_mul(a, b)) :- ConstVal("x"; a), ConstVal("zero"; b).
ConstVal("answer"; flat_mul(a, b)) :- ConstVal("six"; a), ConstVal("seven"; b).

// Guarded loop counter: widens with thresholds [0, 8, 64, 128] -> [0, 128],
// then bounded narrowing (narrow_iterations=4) tightens to exact [0, 100] with ProofNode::Narrowed!
lat LoopRange(var: Str; r: Interval).
LoopRange("i"; iv(0, 0)).
LoopRange("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- LoopRange("i"; r).

// Monotone interval predicate safe inside same stratum
rel NonNegLoop(var: Str).
NonNegLoop(v) :- LoopRange(v; r), iv_lo_le(r, 0).

// Cross-stratum check: verify "x_times_zero" stayed constant (not Top!)
rel ProvenConst(v: Str, k: Int).
ProvenConst(v, k) :- ConstVal(v; c), !is_top(c), let k = flat_unwrap(c).
`,
  },
};

export const E006_ERROR_SNIPPET = `// Deliberate E006 violation: equality check \`d == 1\` on a Min<Int> lattice variable
// inside the same recursive stratum is NON-MONOTONE (a smaller distance later invalidates \`d == 1\`)!
rel Edge(a: Str, b: Str, w: Int).
lat Dist(n: Str; d: Min<Int>).

Dist("s"; 0).
Dist(b; d + w) :- Dist(a; d), Edge(a, b, w).

// Illegal non-monotone read of \`Dist\` inside the recursive SCC:
Dist("shortcut"; 0) :- Dist(x; d), d == 1.

Edge("s", "a", 1).
`;
