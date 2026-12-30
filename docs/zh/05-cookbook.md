# 五大工业实战范例（Cookbook）

下面 5 个范例均从 `T01`–`T15` 黑盒验证套件提炼而来，完全只用 `wehhew/latticelog` 公开 API。每段代码都符合 MoonBit 1.0 语法，可直接复制运行，并能零警告通过 `@latticelog.validate_program(...)` 检查（无 E003/E006 报错）。

---

## 范例 1：企业 RBAC 权限审计 + `NegatedAbsence` 因果溯源

**业务痛点**：用户通过角色层级继承权限（`sre` 继承 `viewer`），显式拒绝规则必须一票否决授权，还要统计每位用户的有效权限数（包括权限为 `0` 的用户），并在合规审计时给出机器可验的证据图——既说明“靠哪条角色授权生效”，又证明“确实没有命中任何拒绝规则”。

本范例组合了递归角色展开、分层否定（`not ExplicitDeny`）、按用户计数（`agg count()`）与因果溯源图（`explain()`，输出 `NegatedAbsence` 节点和 O(1) `aggregates` 摘要）。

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

// Allowed: alice(read, write), bob(read)；UserAllowedCount: alice=2, bob=1, carol=0
let allowed = eng.query("Allowed")
let counts = eng.query("UserAllowedCount")

// 被拒决策 -> None；放行决策 -> 带 NegatedAbsence(ExplicitDeny) 的证据图
let denied_proof = eng.explain("Allowed", [Str("bob"), Str("prod-db"), Str("write")])
let grant_proof = eng.explain("Allowed", [Str("alice"), Str("prod-db"), Str("write")])
// 聚合结果 -> O(1) `aggregates` 摘要（`matched_count: 2`）
let count_proof = eng.explain("UserAllowedCount", [Str("alice"), Int(2L)])
```

**这套写法为什么稳**：
- `not ExplicitDeny(u, res, act)` 会在 `grant_proof` 里记下一条 `NegatedAbsence` 节点（`reason: "absent_in_stratum"`），明确证明低层不存在匹配的拒绝记录。
- `let n = agg count() over Allowed(u, _, _)` 会自动排到严格更高的阶段，等 `Allowed` 彻底算完再计数；没有任何权限的空分组（`"carol"`）自然得到 `0`。

---

## 范例 2：CycloneDX SBOM 漏洞最短跳数与开源协议传染

**业务痛点**：拿到一份嵌套很深的 CycloneDX JSON 软件物料清单（SBOM），只需挑出组件、依赖、许可证和漏洞字段——算出每个应用到每个 CVE 的最短依赖跳数，剔除已签 VEX 豁免的漏洞，标出间接引入了强传染协议（`GPL-3.0`）的所有包，并把每条告警的来龙去脉导出成证据图。

本范例用 `ShredSpec` 从嵌套 JSON 里按规则直抽字段（`pkg:npm/...` 里带 `:`、`/`、`@`、`.` 完全不用转义），用 `Min<Int>` 算最短漏洞跳数，用 `SetUnion` 合并传递协议集合，用 `not VexExempt` 过滤豁免项，再用 `explain()` 导出完整证据链。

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

let ingested : Int32 = eng.load_json_str_shred(sbom_json, spec) // 13 条事实
// 通过 VEX 豁免把 web-app 上的 CVE-2026-1234 标为不受影响
ignore(eng.add_fact("VexExempt", [Str("pkg:npm/web-app@1.0.0"), Str("CVE-2026-1234")]))
ignore(eng.run())

// ActiveVuln 保留 web-app 的 CVE-2026-9999（2 跳），排除已豁免的 CVE-2026-1234
let active = eng.query("ActiveVuln")
// CopyleftRisk 标出全部 4 个间接引入 GPL-3.0 的包
let copyleft = eng.query("CopyleftRisk")
// 因果链：crypto-core Advisory -> Depends -> VulnHop(..., 2) + NegatedAbsence(VexExempt)
let vuln_dag = eng.explain("ActiveVuln", [Str("pkg:npm/web-app@1.0.0"), Str("CVE-2026-9999"), Int(2L)])
// 拍平的 SetUnion 证据图，展示 web-app 合并出的 ["Apache-2.0", "GPL-3.0", "MIT"]
let lic_dag = eng.explain("EffLicenses", [Str("pkg:npm/web-app@1.0.0")])
```

