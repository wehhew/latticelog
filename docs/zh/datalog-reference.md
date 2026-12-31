# `wehhew/latticelog`

纯 **MoonBit 1.0** 编写的 **Lattice Datalog（带自动合并值的规则推理引擎）**——零外部依赖，在 `wasm-gc` / `wasm` / `js` / `native` 四个目标端下计算结果完全一致。

你只需要写几行声明式规则，引擎就能在有环图、权限树或嵌套 JSON 上自动合并最短路径、集合和数值区间；遇到循环里会算错的危险写法会在运行前直接报 `E006` 拦下；查询结果可以直接读进 MoonBit 结构体（`RowView`/`FromRow`），任意一条推导结论都能用 `explain()` 导出一步步可追溯的 JSON 证据图。

- **`wehhew/latticelog`** — 规则解析器、静态类型与 `E006` 循环安全检查器、增量收敛引擎（每轮只处理新变化的数据）、`explain()` 证据图导出（自动回收过期节点）、零 JSON `RowView`/`FromRow` 读取，以及无损 JSON 导入工具。
- **`wehhew/latticelog/lattice`** — 可脱离规则引擎单独复用的格组件包，内置 `MinInt` / `MaxInt` / `SetUnion` / `Interval` 等 9 种标准格、防溢出区间算术与公理自检工具（详见 [`wehhew/latticelog/lattice` 独立格包指南](lattice-reference.md)）。
- **在线文档、演练场与 JS/TS SDK**：[在线双语文档站](https://wehhew.github.io/latticelog/zh/) | [在线离线 Playground（Wasm-GC）](https://wehhew.github.io/latticelog/playground/?lang=zh) | [`@latticelog/core` (npm)](https://www.npmjs.com/package/@latticelog/core)（`npm install @latticelog/core`）

---

## 文档与专题手册导航

| 专题手册 | 你将学到 |
| :--- | :--- |
| **[01. 快速上手与 10 分钟心智模型](01-getting-started.md)** | `rel`（普通关系表）与 `lat`（格表）的区别、为什么“缺键 = `Bottom`”、什么时候该选 Lattice Datalog 而不是 SQL 或手写图循环、首个完整程序与 CI `validate_program` 静态检查 |
| **[02. DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)** | 9 种内置统一提升格的选型策略、自定义 `LatticeOps` 与 `check_lattice_laws` 公理自检、`agg` 分层聚合、无环 `let` 绑定，以及 Kleene 三值逻辑 `Skip` |
| **[03. E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)** | `E001`–`E019` 全量错误码速查 + 6 个高频 `^~~~` 报错反例与精确拆层修复方法 |
| **[04. 溯源 DAG、JSON 桥接与 `FromRow`](04-provenance-json-rowview.md)** | `explain()` 6 类 JSON 节点协议（含 `Narrowed`）、`ShredSpec` + `Coalesce` 选择性拆解、4 表无 Schema `load_json_doc`、无损 `Int64` 编解码与零 JSON `RowView` 性能对比 |
| **[05. 五大工业实战范例（Cookbook）](05-cookbook.md)** | 5 套完整落地案例：企业 RBAC 权限审计、CycloneDX SBOM 漏洞与许可证传染、有环微服务最短延迟与故障切换、SSA `Flat<Int>` 常量传播 + `Interval` 循环加宽、`fork()` 隔离 What-If 断链推演 |
| **[06. 内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)** | `ValId` 值驻留、列式（SoA）`Table`、`FlatHashIndex`、`EpochWindow`、`ProofArena` 标记-压缩回收、6 项资源硬预算调优与 `aborted` 事务锁恢复 |
| **[07. 生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)** | 看清 `datalog/` 内核如何零污染驱动浏览器 Playground、`@latticelog/core` npm SDK、`wehhew/latticelog-mcp` 与仓内 `tools/*` |
| **[08. 术语表与速查手册](08-glossary-and-cheatsheet.md)** | 常用术语、DSL/API 速查、`E001`–`E019` 一览，以及阅读手册时最常见的疑问 |
| **[`wehhew/latticelog/lattice` 独立格包指南](lattice-reference.md)** | 不引入 Datalog 引擎，单独复用数学格、饱和 `Interval` 区间算术与代数公理检验器 |

---

## 安装与引入

```bash
moon add wehhew/latticelog
```

在你的 `moon.pkg` 中引入：

```moonbit
import {
  "wehhew/latticelog",
}
```

---

## 快速开始

以下示例仅使用公开 API，可直接复制运行（在带环有向图上求最短路径，并导出推导溯源图）：

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
eng.load_program(
  (
    #|rel Link(u: Str, v: Str, cost: Int).
    #|lat Dist(u: Str, v: Str; best: Min<Int>).
    #|Link("s", "a", 5). Link("a", "t", 5). Link("s", "t", 20). Link("t", "s", 2).
    #|Dist(u, v; c) :- Link(u, v, c).
    #|Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
  ),
)
let stats = eng.run()
// 查询所有存活结果，严格按规范逻辑主键顺序排列
let rows = eng.query("Dist")
// 导出平坦化、已去重的 JSON 溯源图（Proof DAG），解释为何 Dist("s", "t") == 10
let proof = eng.explain("Dist", [Str("s"), Str("t")])
```

---

## 为什么采用运行期 DSL（无需过程宏）+ `validate_program` 最佳实践

MoonBit 并不需要依赖过程宏来承载表达力强的逻辑推理引擎。`latticelog` 刻意选择在运行期解析并编译 Datalog DSL，主要出于两点工程考量：

- **规则热加载与多租户策略**：业务应用可以在运行期间动态加载、校验并增量追加新规则（`Engine::load_program`），不必重新编译宿主二进制程序。
- **精准的源码定位报错**：每一条语法错误、类型冲突（`E004`）、范围受限违规（`E002`，结论变量未在肯定条件中取得具体值）、分层冲突（`E003`）以及非单调格读取（`E006`），都通过 `err.format_diagnostic()` 输出精确的行列定位、`^~~~` 下划线标红，以及基于编辑距离的拼写纠错建议。
- **CI 阶段静态防线写法**：对于写死在代码里的静态策略字符串，只需加一段 3 行单元测试调用 `@latticelog.validate_program(MY_RULES)`，就能在 `moon test` 阶段提前拦截表结构、类型和 E006 问题：

```moonbit
test "validate embedded policy rules" {
  let plan = @latticelog.validate_program(POLICY_DSL)
  assert_true(plan.strata.length() >= 1)
}
```

如果规则用到了自定义格或自定义函数，可直接使用 `validate_program_with(source, custom_lattices=[...], custom_fns=[(name, arity, is_monotone)])` 进行纯静态校验，无需提前构造运行期闭包；面向 IDE/LSP 或 CI 需要单次扫描收集多条独立语法、类型、分层（`E003`）与单调性（`E006`）错误并获取 `rel`/`lat` 精确声明位置（`RelDeclSpan`）的场景，可调用 `validate_program_diagnostics(source, custom_lattices=..., custom_fns=...)`，返回可 JSON 序列化的 `DiagnosticReport { plan, diagnostics, decl_spans }`。此外 `Value` 已实现 `Show`（支持 `val.to_string()` 与字符串插值）。

---

## DSL 语法速查

| 语法结构 | 写法示例 | 说明 |
| :--- | :--- | :--- |
| 关系表声明 | `rel Edge(u: Str, v: Str, w: Int).` | 普通集合表；允许 0 列无参标记表，例如 `rel HasCycle().` |
| 格表声明 | `lat Dist(u: Str, v: Str; cost: Min<Int>).` | 必须用分号 `;` 把前面的主键列和后面的格值列隔开；允许 0 主键全局单值格表，如 `lat Alert(; flag: BoolOr).` |
| 列类型（`ColType`） | `Int`, `Float`, `Bool`, `Str`, `Set`, `Interval`, `Any` | 没有 SQL 里的 `NULL`；查不到某个主键即代表格底值 `Bottom` |
| 原始事实 | `Edge("a", "b", 4).` / `Dist("a", "b"; 4).` | 支持常量表达式（例如 `iv(0, 10)`、`set[1, 2]`） |
| 推导规则 | `Head(...) :- Body1, Body2, ... .` | 必须满足范围受限（`E002`，结论里的变量必须在肯定条件中绑定）和分层规则（`E003`/`E006`） |
| 规则注解 | `@rule("stable.id") Head(...) :- Body.` | 可选非空稳定规则 ID，原样输出到 `explain()` 溯源图 `RuleDerivation.rule_name`；未加注解的规则保持原有源码切片 |
| 分层否定 | `not Blocked(x)` / `not Score(x; 99)` | “分层”指先等被否定表整张算完再做判断；`not Atom(...)` 专用于表记录否定，布尔值取反请用 `!expr` |
| 无环 `let` 绑定 | `let next = d + w` | 多个 `let` 之间不能循环引用（构成无环图 DAG）；算出的普通离散变量可以直接和肯定条件（`PosAtom`）的列做等值匹配（`CheckLetEq`） |
| 分层聚合 | `let n = agg count() over Edge(x, _)` | 支持 `count()`、`count_distinct(col)`、`sum(col)`、`min(col)`、`max(col)`、`collect_set(col)`。空分组时 `count`/`count_distinct`/`sum`/`collect_set` 分别绑定为 `0`/`0`/`0` 或 `0.0`/`set[]`，`min`/`max` 则跳过当前规则。`Int` 求和采用 128 位精确累加器防溢出；`Float` 求和严格按规范逻辑主键序从左到右累加；`collect_set` 受 `MAX_SET_DEPTH = 64` 与 `max_arena_cells` 预算保护 |
| 集合与特殊字面量 | `set[1, 2]`, `Top`, `IntervalEmpty` | `Top` 只允许出现在 `Flat<T>` 格值位置；`IntervalEmpty` 是 `Interval` 合并时的单位元（与任意区间合并仍得原区间）；嵌套 `Set` 深度上限为 `64` |
| Kleene 三值逻辑 `Skip` | `iv_lo`, `iv_hi`, `flat_unwrap`, `parse_int`, 空分组 `min`/`max` | 拆包或解析无有效结果时，不抛错而是产出“跳过态 `Skip`”，直接忽略当前这组变量绑定（满足 `Skip \|\| true == true`、`false && Skip == false`、`!Skip == Skip`），绝不会在取反后误翻成 `true` |

---

## 内置与自定义格速查（10 大类）

**格（Lattice）** 是一套带有“大小方向”和“合并规则 `join`”的值域：当同一个主键收到多条推导结果时，引擎按合并规则自动收敛为一个更优/包含更多信息的值。

`latticelog` 中所有格都在最底层统一向上“抬升”了一级，引入内部底值 `VAL_BOTTOM` 表示“该主键目前还没有记录”。表中“**同 SCC 的 E006 单调性守卫**”指的是：在互相依赖成环的同一计算层（强连通分量 SCC）里，哪些运算属于“只会朝收敛方向推进、不会中途反悔”的安全操作，哪些必须等环路算完后放到下一层再执行：

| DSL 类型 | 元素类型 | 偏序方向 / `join` 合并方式 | 加宽（Widening） | 同 SCC 的 E006 单调性守卫 |
| :--- | :--- | :--- | :--- | :--- |
| `Min<Int>` | `Int` | 越小越优（`min`） | 无 | `d + c`（`c` 为离散值；带环图要确保 `c >= 0` 才能终止）、`d * k`（`k >= 0`）、`d <= k` 单调；`d >= k` 必须放到下一层 |
| `Max<Int>` | `Int` | 越大越优（`max`） | 无 | `d + c`、`d * k`（`k >= 0`）、`d >= k` 单调；`d <= k` 必须放到下一层 |
| `Min<Float>` | `Float` | 有限规范浮点数（`-0.0 -> +0.0`），取 `min` | 无 | 单调方向与 `Min<Int>` 相同 |
| `Max<Float>` | `Float` | 有限规范浮点数，取 `max` | 无 | 单调方向与 `Max<Int>` 相同 |
| `BoolOr` | `Bool` | `false < true`（逻辑或 `\|\|`） | 无 | 过滤条件中裸写 `b` 或 `b == true` 单调 |
| `BoolAnd` | `Bool` | `true < false`（逻辑与 `&&`） | 无 | 过滤条件中 `!b` 或 `b == false` 单调；裸写 `b` 非单调 |
| `SetUnion` | `Set` | 子集包含关系（求并集 `union`） | 无 | `x in s`、`is_subset(discrete_set, s)`（`Mono(BoolOr)`）、`union(s, t)`、`intersect(s, t)`、`diff(s, discrete_set)`、`size(s) >= k` 单调；`is_subset(s, _)`、`diff(_, s)`、`size(s) <= k`、`not in` 必须放到下一层 |
| `Flat<T>` | `T` + `Top` | `Const(v) < Top`（两个不同常量冲突合并为 `Top`） | 无 | `is_top(c)`、`c == Top`、`flat_{add,sub,mul}` 单调；`flat(x)` / `flat_unwrap(c)` 必须放到下一层 |
| `Interval` | `Interval` | `Empty < [lo, hi]`（取能包住两者的最小凸包区间） | Cousot 加宽（可选 `widen_thresholds` 阈值加宽 + 有界 `narrow_iterations` 窄化） | `iv_{add,sub,mul,meet,join}`、`iv_lo_le`、`iv_hi_ge`、`iv_contains`、`iv_not_empty` 单调；`iv` / `iv_point` / `iv_{le,ge,lt,gt}` / `iv_lo` / `iv_hi` / `iv_is_empty` / `iv_is_bounded` 必须放到下一层 |
| `CustomName` | 用户自定义 `Value` | 通过 `Engine::register_lattice` 注册 | 可选 `widen`（校验扩张性）与 `narrow`（校验 `rhs <= n <= old`）回调 | 自定义单调函数通过 `register_fn(..., is_monotone=true)` 注册 |

> **说明（`SetUnion`）：** `x in s` 是**布尔成员判定过滤器**（`x` 必须已由正向原子或 `let` 绑定），不是集合展开生成器——在 `let parts = str_split_set(...)` 之后对未绑定的 `t` 写 `t in parts` 会报 `E002`。

---

## 内置函数速查（共 51 个）

| 分类 | 函数（名称 / 参数） |
| :--- | :--- |
| **区间 `Interval`（21 个）** | `iv(lo, hi)`\*、`iv_point(x)`\*、`iv_empty()`、`iv_top()`、`iv_le(k)`\*、`iv_ge(k)`\*、`iv_lt(k)`\*（`INT64_MIN -> Empty`）、`iv_gt(k)`\*（`INT64_MAX -> Empty`）、`iv_meet(a, b)`、`iv_join(a, b)`、`iv_lo_le(iv, k)`、`iv_hi_ge(iv, k)`、`iv_contains(iv, k)`、`iv_not_empty(iv)`、`iv_is_empty(iv)`\*、`iv_is_bounded(iv)`\*、`iv_lo(iv)`\*（可能产出 `Skip`）、`iv_hi(iv)`\*（可能产出 `Skip`）、`iv_add(a, b)`、`iv_sub(a, b)`、`iv_mul(a, b)`（基于 `UInt64` 外扩饱和到 `±inf`，且 `0 * ±inf = 0`） |
| **集合 `Set`（5 个）** | `union(a, b)`、`intersect(a, b)`、`diff(a, b)`（当 `b` 为离散值时对 `a` 单调）、`is_subset(a, b)`（当 `a` 为离散值时对 `b` 单调 `Mono(BoolOr)`；对 `a` 反单调）、`size(s)`（作用在 `SetUnion` 上呈 `Mono(MaxInt)` 单调性） |
| **平坦格 `Flat`（6 个）** | `is_top(x)`、`flat(x)`\*、`flat_unwrap(x)`\*（遇到 `Top` 产出 `Skip`）、`flat_add(a, b)`、`flat_sub(a, b)`、`flat_mul(a, b)`（满足 `flat_mul(Top, 0) == 0`） |
| **数值、字符串与转换（19 个）** | `to_float(x)`、`to_int(x)`（严格检查范围 `[-2^63, 2^63)`）、`abs(x)`\*（支持 `Int`/`Float`）、`min_val(a, b)`、`max_val(a, b)`、`str_len(s)`\*（UTF-16 码元计数，O(1)）、`str_concat(a, b)`\*、`str_contains(s, sub)`\*、`str_starts_with(s, pfx)`\*、`str_ends_with(s, suf)`\*、`str_lower(s)`\*（纯 ASCII `'A'..'Z'`）、`str_upper(s)`\*（纯 ASCII `'a'..'z'`）、`str_trim(s)`\*（纯 ASCII `' '`/`'\t'`/`'\n'`/`'\r'`）、`str_index_of(s, sub)`\*（`"" -> 0`，未找到 `-> -1`）、`str_last_index_of(s, sub)`\*（`"" -> len`，未找到 `-> -1`）、`str_slice(s, start, end)`\*（按 UTF-16 夹紧 `[start, end)`）、`str_split_set(s, sep)`\*（去重 `Set`；`sep == ""` 按 Unicode 标量单元拆分且保留孤立代理、`"" -> set[]`）、`to_str(v)`\*（任意值；`Str` 原样返回不加引号；`-0.0 -> "0"`；受 `max_string_bytes` 实时守卫）、`parse_int(s)`\*（严格纯 ASCII `^[+-]?[0-9]+$`，非法或溢出返回 `Skip`） |

> \* 标注 `*` 的函数严格只接收离散参数（普通关系列、常量或上层已算完的固定值）；如果在同一个循环层（SCC）内把仍在迭代更新的格值直接传给它们，会判定为 `NonMono` 并由 `E006` 静态拦下。所有构造字符串/集合的内置函数均受 `max_string_bytes` / `max_arena_cells` 预算保护。`v0.2.0` 起 5 个演进型公开枚举（`AggOp`、`ColType`、`LatticeKind`、`ShredStep`、`ShredExpr`，以及已有的 `ErrorKind`）标记 `#non_exhaustive`；`Value`（9 变体）与 `JsonIntEncoding` 保持穷举。

---

## 零 JSON 强类型读取（`RowView` + `FromRow`）

如果追求极致查询吞吐，或者你的目标结构体同时混用了 `Int32` 和 `Int64`、不希望经过 JSON 编解码来回中转，直接为结构体实现 `FromRow` 即可。每一个 `RowView` 都会捕获当前行的不可变快照并持有对应的 `ValTable`（值驻留池），因此就算后续调用了 `clear_derived()` 或 `reset()`，已经取出的 `RowView` 依然完全安全有效：

```moonbit
struct AuditRow {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

impl @latticelog.FromRow for AuditRow with fn from_row(rv) {
  {
    service_id: rv.get_int32(0),
    trace_id: rv.get_int64(1),
    name: rv.get_str(2),
    latency_ms: rv.get_float(3),
  }
}

let rows : Array[AuditRow] = eng.query_typed_rows("Audit")
```

---

## 推导溯源 JSON DAG（Why-Provenance 与 `explain()`）

通过 `EngineConfig::new(enable_provenance=true)` 开启推导溯源（默认为 `false`，关闭时零额外内存开销）。调用 `Engine::explain(rel, key)` 会以非递归迭代方式导出一份平坦化、已去重的 JSON 因果有向无环图（DAG，`version: 1`，并严格满足子节点编号小于父节点 `0 <= child < parent`，按 ID 从小到大就是完整的推导链）：

```json
{
  "version": 1,
  "root": 4,
  "nodes": {
    "0": { "type": "EdbFact", "rel": "UserRole", "key": ["alice", "sre"], "epoch": 1 },
    "1": { "type": "EdbFact", "rel": "RoleGrant", "key": ["sre", "prod-db", "write"], "epoch": 1 },
    "2": {
      "type": "RuleDerivation",
      "rule_id": 0,
      "rule_name": "EffRole(u, r) :- UserRole(u, r).",
      "head": { "rel": "EffRole", "key": ["alice", "sre"] },
      "premises": [0],
      "negations": [],
      "aggregates": []
    },
    "3": {
      "type": "NegatedAbsence",
      "rel": "ExplicitDeny",
      "key_pattern": ["alice", "prod-db", "write"],
      "stratum": 0,
      "epoch": 1,
      "reason": "absent_in_stratum"
    },
    "4": {
      "type": "RuleDerivation",
      "rule_id": 2,
      "rule_name": "Allowed(u, res, act) :- EffRole(u, r), RoleGrant(r, res, act), not ExplicitDeny(u, res, act).",
      "head": { "rel": "Allowed", "key": ["alice", "prod-db", "write"] },
      "premises": [2, 1],
      "negations": [3],
      "aggregates": []
    }
  }
}
```

- **6 类节点**：`EdbFact`（原始输入事实）、`RuleDerivation`（规则推导步骤，内含 O(1) 大小的 `aggregates` 聚合摘要，覆盖全部 6 种聚合）、平坦化 `LatticeJoin`（合并多个来源值的格汇合节点）、`Widened`（触发加宽记录，包含 `prev_value`、`trigger_value`、`joined_value`、`widened_value`、`upgrades_count`、`threshold_k`）、`Narrowed`（有界窄化收紧记录，包含 `prior_node`、`rhs_node`、`prior_value`、`rhs_value`、`narrowed_value`、`step`），以及 3 种状态的 `NegatedAbsence`（否定成立的精确原因：`absent_in_stratum` 带 `"_"` 通配符表示该层没有匹配记录、`bottom_value` 表示格值为底值、`value_mismatch` 带 `expected`/`actual` 表示实际值与预期不符）。
- **JSON 主键直接溯源（`v0.1.1`）**：`Engine::explain_json(rel, key_json, strict_keys=false)` 与 `Engine::explain_json_str(rel, key_json_str, strict_keys=false)` 支持位置数组 `[...]` 或命名对象 `{"col": ...}`（默认 `strict_keys=false` 可直接传入 `query_json` 返回的整行对象），全程纯只读解码、零 `ValTable` 写入。
- **无环 RC 内存安全**：溯源节点统一存放在只追加（append-only）的平坦整数句柄池 `ProofNodeId` Arena 中，节点之间仅用整数编号互相指向，从根本上杜绝引用计数（RC）循环引用；同时内置“先预留再读取”的按需标记-压缩回收（Mark-and-Compact GC），自动清理失效旧节点。

---

## JSON 事实桥接与无损 `Int64` 指南

所有从字符串加载 JSON 的接口都会启用 `@json.parse(..., preserve_number_repr=true)` 保留原始数字文本，再由精确的 RFC 8259 整数解析器解码——能够无损保留超出 JS 双精度安全范围（`±(2^53 + 1)` 直至 `INT64_MIN`/`INT64_MAX`）的 64 位整数；遇到小数或越界整数会以 `JsonPrecisionError` 报错拒绝，遇到 `NaN`/`±Inf` 则以 `FloatNonFinite` 报错拒绝。

1. **结构化行读写（`load_json_str_rows` / `query_json` / `query_typed`）**：
   - `query_json` 与 `query_typed` 默认使用 `int_encoding=AsString`（以字符串编码无损 `Int64`，与 MoonBit RC1 的 `Int64::from_json` 行为一致），导出 `Float` 时显式携带小数/指数 `repr`（如 `1.0`）以确保 `Any`/`Set` 列无损往返，并将孤立 UTF-16 代理码元替换为 `U+FFFD` 确保 `.stringify()` 在四端永不 Panic（无损读取孤立代理请走 `RowView::get_str` 或 `Engine::query`）。
   - 如果目标结构体同时混用了 `Int32`（需按 `AsNumber` 导出，系统会校验其落在 `±(2^53 - 1)` 精确范围内）与 `Int64`（`AsString`），可以通过 `col_encodings` 按列单独指定：

```moonbit
let encs : Map[String, @latticelog.JsonIntEncoding] = Map([])
encs["service_id"] = AsNumber
let typed : Array[AuditRowJson] = eng.query_typed(
  "Audit",
  int_encoding=AsString,
  col_encodings=encs,
)
```

2. **统一 `$` 哨兵编解码规则**（`query_json`、`load_json_rows` 与 `explain()` 三者共用）：
   - `IntervalEmpty` ↔ `{"$interval": "empty"}`
   - `Interval(lo, hi)` ↔ `{"$interval": {"lo": <int|null>, "hi": <int|null>}}`（这是整套协议中**唯一**允许出现 JSON `null` 的位置，用来表示无下界 `-∞` 或无上界 `+∞`）
   - `Top` ↔ `{"$top": true}`
   - `Custom(tag, payload)` ↔ `{"$custom": <Int32>, "payload": "<lowercase-hex>"}`
3. **按结构挑选字段的拆解器（`ShredSpec` / `ShredRule`）**：
   - 以非递归迭代方式把深层嵌套 JSON 文档（例如 CycloneDX SBOM 依赖清单）直接投影为精简关系表，支持 `Field`、`Index`、`EachElem`、`EachElemIndexed`、`EachEntry`、`bind`、`Path`、`Ctx`、`Const`、`SelfVal` 以及 `Coalesce([...])`（严格区分 `Found | BranchMiss | SkipRule`，`null` 节点遇 `Field`/`Path` 绝不伪造默认值，真实类型与精度错误绝不吞掉）。
4. **无 Schema 无损整文档入图（`load_json_str_doc`）**：
   - 仅在整棵文档遍历和预算校验全部成功后，才会自动声明 4 张防语义坍塌的关系表（`<prefix>j_node(id, kind, len)`、`j_val(id, val)`、`j_prop(obj_id, key, val_id)`、`j_elem(arr_id, idx, val_id)`），精准区分 `[]`、`{}`、`null`、键缺失、`0`、`0.0`、`"0"` 和 `false`。

---

## 资源预算、事务锁与增量计算语义

`EngineConfig::new(...)` 与 `EngineConfig::with_max_join_steps(...)` 提供 7 项面向 Wasm32 内存与 CPU 安全上限的硬预算控制（`max_iterations` 最大迭代轮数、`max_join_steps` 最大连接探测步数、`max_facts` 最大事实数、`max_arena_cells` 最大表单元数、`max_index_entries` 最大索引项数、`max_string_bytes` 最大字符串字节数、`max_proof_nodes` 最大溯源节点数），并支持配置 `widen_delay`（加宽触发延迟）、`widen_thresholds`（阈值加宽列表）、`narrow_iterations`（有界窄化步数）与 `enable_provenance`（溯源开关）：

- **原子化加载与写入**：`load_program`、`add_fact`、`add_facts`（单 epoch 原子批量写入）、`load_json_*` 任一环节出错都会干净回滚 `ValTable`（值驻留池），不会遗留半成品，也不会将引擎标记为 `aborted`。`register_lattice` / `register_fn` 与 `validate_program_with` 一致拒绝空名称（`E004`）。
- **零分配 `O(1)` 主键点查与 `needs_run()`**：可通过 `count_rows`、`contains_key`、`query_key` 与 `query_key_row` 以 `O(1)` 复杂度直接按主键查询（免全表排序，命中与未命中均零 `ValTable` 写入）；可通过 `needs_run()` 检测待重算层、回撤层或可加宽递归格（如递归 `Interval`）暂存在 EDB 中的未物化事实。
- **运行期事务锁与恢复**：如果在 `run()` 期间遇到算术故障（`/ 0`、`% 0`、`INT64_MIN / -1`、整数溢出、`NaN`/`±Inf`）或撞上任意一项预算红线（含通过 `RunStats::join_steps()` 与 `DatalogError::resource_limit_i64` 暴露的 `max_join_steps`），引擎会自动置位事务锁 `engine.is_aborted() == true`，防止读出不一致的中间结果；此时可在锁定态直接调用 `retract` / `retract_key` / `retract_key_json` / `retract_key_json_str`（均纯只读不分配新 `ValTable` 槽位）撤回问题原始事实（EDB），再执行 `clear_derived()` 即可解锁并重新干净运行。
- **隔离的 What-If 沙盒分叉（`Engine::fork()`）、原位池压缩（`Engine::compact_values()`）与 `reset()`**：`Engine::fork()` 会完整深拷贝全部可变底层表页、值驻留池、索引、分层状态、溯源节点与注册表（`aborted` 态报 `EngineAborted`），是临时 What-If 推演的首选方式。若在长驻流式服务中持续灌入并撤回大量新字符串、`SetUnion` 集合或 `Custom(Bytes)` 载荷，请定期调用 `Engine::compact_values()` 原位回收无引用的 `ValTable` 常量池而无需丢失活跃表、规则或 `explain()` 溯源图（`compact_values()` 天生 fork-safe 并切换全新 `ValTable` 以保障逃逸 `RowView` 安全；仅需清空全部模式与数据时才调用 `Engine::reset()`）。
- **增量、窄化与 E006 边界契约**：不含加宽格的计算层在 `add_fact` 后执行真正的半朴素增量推进，并跳过未受影响的底层（`RunStats::strata_evaluated()`）。含可加宽格（`Interval` 或自定义 `widen`）的递归层在上游变更时自动对其所在层及下游闭包做整层重算（`e0 + add_fact -> e1 == fresh(E0 ∪ E1)`）；开启 `narrow_iterations > 0` 时，有界窄化仅收紧可窄化格并保持健全的 Tarski 后不动点 $T_P(I^*) \sqsubseteq I^*$，不重算同 SCC 内的非窄化表。`E006` 保障无报错值域上的求值顺序合流性（且同 SCC 内禁止 `Flat<Any>` 进入 `flat_add`/`flat_sub`/`flat_mul`）；运行期算术错误（例如 `BoolOr` 短路 `v || (1 / 0 == 0)` 触发 `E010` 或 `Min<Int>` `INT64_MAX + 1` 触发 `E011`）严格遵循 fail-fast 立即中止。

---

## 四端性能基准（B1–B7）与 Wasm 产物体积

以下数据实测于 **`v0.2.0`**（`9b7b169`），通过 `moon bench --release` 跑在 **Intel Core i5-12500H，Windows 11，`moonc v1.0.0-rc1+3c0520448`**：

| 基准项 | 测试负载 | `wasm-gc` | `js` | `wasm` | `native` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **B1a** | 半朴素增量 `Engine` 有环最短路 SSSP（35 节点，105 边，1,225 对） | **1.23 ms** | **1.69 ms** | **3.08 ms** | **3.29 ms** |
| **B1b** | 洁净室朴素 Jacobi `RefOracle`（同一 35 节点 SSSP） | 76.95 ms（**62.6×**） | 135.44 ms（**80.1×**） | 269.27 ms（**87.4×**） | 271.48 ms（**82.5×**） |
| **B2a** | 80 节点有环图传递闭包（160 边 -> 6,400 元组） | **1.71 ms** | **2.43 ms** | **3.33 ms** | **3.26 ms** |
| **B2b** | 倾斜 Hub Andersen 三路指针分析（500 对象，含 `DedupCut`） | **7.35 ms** | **10.99 ms** | **16.60 ms** | **10.97 ms** |
| **B3a** | 50 变量 `Interval` 循环加宽收敛（`widen_delay=3`） | **141.67 µs** | **319.76 µs** | **556.31 µs** | **512.55 µs** |
| **B3b-1** | 冷启动 50 节点双层 `Min<Int>` SSSP + `HotReach` | **1.07 ms** | **1.87 ms** | **2.54 ms** | **2.84 ms** |
| **B3b-2** | 增量 `Min<Int>` SSSP 单条捷径 `add_fact + run` | **909.21 µs** | **1.20 ms** | **1.56 ms** | **1.85 ms** |
| **B3b-3** | 上层增量 `add_fact` 直接跳过底层 SSSP 重算 | **39.52 µs**（27.1×） | **51.97 µs**（36.0×） | **60.34 µs**（42.1×） | **29.62 µs**（95.9×） |
| **B4-off / on** | 40 节点 SSSP + `SetUnion`（`provenance=false` vs `true`） | 694 µs / 976 µs（+41%） | 1.05 ms / 1.77 ms（+69%） | 1.64 ms / 2.29 ms（+40%） | 1.81 ms / 2.61 ms（+44%） |
| **B4-explain** | 冷导出 `explain()` JSON 溯源图（8 跳 SSSP `0 -> 20`） | **7.31 µs** | **15.39 µs** | **24.25 µs** | **27.47 µs** |
| **B5-shred** | 200 组件 CycloneDX SBOM `load_json_str_shred` + 不动点推导 | **376.84 µs** | **696.21 µs** | **1.12 ms** | **968.14 µs** |
| **B5-rowview** | 1,000 行混合 `Int32`/`Int64` 经 `query_typed_rows`（`RowView`）读取 | **87.25 µs**（**4.8×**） | **128.58 µs**（**7.4×**） | **233.83 µs**（**5.6×**） | **324.61 µs**（**4.2×**） |
| **B5-typed** | 1,000 行混合 `Int32`/`Int64` 经 `query_typed`（JSON）读取 | 418.84 µs | 956.40 µs | 1.30 ms | 1.36 ms |
| **B7-widen** | 50 变量带守卫 `Interval` 分析（`narrow_iterations=0`） | **181.20 µs** | **459.65 µs** | **723.83 µs** | **681.87 µs** |
| **B7-narrow** | 50 变量带守卫 `Interval` 分析（`narrow_iterations=4`） | **244.08 µs** | **623.06 µs** | **959.87 µs** | **910.25 µs** |
| **B7-thresh** | 50 变量带守卫 `Interval`（`widen_thresholds` + `narrow_iterations=4`） | **304.27 µs** | **791.04 µs** | **1.24 ms** | **1.20 ms** |

**Release Wasm 产物体积**（实测于 **`v0.2.2`**，复现命令 `python3 scripts/measure_wasm_size.py`，**`moonc v1.0.0-rc3`**、Linux `zlib 1.3.1`，十进制 `1 KB = 1,000 B`，完整调用全量公开 API 的裸引擎探针，零 `BigInt`/`quickcheck` 依赖泄漏；raw `.wasm` 字节跨 OS 完全一致，`gzip` level 9 字节随宿主 `zlib` 实现略有差异）：
- `wasm-gc --release --strip`：**473.5 KB raw / 181.8 KB gz9**；不含 `Int64::from_json` 路径（`no_i64_fromjson`）：**467.2 KB raw / 178.2 KB gz9**
- `wasm --release --strip`：**482.6 KB raw / 199.4 KB gz9**（gz9 较 `moonc v1.0.0-rc2` 的 `555.4 KB / 247.5 KB` 下降 **`-19.4%`**）；不含 `Int64::from_json` 路径（`no_i64_fromjson`）：**474.0 KB raw / 195.9 KB gz9**

本地复现命令：

```bash
moon bench --release --target wasm-gc
moon bench --release --target js
moon bench --release --target wasm
moon bench --release --target native
python3 scripts/measure_wasm_size.py
```

---

## 与 MoonBit 生态现有 Datalog 包的对比

截至 2026 年 12 月 `mooncakes.io` 生态现状，`wehhew/latticelog` 是 MoonBit 生态首个通用 **Lattice Datalog** 引擎（支持 Flix/Ascent 风格统一提升格、阈值加宽与有界窄化、E006 单调性分层检查、Why-Provenance 溯源图以及四端同源确定性编译）：

| 能力维度 | `wehhew/latticelog` | `haol-05/moondatalog` | `icyaaaww/moondelta` |
| :--- | :--- | :--- | :--- |
| **核心模型** | 通用 **Lattice Datalog**（9 种内置统一提升格 + 自定义 `LatticeOps` + 阈值加宽与有界窄化） | 经典批处理 Datalog（仅支持纯集合，不含格计算） | 基于字符串元组的正 Datalog |
| **语言与检查能力** | 运行期 DSL + `^~~~` 源码诊断、E006 单调性分层检查、分层 `not`、无环 `let`、`agg`（`count`/`count_distinct`/`sum`/`min`/`max`/`collect_set`）、51 个内置函数 | 分层 `not`、基础算术、`count`/`sum`/`min`/`max`/`avg`、附带 `moon prove` 辅助引理 | 纯编程 API 构图（不支持 DSL、`not`、算术、聚合或动态更新规则） |
| **增量与删除策略** | 非加宽层执行半朴素增量 `add_fact` + `Engine::fork()` 沙盒隔离；`retract` 与可加宽递归层执行受影响分层传递闭包重算 | 全量批处理重算 | 纯正 Datalog 细粒度 **DRed**（Delete-and-Rederive，先删受影响结论再尝试重推）增量删除 |
| **溯源与数据桥接** | 平坦 JSON Why-Provenance DAG（6 类节点含 `Narrowed` + 标记-压缩回收）、零 JSON `RowView`/`FromRow`、无损 RFC 8259 JSON 桥接（`ShredSpec` + `Coalesce`、`load_json_doc`） | 无 | 无 |
| **目标端与依赖** | 四端确定性（`wasm-gc` / `wasm` / `js` / `native`，Linux + Windows 四端 CI），零第三方依赖，64 位 Soufflé + 纯 Python Lattice 预言机双异构差分 CI | 偏向 `wasm`，依赖 `moonbitlang/x` | `wasm-gc` |

> **适用边界说明**：针对“纯正 Datalog 场景下删除单条原始事实”的细分需求，`icyaaaww/moondelta` 实现了专用的 DRed（删除并重推）算法。`latticelog` `v0.2.x` 为了在格加宽/窄化、分层否定与聚合规则并存时严守语义绝对一致，在 `retract` 与可加宽递归层有意选择了“受影响分层传递闭包重算”；支持格语义的 DRed 增量删除已规划在 `v0.3.0` 中实现。

---

## 开源协议

本项目采用 **Apache License 2.0** 协议（详见 [`LICENSE`](https://github.com/wehhew/latticelog/blob/main/LICENSE)）。
