# 快速上手与 10 分钟心智模型

`wehhew/latticelog` 是一个纯 **MoonBit 1.0** 写的规则推理引擎（**Lattice Datalog**），零第三方依赖，在 `wasm-gc`、`wasm`、`js`、`native` 四个目标端跑出的结果逐比特完全一致。这篇手册用 10 分钟带你建立核心心智模型，并跑通第一个完整程序。

---

## 为什么要用 `latticelog`？

传统 Datalog 擅长回答“A 能不能到达 B”这类纯集合问题：只要算出一条新记录，往集合里一塞就行。但一旦你需要在**循环推导的过程里**，给每个主键维护一个“越算越好”的合并值——比如最短路径开销、合并后的权限集合、常量传播结果，或者数值区间——传统 Datalog 就办不到了。

**Lattice Datalog（格 Datalog）** 给表加上了自动合并能力：每个主键只存一个合并值（格值）。每当规则为同一个主键算出新值，引擎就自动把它和旧值合并；等所有键的值都不再变好时，循环就自然停下来。

| 场景需求 | `wehhew/latticelog` | SQL 递归 CTE | 手写 BFS / Dijkstra / 工作队列 |
| :--- | :--- | :--- | :--- |
| **有环图与自动停机** | 原生支持：`rel` 自动去重、`lat` 值只朝一个方向合并，开放区间（`Interval`）还有防死循环截断（加宽） | 遇到环路容易死循环，必须自己记路径或硬限层数 | 每个问题都得单独维护 `visited` 表、优先队列或工作队列 |
| **在循环里边算边聚合** | 原生支持：`Min<Int>`、`Max<Float>`、`SetUnion`、`BoolOr`、`BoolAnd`、`Flat<T>`、`Interval` 及自定义格 | 递归分支里直接禁止 `MIN`/`MAX`/`GROUP BY` | 代码绑死在某一种算法上，多套分析耦合时非常脆弱 |
| **多阶段分步执行** | 自动划分计算阶段（分层），加载规则时就拦截顺序错误（`E003`/`E006`） | 手动套多层 CTE，顺序隐患经常悄悄算出错误结果 | 自己写一串阶段调度逻辑 |
| **追查“为什么算出这个结果”（`explain`）** | 内置平坦 JSON 溯源图（`enable_provenance=true` 开启，关闭时零开销） | 无 | 必须把推导记录手动塞进每一层循环 |
| **数据变化后增量更新** | `add_fact` 只扩散新增变化并跳过无关阶段；`retract` 只重算受影响的阶段 | 整条查询全量重跑 | 自己维护一套容易写漏的缓存失效逻辑 |
| **体积与部署** | 纯 MoonBit 1.0、零外部依赖，`wasm-gc` 压缩后约 182 KB，四端结果完全一致 | 依赖外部数据库服务 | 体积小，但规则写死在代码里，难以运行期热加载 |

**什么时候不该用 `latticelog`**：如果你要做磁盘级大表 OLAP 连接，或者简单的单遍增删改查，直接用关系数据库或普通循环更合适。当你的逻辑**带递归、有环路、分多阶段、需要运行期热更新规则，或者需要解释推导过程**时，`latticelog` 才最顺手。

---

## 核心心智模型：`rel`、`lat` 与“缺键 = 还没算到”

在 `latticelog` 里，每张表只有两种形态——**普通关系表（`rel`）** 和 **自动合并表 / 格表（`lat`）**：

1. **普通关系表（`rel`）** —— 存一组不重复的数据行。同一行再推导一遍什么都不会发生。
   ```datalog
   rel Link(u: Str, v: Str, cost: Int).
   ```
2. **自动合并表 / 格表（`lat`）** —— 按主键只留一个“越算越好”的合并值。必须用分号 `;` 隔开：左边是主键列，右边是**唯一一列**合并值。
   ```datalog
   lat Dist(u: Str, v: Str; best: Min<Int>).
   lat Reach(u: Str; nodes: SetUnion).
   ```
