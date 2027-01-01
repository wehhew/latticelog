# 术语表与速查手册

这一页集中收录 `latticelog` 常用术语、一份精简的 DSL/API 速查，以及阅读 01–07 手册时最常碰到的问题。它不替代那些专题手册：每一节都会指向负责完整讲解的页面。

---

## 1. 术语表

| 术语 | 在 `latticelog` 里的含义 | 详见 |
| :--- | :--- | :--- |
| **`rel`** | 普通关系表：保存互异行。再次写入已经存在的行不会产生变化。 | [01](01-getting-started.md) |
| **`lat`** | 自动合并的格表：每个键只保留一个合并后的值。键列和唯一的值列之间必须写 `;`。 | [01](01-getting-started.md)、[02](02-dsl-and-lattices.md) |
| **缺键 / `VAL_BOTTOM`** | 这个键还没有任何行。正向匹配看不到缺键。它和已经存进去的 `false`、`0`、`set[]`、`IntervalEmpty` 不是一回事。 | [01](01-getting-started.md) |
| **`join`** | 格合并。只有 `join(old, new)` 相对 `old` 真正变好时，`lat` 行才会更新。 | [01](01-getting-started.md) |
| **计算阶段 / SCC** | 互相递归的表组成一个循环组（强连通分量），并作为同一阶段一起计算。 | [03](03-e006-and-diagnostics.md) |
| **`E006`** | 静态拒绝：在同一循环里读取仍在变化的 `lat` 值，且读法不是单调安全的。 | [03](03-e006-and-diagnostics.md) |
| **`Skip`** | 安静地丢掉当前规则匹配（Kleene 三值逻辑）。`iv_lo`/`iv_hi` 碰到无界或空区间、`flat_unwrap(Top)`、`parse_int` 失败、空分组的 `agg min`/`agg max` 都会产生 `Skip`。 | [02](02-dsl-and-lattices.md) |
| **`Top`** | `Flat<T>`（以及 `Any`）的冲突标记。只允许出现在这些列类型里。 | [02](02-dsl-and-lattices.md) |
| **`IntervalEmpty`** | 已经存进去的空区间。它是真实事实，不是缺键。 | [02](02-dsl-and-lattices.md) |
| **加宽 / 收窄** | 循环截断（`widen_delay`，默认 `3`）加上可选的向下收紧（`narrow_iterations`，默认 `0`），保证开放的 `Interval`（或自定义可加宽格）循环能够结束。 | [02](02-dsl-and-lattices.md)、[06](06-architecture-and-budgets.md) |
| **EDB / IDB** | 你直接插入的输入事实，以及规则推导出来的行。`add_fact` / `retract` 操作的是输入事实。 | [01](01-getting-started.md) |
| **`explain()`** | 因果溯源 JSON 证据图。需要 `EngineConfig::new(enable_provenance=true)`。只传入键列。 | [04](04-provenance-json-rowview.md) |
| **`RowView` / `FromRow`** | 按列下标把查询行直接读进类型化结构体，中间不经过 JSON。 | [04](04-provenance-json-rowview.md) |
| **`ShredSpec`** | 从嵌套 JSON 里按声明抽取指定字段。 | [04](04-provenance-json-rowview.md) |
| **`aborted` / `E018`** | `run()` 运行期出错后的安全锁。在调用 `clear_derived()` 或 `reset()` 之前，查询会一直被拦住。 | [06](06-architecture-and-budgets.md) |
| **`fork()`** | 引擎的隔离深拷贝，用于 What-If 试算。 | [06](06-architecture-and-budgets.md) |
| **四端** | `wasm-gc`、`wasm`、`js`、`native`。用户可见结果在这四个目标上逐位一致。 | [01](01-getting-started.md)、[06](06-architecture-and-budgets.md) |

---

## 2. DSL 速查

注释使用 `//` 和 `/* ... */`。每条语句以 `.` 结束。列类型必须精确写成 `Int`、`Float`、`Bool`、`Str`、`Set`、`Interval` 或 `Any`。

```datalog
rel Link(u: Str, v: Str, cost: Int).
lat Dist(u: Str, v: Str; best: Min<Int>).
lat Reach(u: Str; nodes: SetUnion).

Link("s", "a", 5).
Link("a", "t", 5).
Link("s", "t", 20).
Link("t", "s", 2).

Dist(u, v; c) :- Link(u, v, c).
Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
Reach(u; set[v]) :- Link(u, v, _).
Reach(u; union(s, set[w])) :- Reach(u; s), Link(v, w, _), v in s.
```

在这段程序上，`Dist("s", "t")` 收敛为 `10`，`Reach("s")` 收敛为 `set["a", "s", "t"]`（见 [手册 01](01-getting-started.md)）。

常用语法提醒：