**这套写法为什么稳**：
- 子规则 `licenses` 打开 `optional=true` 后，没有 `licenses` 字段的 `"pkg:npm/legacy-util@0.1.0"` 会静默跳过，但若字段类型写坏依然会立刻报错。
- `VulnHop`（`Min<Int>`）和 `EffLicenses`（`SetUnion`）在递归环（SCC）内部严格单调收敛；`ActiveVuln` 落在更高一层读取最终跳数 `h`，再安全执行 `not VexExempt`。

---

## 范例 3：有环微服务网格最短延迟 + 实时断链切备（`retract`）+ `FromRow`

**业务痛点**：微服务调用拓扑里有环路（`payments -> gateway`）。你需要实时算出任意两服务间的最低延迟，不经 JSON 中转直接读成 MoonBit 结构体；主链路突发故障后，在线删掉这条边重新收敛，并用 `explain()` 确认流量已准确切到备用路径。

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
    best_ms: rv.get_int64(2), // 第 2 列是 `Min<Int>` 格值列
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

// 零 JSON 类型化读取：Route("gateway", "payments") == 10 ms（走 "auth"）
let initial_routes : Array[RouteRow] = eng.query_typed_rows("Route")

// 模拟主链中断：移除 auth -> payments 边并重新收敛
let removed = eng.retract("Link", [Str("auth"), Str("payments"), Int(6L)])
ignore(eng.run())

// 自动切到备路：gateway -> fallback -> payments（17 ms）
let failover_routes : Array[RouteRow] = eng.query_typed_rows("Route")
let reroute_proof = eng.explain("Route", [Str("gateway"), Str("payments")])
// `reroute_proof` 显示经由 "fallback"、耗时 "17"，且产生 0 个 `LatticeJoin` 节点
```

**这套写法为什么稳**：
- 虽然 `payments -> gateway` 形成了环，但只要边权为正，绕环只会让总延迟变大，被 `Min<Int>` 的 `lattice_leq_vid` 直接丢弃，必然有限步停机。
- `retract` 会标记 `Link`/`Route` 依赖闭包在下次 `run()` 时精准重算：清掉过期推导行，从存活的 `Link` 事实重新播种，收敛到准确的备路 `17 ms`。

---

## 范例 4：编译器 SSA 常量传播（`Flat<Int>`）+ 区间加宽（`Interval`）+ JSON 配置审计

**业务痛点**：把两类高频静态分析放在一起演示：

- **A 部分（编译器 / IR 分析）**：追踪变量是否是已知常量（`Flat<Int>`，其中未知值 `Top` 乘 `0` 仍能折叠成 `0`！），并对不断自增的循环计数器（`i = 0, 1, 2, ...`）使用 `Interval` 区间加宽——超过阈值后自动把 `[0, 3]` 放宽到 `[0, +inf]` 防止死循环，同时产出 `Widened` 节点记录加宽现场。
- **B 部分（无结构 JSON 配置审计）**：审查任意服务配置，精准区分“没配 `ciphers` 键”、“配了空数组 `[]`”和“配了 `null`”三种完全不同的安全隐患。

### A 部分：SSA 常量传播与循环不变量加宽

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
    #|// 跨层提取：必须用 `!is_top(c)`（不要写 `not is_top(c)`）配合 `flat_unwrap(c)`
    #|Folded(v, k) :- Val(v; c), !is_top(c), let k = flat_unwrap(c).
    #|
    #|Range("i"; iv(0, 0)).
    #|Range("neg"; iv(-5, -1)).
    #|Range("i"; iv_add(r, iv(1, 1))) :- Range("i"; r).
    #|Range("scaled"; iv_mul(r, iv(2, 2))) :- Range("i"; r).
    #|
    #|// 跨层检查下界（遇到 `-inf` 或空区间时 `iv_lo(r)` 返回 Skip）
    #|SafeNonNeg(v) :- Range(v; r), iv_lo(r) >= 0.
  ),
)
let stats = eng.run()

// `Val`: phi=Top, unknown=Top, sum=30, zeroed=0（`flat_mul(Top, 0) == 0`！）
// `Folded`: [["sum", 30], ["x", 10], ["y", 20], ["z", 0], ["zeroed", 0]]
let folded = eng.query("Folded")

// `Range`: i=[0, +inf], scaled=[0, +inf], neg=[-5, -1]；stats.widening_applied() >= 1
// `SafeNonNeg`: [["i"], ["scaled"]]
let safe_vars = eng.query("SafeNonNeg")

// `widened_dag` 根节点类型为 "Widened"，包含精确快照：
//   prev_value:    {"$interval": {"lo": "0", "hi": "2"}}
//   trigger_value: {"$interval": {"lo": "1", "hi": "3"}}
//   joined_value:  {"$interval": {"lo": "0", "hi": "3"}}
//   widened_value: {"$interval": {"lo": "0", "hi": null}}
//   upgrades_count: 3, threshold_k: 2
let widened_dag = eng.explain("Range", [Str("i")])
```