3. **没有 SQL 的 `NULL`：键不存在就是“还没算到”（`VAL_BOTTOM`）** —— 每张 `lat` 表都在底层用 `VAL_BOTTOM`（`Bottom`）表示“这个主键目前还没拿到任何值”。哪怕存进去的是 `false`（`BoolOr`）、`0`（`Min<Int>`）、空集 `set[]`（`SetUnion`）或空区间 `IntervalEmpty`（`Interval`），它们都是实打实存进表里的结果，和“键不存在”完全不同。缺键的行永远不会匹配正向规则条件。
4. **只有真正变好才会继续扩散（`join`）** —— 规则对已有主键 `(k; v_old)` 算出新值 `(k; v_new)` 时，引擎调用合并函数 `v_joined = join(v_old, v_new)`：
   - 如果 `v_joined != v_old`（值真的变小了、集合变大了等），就更新这一行，并把它放进下一轮的增量变化里继续推导。
   - 如果 `v_joined == v_old`（一样或更差——比如 `Min<Int>` 里已经有了 `10`，新算出来个 `20`），直接忽略，不再往下传播。

```mermaid
flowchart LR
  B["键不存在 (还没算到 / VAL_BOTTOM)"] -->|"首次推导: Dist(s, t; 20)"| V1["写入: 20"]
  V1 -->|"更短路径: join(20, 10) = 10"| V2["更新为: 10 (进入下一轮增量)"]
  V2 -->|"更差或绕环路径: join(10, 22) = 10"| V2
```

---

## 安装并跑通第一个完整程序

把 `wehhew/latticelog` 加到你的 MoonBit 项目中：

```bash
moon add wehhew/latticelog
```

在对应包的 `moon.pkg` 中引入：

```moonbit
import {
  "wehhew/latticelog",
}
```

下面这段代码在**带环图**里同时计算两件事：**最短路径开销（`Min<Int>`）** 和 **每个节点能到达的所有节点集合（`SetUnion`）**。同时演示了三种读取方式：读原始行（`query`）、不经 JSON 直接解码为强类型结构体（`query_typed_rows`，配合 `RowView`/`FromRow`），以及用 `explain` 导出 `Dist("s", "t") == 10` 的 JSON 溯源图：

```moonbit
struct PathRow {
  from : String
  to : String
  cost : Int64
}

impl @latticelog.FromRow for PathRow with fn from_row(rv) {
  { from: rv.get_str(0), to: rv.get_str(1), cost: rv.get_int64(2) }
}

fn run_demo() -> Unit raise @latticelog.DatalogError {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(enable_provenance=true),
  )
  eng.load_program(
    (
      #|rel Link(u: Str, v: Str, cost: Int).
      #|lat Dist(u: Str, v: Str; best: Min<Int>).
      #|lat Reach(u: Str; nodes: SetUnion).
      #|Link("s", "a", 5). Link("a", "t", 5). Link("s", "t", 20). Link("t", "s", 2).
      #|Dist(u, v; c) :- Link(u, v, c).
      #|Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
      #|Reach(u; set[v]) :- Link(u, v, _).
      #|Reach(u; union(s, set[w])) :- Reach(u; s), Link(v, w, _), v in s.
    ),
  )
  let stats = eng.run()
  // 1) 按确定性主键顺序返回原始 Value 行
  let reach_rows = eng.query("Reach")
  // 2) 通过 RowView + FromRow 零 JSON 中转读取强类型结构体
  let paths : Array[PathRow] = eng.query_typed_rows("Dist")
  // 3) 导出平坦去重的 JSON 溯源图，解释 Dist("s", "t") 为什么等于 10
  let proof = eng.explain("Dist", [Str("s"), Str("t")])
  ignore((stats.iterations(), reach_rows, paths, proof))
}
```

执行 `eng.run()` 时，内部发生了这些事：