| 写法 | 规则 |
| :--- | :--- |
| `not Atom(...)` | 分层否定。被引用的表必须在更早的阶段算完（若仍留在同一循环里则报 `E003`）。 |
| `!fn(...)` | 对函数调用做布尔否定。写成 `not fn(...)` 会报 `E005`。 |
| `let y = expr` | 无环绑定。未绑定或成环的 `let` 报 `E002`。 |
| `agg count()` / `sum` / `min` / `max` / `count_distinct` / `collect_set` | 对已经算完的表做聚合。空分组的 `min`/`max` 得到 `Skip`。 |
| `x in s` | 成员过滤。`x` 必须已经绑定（否则报 `E002`）。 |

引擎内置 **51** 个函数（`iv`、`union`、`flat_unwrap`、`str_contains`、`parse_int` 等）。完整列表见 [`datalog-reference.md`](datalog-reference.md)。

---

## 3. 格选型速查

9 种内置合并规则，外加通过 `Engine::register_lattice` 注册的自定义格：

| 格 | 值类型 | 合并规则 | 典型用途 |
| :--- | :--- | :--- | :--- |
| `Min<Int>` / `Min<Float>` | `Int` / `Float` | 更小者胜出 | 最短路、最小代价 |
| `Max<Int>` / `Max<Float>` | `Int` / `Float` | 更大者胜出 | 最长路、最高优先级 |
| `BoolOr` | `Bool` | `false` 可以变成 `true` | 可达性 / 告警标记 |
| `BoolAnd` | `Bool` | `true` 可以变成 `false` | “每条路径都通过”检查 |
| `SetUnion` | `Set` | 集合只增不减 | 可达节点、合并角色 |
| `Flat<T>` | `T` + `Top` | 冲突变成 `Top` | 常量传播 |
| `Interval` | `Interval` | 包围区间只扩不缩 | 循环边界、区间分析 |
| 自定义名称 | 用户 `Value` | 你提供的 `LatticeOps` | 领域专用标签 |

循环**内部**哪些运算安全，取决于该格的变化方向。相等判断、反方向阈值、`flat_unwrap`、`iv_lo`/`iv_hi` 以及把格值投影成键，都应放到**更后**的阶段。完整安全运算表见 [手册 02](02-dsl-and-lattices.md)。

公开 ABI 里的 `LatticeKind` 为 `MinInt`、`MaxInt`、`MinFloat`、`MaxFloat`、`BoolOr`、`BoolAnd`、`SetUnion`、`Flat(ColType)`、`Interval` 或 `Custom(String)`。

---

## 4. 公开 API 速查

冻结签名见 `datalog/pkg.generated.mbti` 与 `datalog/lattice/pkg.generated.mbti`（中文包总览见 [`datalog-reference.md`](datalog-reference.md)）。当前包版本字符串：`@latticelog.version()` 返回 `"0.3.0"`。

| 任务 | 调用 |
| :--- | :--- |
| 只做静态检查、不运行 | `validate_program(dsl)` 或 `validate_program_with(dsl, custom_lattices=..., custom_fns=...)` |
| 创建引擎 | `Engine::new(config=EngineConfig::new(...))` |
| 加载规则 / 事实 | `eng.load_program(dsl)` |
| 运行到不动点 | `eng.run()` → `RunStats` |
| 读行 | `eng.query(rel)`、`eng.query_json(rel)`、`eng.query_rows(rel, fn)`、`eng.query_typed(rel)`、`eng.query_typed_rows(rel)` |
| 解释某个键 | `eng.explain(rel, key_values)`（需要打开 provenance） |
| 增量修改 | `eng.add_fact(rel, tuple)`、`eng.retract(rel, tuple)`、`eng.retract_key(rel, key)` |
| JSON 导入 | `load_json_rows`、`load_json_shred`、`load_json_doc`（以及对应的 `_str_` 版本） |
| 从 `E018` 恢复 | 如有需要先 `eng.retract(...)`，再 `eng.clear_derived()`，再 `eng.run()` |
| 清空模式但保留配置 | `eng.reset()` |
| 隔离副本 | `eng.fork()` |

`Value` 共 9 个变体：`Int(Int64)`、`Float(Double)`、`Bool(Bool)`、`Str(String)`、`Set(Array[Value])`、`IntervalEmpty`、`Interval(lo~, hi~)`、`Top`、`Custom(tag~, payload~)`。

`JsonIntEncoding` 为 `AsString` 或 `AsNumber`。`AsNumber` 导出超出 `±(2^53 - 1)` 会报 `E014`。

默认 `EngineConfig` 预算（面向 Wasm32 的安全默认值）：

| 字段 | 默认值 |
| :--- | ---: |
| `max_iterations` | `10_000` |
| `max_facts` | `1_000_000` |
| `max_arena_cells` | `4_000_000` |
| `max_index_entries` | `4_000_000` |
| `max_string_bytes` | `32_000_000` |
| `max_proof_nodes` | `1_000_000` |
| `widen_delay` | `3` |
| `narrow_iterations` | `0` |
| `widen_thresholds` | `[]` |
| `enable_provenance` | `false` |

