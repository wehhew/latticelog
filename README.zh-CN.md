# latticelog

[English](README.md) | **简体中文**

> 纯 **MoonBit 1.0** 编写的 **Lattice Datalog（带自动合并值的规则推理引擎）**——零外部依赖、`wasm-gc` / `wasm` / `js` / `native` 四端结果完全一致。写几行声明式规则就能跑带环最短路径、权限/依赖传递分析、区间边界推导与 JSON 审计，编译期提前拦截会算错的循环逻辑（`E006`），还能用 `explain()` 一步步追查任意结果的推导证据链。

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Docs](https://img.shields.io/badge/Docs-GitHub_Pages-2563EB)](https://wehhew.github.io/latticelog/zh/)
[![MoonBit 1.0](https://img.shields.io/badge/Toolchain-MoonBit_1.0_(moonc_v1.0.0--rc1+)-7B61FF)](https://www.moonbitlang.com/)
[![Targets](https://img.shields.io/badge/Targets-wasm--gc_%7C_wasm_%7C_js_%7C_native-0EA5E9)](#本地验证)

完整的中文包使用总览请见 [`docs/zh/datalog-reference.md`](docs/zh/datalog-reference.md)（英文原版见 [`datalog/README.md`](datalog/README.md)），独立复用格组件请见 [`docs/zh/lattice-reference.md`](docs/zh/lattice-reference.md)，在线双语网页版见 [GitHub Pages 文档站](https://wehhew.github.io/latticelog/zh/)。

## 中文专题手册导航（`docs/zh/`）

| 中文手册 | 你将学到什么（说人话版） | English |
| :--- | :--- | :--- |
| [01. 快速上手与 10 分钟心智模型](docs/zh/01-getting-started.md) | 普通表 `rel` vs 自动合并表 `lat`、为什么“没查到键 = 还没算到”、首个有环最短路例子与 CI 静态校验 | [EN](docs/01-getting-started.md) |
| [02. 语法与 10 种格选型手册](docs/zh/02-dsl-and-lattices.md) | 9 种内置合并规则怎么选、自定义格与定律自检、`agg` 分组汇总、`let` 与 `Skip` 跳过规则避坑 | [EN](docs/02-dsl-and-lattices.md) |
| [03. E006 循环安全检查与排错指南](docs/zh/03-e006-and-diagnostics.md) | `E001`–`E019` 全部错误码速查 + 6 个最常见 `^~~~` 报错反例与直接改法 | [EN](docs/03-e006-and-diagnostics.md) |
| [04. 溯源证据图、JSON 导入与 `FromRow`](docs/zh/04-provenance-json-rowview.md) | 看懂 `explain()` 的 5 种证据节点、用 `ShredSpec` 从嵌套 JSON 挑字段、4 表无损拆任意 JSON、精确 `Int64` 与零 JSON 读取 | [EN](docs/04-provenance-json-rowview.md) |
| [05. 四大工业实战范例（Cookbook）](docs/zh/05-cookbook.md) | 直接抄用的 4 个完整案例：企业 RBAC 权限、CycloneDX SBOM 漏洞与协议审计、微服务故障自动切路由、SSA 常量与循环区间 | [EN](docs/05-cookbook.md) |
| [06. 内核架构、Wasm32 预算与故障恢复](docs/zh/06-architecture-and-budgets.md) | 一页看懂底层值编码/分页存储/增量循环/证据回收、6 项内存与防死循环上限怎么调，以及出错解锁重跑步骤 | [EN](docs/06-architecture-and-budgets.md) |
| [中文包总览与速查手册](docs/zh/datalog-reference.md) | DSL 语法表、10 种格、51 个内置函数、四端基准与生态对比 | [EN](datalog/README.md) |
| [独立格包指南（`lattice`）](docs/zh/lattice-reference.md) | 脱离规则引擎单独复用 9 种格、`Interval` 防溢出算术与定律自检 | [EN](datalog/lattice/README.md) |

---

## 0.1.0 里程碑进度

| 阶段 | 核心内容 | 状态 |
| :--- | :--- | :---: |
| **Stage 1 (`datalog/lattice`)** | `Lattice` / `BoundedLattice` / `WideningLattice` 三大 Trait、9 种统一提升格（`MinInt`/`MaxInt`/`MinFloat`/`MaxFloat`/`BoolOr`/`BoolAnd`/`Flat[T]`/`Interval`（`UInt64` 外扩饱和算术与 Cousot 加宽）/`ValSet[T]`）、代数公理检验器、300U QuickCheck、`proof-enabled` `laws.mbtp` 形式化引理试点 | **已完成** |
| **Stage 2（运行时底座）** | 规范唯一 32-bit `ValId`（29-bit 有符号内联整数优先）、全池 Hash-Consing `ValTable`（CSR 扁平 `Set` + 并行 `Interval` + 原子预算守卫）、固定种子 `UInt32` 哈希混合器、四端受检 `Int64`/`Double` 算术、结构化 `DatalogError` 诊断 | **已完成** |
| **Stage 3 + 3.5（DSL 前端与 E006 检查器）** | 零拷贝词法与深度受限语法解析（`rel`/`lat`、`;` 分隔、0-arity/0-key、`not`、无环 `let` DAG、`agg`、`set[...]`）、顺序无关两遍 `ExprType` 类型统一、域索引 `ValTone` 两阶段 E006 单调性分层检查、34 个内置函数 | **已完成** |
| **Stage 3.5+（洁净室预言机套件）** | 零共享 Naive Jacobi `RefOracle`、教科书与 SQLite CTE 真值校准、100U VbC + `queryFuzz` 蜕变测试、8 组签收黄金语义快照 | **已完成** |
| **Stage 4（执行内核）** | 统一列式 SoA `Table`（`PagedU32`/`PagedI32`）、`FlatHashIndex`、半开区间 `EpochWindow` 半朴素不动点、线性 `PlanOp` 执行器、128-bit 精确 `Int` 求和与逻辑主键序 `Float` 求和、增量 `add_fact` & 按层回撤、`RowView`/`FromRow`、6 项 Wasm32 硬预算、100U Oracle 差分与 M1–M14 定向突变验毒 | **已完成** |
| **Stage 5（Why-Provenance 与 JSON 桥接）** | 只追加 `ProofArena`（先预留后读 Mark-and-Compact GC）与迭代平坦 JSON DAG `explain()`、RFC 8259 精确 `Int64` 解析、统一 `$` 哨兵编解码、`load_json[_str]_rows`/`query_json`/`query_typed`（`col_encodings`）、迭代 `ShredSpec`、4 表防坍塌 `load_json[_str]_doc`、100U 双通路等价 + 20 轮零泄漏门禁 + PM1–PM6/JM1–JM6 突变验毒 | **已完成** |
| **Stage 6（T01–T15、B1–B5 与 0.1.0 发布收口）** | 全 10 处运行期 API 统一 `UnknownRelation` 拼写 `hint`、T01–T15 工业杀手场景黑盒套件、B1–B5 四端 Release 基准实测、`mooncakes.io` 打包干跑与文档收口 | **已完成** |

---

## 快速开始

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
ignore(eng.run())
let dists = eng.query("Dist")
let dag = eng.explain("Dist", [Str("s"), Str("t")])
```

> **无过程宏运行期 DSL 工程取舍**：`latticelog` 采用运行期 DSL 编译，天然支持策略热加载与精准 `^~~~` 源码诊断；对静态内嵌规则，推荐在单测中调用 `@latticelog.validate_program(POLICY_DSL)`，在 CI 阶段提前拦截语法、类型（`E004`）、分层（`E003`）与非单调格读（`E006`）错误。

---

## 四端实测性能基准（B1–B5）与 Wasm 体积

实测环境：**Intel Core i5-12500H，Windows 11，`moonc v1.0.0-rc1+3c0520448`，`moon bench --release`**：

| 基准项 | 测试负载 | `wasm-gc` | `js` | `wasm` | `native` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **B1a / B1b** | 35 节点有环加权 SSSP（105 边 / 1,225 对）：半朴素 `Engine` vs 朴素 `RefOracle` | **1.05 ms** vs 80.74 ms（**76.9×**） | **1.69 ms** vs 122.49 ms（**72.5×**） | **2.98 ms** vs 268.67 ms（**90.2×**） | **3.05 ms** vs 263.45 ms（**86.4×**） |
| **B2a** | 80 节点有环图传递闭包（160 边 -> 6,400 元组） | **1.93 ms** | 3.49 ms | 3.40 ms | 3.45 ms |
| **B2b** | 倾斜 Hub Andersen 3 路指针分析（500 对象） | **42.92 ms** | 67.48 ms | 78.92 ms | 85.64 ms |
| **B3a** | 50 变量 `Interval` 循环加宽收敛（`widen_delay=3`） | **134.12 µs** | 335.99 µs | 536.22 µs | 530.50 µs |
| **B3b-1 / 2 / 3** | 50 节点双层 `Min<Int>` SSSP：冷启动 / 单捷径增量 / 上层加事实跳过低层 | 1.04 ms / 837 µs / **34.4 µs** | 1.98 ms / 1.21 ms / **51.0 µs** | 2.31 ms / 1.47 ms / **58.9 µs** | 2.73 ms / 1.85 ms / **29.5 µs** |
| **B4-off / on / explain** | 40 节点 SSSP + `SetUnion`（关闭 / 开启溯源 / 8 跳 `explain()`） | 722 µs / 897 µs / **5.85 µs** | 1.17 ms / 1.77 ms / **14.5 µs** | 1.52 ms / 2.09 ms / **22.7 µs** | 1.67 ms / 2.55 ms / **22.7 µs** |
| **B5-shred** | 200 组件 CycloneDX SBOM `load_json_str_shred` + 漏洞传播 | **349.67 µs** | 724.89 µs | 990.85 µs | 916.32 µs |
| **B5-rowview / typed** | 1,000 行混合 `Int32`/`Int64`：`RowView/FromRow` vs JSON `query_typed` | **77.3 µs** vs 326 µs（**4.2×**） | **134 µs** vs 861 µs（**6.4×**） | **226 µs** vs 1.17 ms（**5.2×**） | **315 µs** vs 1.15 ms（**3.6×**） |

> **增量与加宽等价性说明**：非加宽层在 `add_fact` 后执行真正的半朴素增量收敛，并跳过未受影响低层（`B3b-3` 加速 30×–92×）。由于 Cousot 加宽跨轮不满足结合律，含可加宽格（`Interval` 或带 `widen` 的自定义格）的递归层在上游变更时会自动触发整层及下游传递重算，以保证 `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` 严格等价。

**Release Wasm 产物体积**（完整调用引擎 + `validate_program` + `FromRow` + Why-Provenance + JSON 桥接 + `ShredSpec` + `load_json_doc`，0 `BigInt`/`quickcheck` 泄露）：
- `wasm-gc --release --strip`：**405.8 KB raw / 152.3 KB gzip**
- `wasm --release --strip`：**480.1 KB raw / 202.0 KB gzip**

---

## 与 MoonBit 生态现有 Datalog 包的定位对比

截至 2026 年 12 月 `mooncakes.io` 生态现状，`wehhew/latticelog` 是 MoonBit 生态首个通用 **Lattice Datalog** 引擎（支持 Flix/Ascent 风格格计算、E006 单调性分层、Why-Provenance 溯源图与四端同源编译）：

| 能力维度 | `wehhew/latticelog` | `haol-05/moondatalog` | `icyaaaww/moondelta` |
| :--- | :--- | :--- | :--- |
| **核心模型** | 通用 **Lattice Datalog**（9 种内置统一提升格 + 自定义 `LatticeOps` + Cousot 加宽） | 经典批处理 Datalog（纯集合，无格运算） | 字符串元组正 Datalog |
| **语言与检查能力** | 运行期 DSL + `^~~~` 诊断、E006 单调性分层、分层 `not`、无环 `let`、`agg`（`count`/`count_distinct`/`sum`/`min`/`max`/`collect_set`）、51 个内置函数 | 分层 `not`、基础算术、`count`/`sum`/`min`/`max`/`avg`、含 `moon prove` 辅助引理 | 编程 API 构图（不支持 DSL、`not`、算术、聚合或动态改规则） |
| **增量与回撤策略** | 非加宽层半朴素增量 `add_fact`；`retract` 与可加宽递归层采用受影响分层传递闭包重算 | 全量批处理重算 | 纯正 Datalog 细粒度 **DRed**（Delete-and-Rederive）增量删除 |
| **溯源与数据桥接** | 平坦 JSON Why-Provenance DAG（`explain()` + 压缩回收）、零 JSON `RowView`/`FromRow`、无损 RFC 8259 JSON 桥接（`ShredSpec` + `load_json_doc`） | 无 | 无 |
| **目标端与依赖** | 四端确定性（`wasm-gc` / `wasm` / `js` / `native`），零第三方依赖 | 偏向 `wasm`，依赖 `moonbitlang/x` | `wasm-gc` |

> **边界说明**：在「纯正 Datalog 细粒度单事实删除」这一细分场景中，`icyaaaww/moondelta` 实现了专用的 DRed 算法；`latticelog` v0.1.0 为保证格加宽、分层否定与聚合语义的绝对等价，在 `retract` 与可加宽递归层采用了受影响分层传递闭包重算（带格 DRed 规划在 v0.2.0）。

---

## 本地验证

```bash
# 全三包零警告严格检查 + mooncakes.io 打包清单干跑
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check --deny-warn
moon check --package-path test --deny-warn
moon -C datalog package --list

# 四端全量测试（94 项：白盒 Oracle/VbC/双通路等价 + 黑盒 T01–T15 杀手场景 + 11 项可执行文档测试）
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native

# 四端 Release 性能基准复现（B1–B5）
moon bench --release --target wasm-gc
moon bench --release --target js
moon bench --release --target wasm
moon bench --release --target native

# Python 异构真值与 CI 单测 + 仓库卫生门禁（UTF-8/LF、禁止产物、密钥与本机路径泄露扫描）
python -m unittest tests/test_oracle_sqlite.py tests/test_cursor_grok_runner.py -v
python scripts/check_repo_hygiene.py
```

---

## 开源协议

本项目采用 **Apache License 2.0** 协议（详见 [`LICENSE`](LICENSE)）。