- **`Dist("s", "t")`** 先由直连边 `Link("s", "t", 20)` 算出 `20`，接着经由 `"s" -> "a" -> "t"`（`5 + 5`）更新为 `10`；后面绕环 `"s" -> "a" -> "t" -> "s" -> "t"` 算出 `22 > 10`，被直接吸收，循环自动收敛。
- **`Reach("s")`** 初始拿到 `set["a", "t"]`，因为 `"t" in s` 又顺着 `Link("t", "s", 2)` 把 `"s"` 并进来，最终收敛为 `set["a", "s", "t"]`。
- **`query("Dist")` 和 `query_typed_rows("Dist")`** 返回的行顺序严格按逻辑主键排序，在 4 个目标端上完全一致。
- **`explain("Dist", [Str("s"), Str("t")])`** 只传主键列（不传右边的格值列）：键存在就返回 `Some(json)`，键不存在（`Bottom`）就返回 `None`。

### 增量修改原始数据（`add_fact` 与 `retract`）

规则引擎里的数据分成两类：**原始输入数据（EDB）** 是你手动塞进去的事实，**派生结果（IDB）** 是规则算出来的数据。第一次 `run()` 跑完后，不用重新加载程序，可以直接动态增删原始输入数据：

```moonbit
// 新增一条捷径边：非加宽阶段只扩散新增变化，并跳过未受影响的阶段
ignore(eng.add_fact("Link", [Str("s"), Str("t"), Int(3L)]))
let s2 = eng.run() // Dist("s", "t") 从 10 降到 3；无关阶段直接跳过

// 撤回刚加的捷径行：只重算受影响的阶段及其下游
ignore(eng.retract("Link", [Str("s"), Str("t"), Int(3L)]))
let s3 = eng.run() // Dist("s", "t") 恢复为 10
ignore((s2.strata_evaluated(), s3.total_facts()))
```

- **`add_fact(rel, tuple)`** 插入一条原始事实；只有当它是真正的新行（或让 `lat` 格值变好）时才返回 `true`（对 `lat` 表，格值放在 `tuple` 最后一列）。普通阶段只扩散新产生的增量，未受影响的早期阶段直接跳过。
- **`retract(rel, tuple)`** 精确撤回一条原始输入行；**`retract_key(rel, key)`** 撤回某个主键下的全部原始输入行。下次 `run()` 只会干净地重算受影响的阶段及其下游。

---

## 运行期 DSL 与 CI 静态校验

`latticelog` 刻意选择在运行期解析、检查并规划 DSL，而不是做成编译期宏，这带来两个实际好处：

- **规则随时热加载**：权限引擎、风控策略、多租户分析服务可以直接调用 `Engine::load_program(...)` 加载或追加规则，无需重新编译主程序。
- **精准源码报错**：语法错（`E001`）、变量没来源（`E002`）、否定/聚合循环（`E003`）、类型不匹配（`E004`）、循环内不安全格读（`E006`）都会通过 `err.format_diagnostic()` 给出精确行列号、`^~~~` 下划线和修复建议。

如果你的规则是直接写在 MoonBit 源码里的字符串常量，建议在单测里加 4 行代码调用 `@latticelog.validate_program`，让 `moon test` 在上线前就把拼写、类型和 `E006` 问题拦在 CI 里：

```moonbit
test "validate embedded policy DSL" {
  let plan = @latticelog.validate_program(POLICY_DSL)
  assert_true(plan.strata.length() >= 1)
}
```

> **提示（使用自定义格或自定义函数时）**：`validate_program` 使用的是一个空的默认注册表。如果规则里引用了自定义格（`register_lattice`）或自定义函数（`register_fn`），可以直接调用 `@latticelog.validate_program_with(POLICY_DSL, custom_lattices=[...], custom_fns=[(name, arity, is_monotone), ...])` 完成零闭包纯静态校验（也可以在单测里建一个 `Engine::new()`，注册好自定义扩展后再调用 `eng.load_program(POLICY_DSL)`）。

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md) *（当前位置）*
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [溯源 DAG、JSON 桥接与 FromRow](04-provenance-json-rowview.md)
- **05** · [四大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [包使用指南（`datalog-reference.md`）](datalog-reference.md)