负数预算参数会被钳到 `0`。调参与恢复步骤见 [手册 06](06-architecture-and-budgets.md)。

---

## 5. 错误码速览

每个 `DatalogError` 都有 `err.code()`、`err.kind()`、可选的 `err.span()`，以及 `err.format_diagnostic()`。完整修法和 `^~~~` 示例见 [手册 03](03-e006-and-diagnostics.md)。

| 代码 | `ErrorKind` | 常见原因 |
| :--- | :--- | :--- |
| `E001` | `Syntax` | 语法 / 词法错误 |
| `E002` | `UnboundVariable` | 范围受限失败，或 `let`/`agg` 成环 |
| `E003` | `StratificationCycle` | 循环穿过 `not` 或 `agg` |
| `E004` | `TypeMismatch` | 列、运算符或函数类型错误 |
| `E005` | `UnknownRelation` | 未声明的表，或写成了 `not fn(...)` |
| `E006` | `NonMonotoneLatticeRead` | 同一循环内不安全地读取 `lat` |
| `E007` | `UnknownLattice` | 自定义格尚未注册 |
| `E008` | `UnknownFunction` | 函数尚未注册 |
| `E009` | `DuplicateDeclaration` | 表/列/注册重复，或与函数名冲突 |
| `E010` | `DivisionByZero` | `/` 或 `%` 的除数为零 |
| `E011` | `IntegerOverflow` | 受检 64 位溢出 |
| `E012` | `FloatNonFinite` | `NaN` 或 `±Infinity` |
| `E013` | `InvalidJson` | JSON 损坏或形状不对 |
| `E014` | `JsonPrecisionError` | 整数精度 / `AsNumber` 范围 |
| `E015` | `DecodeError` | `RowView` / `FromJson` 解码失败 |
| `E016` | `InvalidLatticeResult` | 自定义 `widen`/`narrow` 违反定律 |
| `E017` | `ResourceLimitExceeded` | 6 项硬预算之一被触发 |
| `E018` | `EngineAborted` | `run()` 失败后引擎仍处于锁定状态时继续调用 |
| `E019` | `ProvenanceDisabled` | 未设置 `enable_provenance=true` 就调用 `explain()` |

当 `eng.is_aborted()` 为 `true` 时，`run()`、`query*()`、`explain*()`、`fork()`、各类加载接口和注册接口会报 `E018`。`retract` / `retract_key`、`clear_derived()`、`reset()`、`stats()` 与 `explain_plan()` 仍然可用。

---

## 6. 常见疑问

**为什么缺键和 `false`、`0` 不是一回事？**  
`lat` 缺键表示“还没算到”。已经存进去的 `false`（`BoolOr`）、`0`（`Min<Int>`）、`set[]` 和 `IntervalEmpty` 都是真实的行。见 [手册 01](01-getting-started.md)。

**为什么 `explain()` 报 `E019`？**  
溯源默认关闭。创建引擎时使用 `EngineConfig::new(enable_provenance=true)`。只传入键列，不要带上格值列。见 [手册 04](04-provenance-json-rowview.md)。

**为什么随后的 `query()` 报 `E018`？**  
`run()` 的运行期错误让引擎进入 aborted 锁定，避免读到算到一半的结果。如有需要先撤回坏输入，再调用 `clear_derived()`，然后重新 `run()`。见 [手册 06](06-architecture-and-budgets.md)。

**该调用 `validate_program` 还是 `load_program`？**  
`validate_program` 在空注册表上解析并检查一段 DSL，返回 `PlanSummary`，但不会执行规则，适合放进 `moon test`。`load_program` 把程序装进一台活的 `Engine`。自定义格/函数需要 `validate_program_with`，或在加载前先注册到引擎上。见 [手册 01](01-getting-started.md)。

**该用哪个读取接口？**  
`query` 返回 `Array[Array[Value]]`。`query_json` / `query_typed` 经过 JSON。`query_rows` / `query_typed_rows` 使用 `RowView`/`FromRow`，不经过 JSON。见 [手册 04](04-provenance-json-rowview.md)。

**该嵌入哪一层表面？**  
MoonBit 应用直接使用 `datalog/`。浏览器可用 [Playground](https://wehhew.github.io/latticelog/playground/?lang=zh)。JS/TS 应用使用 [`@latticelog/core`](https://www.npmjs.com/package/@latticelog/core)。Agent 宿主可用 [`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp)。选型矩阵见 [手册 07](07-ecosystem-overview.md)。

**怎样零安装试一段程序？**  
打开 [在线 Playground](https://wehhew.github.io/latticelog/playground/?lang=zh)。它在浏览器本地运行，不会上传你的规则或数据。

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [溯源 DAG、JSON 桥接与 FromRow](04-provenance-json-rowview.md)
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md) *（当前位置）*
- 返回 [包使用指南（`datalog-reference.md`）](datalog-reference.md)