> **为什么要拆成 `Folded` 和 `SafeNonNeg` 两张新表（分层提醒）**：`!is_top(c)`、`flat_unwrap(c)` 和 `iv_lo(r)` 属于非单调读取（`NonMono`）——随着格值继续上升，原本为真的判断可能会反过来变假。把它们放到下游新表里，引擎就会等 `Val` 和 `Range` 各自的递归环彻底收敛后再执行，保证 100% 通过 E006 检查。

### B 部分：无须写结构的 JSON 配置审计（区分缺键、`[]` 与 `null`）

直接用 `load_json_str_doc` 把三份服务配置拆进 4 张通用表，写 3 条规则就能把缺键、空数组和 `null` 分别抓出来：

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

## 范例 5：用 `fork()` 做隔离的 What-If 断链推演

**业务痛点**：线上最短路引擎已经在对外提供 `Dist("api", "db") == 9`（途经 `auth`）。值班同学想连续问两个 What-If 问题——“如果 `auth -> db` 这一跳断了会怎样？”以及“如果随后再加一条更便宜的 `api -> db` 旁路会怎样？”——同时绝不能改动仍在给其他请求查询的线上引擎。

`Engine::fork()` 会做出一份隔离的深拷贝。子引擎上的改动（`retract`、`add_fact`、`run()`）不会写回父引擎。范例 3 在线上引擎上直接 `retract` 并就地切备。本范例把线上答案冻住，只在可丢弃的副本上试算。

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
// Dist: api->auth=5, api->db=9（途经 auth）, auth->db=4
let live_paths = live.query("Dist")
// 线上 Dist("api", "db") 的证据图：RuleDerivation，值为 "9"
//   前提：Dist("api", "auth")=5 + Link("auth", "db", 4)
let live_proof = live.explain("Dist", [Str("api"), Str("db")])

// What-If 1：在隔离副本上撤掉 auth -> db 这一跳
let outage = live.fork()
ignore(outage.retract("Link", [Str("auth"), Str("db"), Int(4L)]))
ignore(outage.run())
// 子引擎 Dist: api->auth=5, api->db=20（直连 Link）。auth->db 已消失。
let outage_paths = outage.query("Dist")
// 子引擎 Dist("api", "db") 的证据图：RuleDerivation，值为 "20"
//   前提：EdbFact Link("api", "db", 20)
let outage_proof = outage.explain("Dist", [Str("api"), Str("db")])
// 父引擎未被改动：Dist("api", "db") 仍是 9
let live_after_outage = live.query("Dist")

// What-If 2：再 fork 一层并加入更便宜的旁路；断链副本与线上引擎都保持原样
let bypass = outage.fork()
ignore(bypass.add_fact("Link", [Str("api"), Str("db"), Int(3L)]))
ignore(bypass.run())
// 孙引擎 Dist("api", "db") == 3；断链副本仍是 20；线上引擎仍是 9
let bypass_paths = bypass.query("Dist")
```

**这套写法为什么稳**：
- `fork()` 会深拷贝表、索引、`ValTable`、`ProofArena`、模式和规则。子引擎撤回 `Link("auth", "db", 4)` 并重新 `run()` 之后，父引擎仍返回原来的 3 行 `Dist`，其中包括 `api -> db = 9`。
- 在线上引擎调用 `explain("Dist", [Str("api"), Str("db")])` 会走出 `api -> auth -> db`，并记下值 `"9"`。同一调用在断链子引擎上则记下幸存直连 `Link` 的值 `"20"`。只传入两个键列。
- 从断链子引擎再 `fork()` 一次，就可以 `add_fact` 一条代价为 `3` 的旁路。孙引擎收敛到 `3`；断链子引擎仍是 `20`；线上父引擎仍是 `9`。
- 若源引擎处于 aborted 锁定，`fork()` 会报 `E018`。请在一次成功的 `run()` 之后、引擎健康时再调用。中止与恢复步骤见 [手册 06](06-architecture-and-budgets.md)。

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [因果溯源图（`explain()`）、JSON 桥接与零 JSON 快速读取](04-provenance-json-rowview.md)
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md) *（当前页面）*
- **06** · [引擎内部原理、Wasm32 内存预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [核心包 API 与语法速查（`datalog-reference.md`）](datalog-reference.md)
