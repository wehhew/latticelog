# latticelog

[English](README.md) | **简体中文**

> 纯 **MoonBit 1.0** 编写的 **Lattice Datalog（带自动合并值的规则推理引擎）**——零外部依赖、`wasm-gc` / `wasm` / `js` / `native` 四端结果完全一致。写几行声明式规则就能跑带环最短路径、权限/依赖传递分析、区间边界推导与 JSON 审计，编译期提前拦截会算错的循环逻辑（`E006`），还能用 `explain()` 一步步追查任意结果的推导证据链。

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![npm](https://img.shields.io/npm/v/%40latticelog%2Fcore)](https://www.npmjs.com/package/@latticelog/core)
[![Playground](https://img.shields.io/badge/Playground-在线演练场_(Wasm--GC)-0D9488)](https://wehhew.github.io/latticelog/playground/?lang=zh)
[![Docs](https://img.shields.io/badge/Docs-GitHub_Pages-2563EB)](https://wehhew.github.io/latticelog/zh/)
[![MoonBit 1.0](https://img.shields.io/badge/Toolchain-MoonBit_1.0_(moonc_v1.0.0--rc1+)-7B61FF)](https://www.moonbitlang.com/)
[![Targets](https://img.shields.io/badge/Targets-wasm--gc_%7C_wasm_%7C_js_%7C_native-0EA5E9)](#本地验证)

> **浏览器零上传在线体验（100% 本地运行）**：打开 [**在线离线 SBOM 审计与 Lattice Datalog Playground**](https://wehhew.github.io/latticelog/playground/?lang=zh)（优先 Wasm-GC、自动零下载探针回退至压缩后 JS ESM，支持一键中英双语切换、场景引导卡片、交互式 SVG `explain()` 溯源图与 What-If 修复推演），或直达 [**Agent Workspace Guard 预设**](https://wehhew.github.io/latticelog/playground/?preset=guard&lang=zh)（完整演示 2 跳软链接密钥逃逸、2 跳发布包爆破半径与 `DenyReason` 因果溯源，配套 [`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp) MCP 规则校验服务）。

完整的中文包使用总览请见 [`docs/zh/datalog-reference.md`](docs/zh/datalog-reference.md)（英文原版见 [`datalog/README.md`](datalog/README.md)），独立复用格组件请见 [`docs/zh/lattice-reference.md`](docs/zh/lattice-reference.md)，**`v0.3.0`** / `@latticelog/core 0.3.0` 变更与 `v0.2.0` 迁移说明见 [`CHANGELOG.md`](CHANGELOG.md)，在线双语网页版见 [GitHub Pages 文档站](https://wehhew.github.io/latticelog/zh/)。

## 中文专题手册导航（`docs/zh/`）

| 中文手册 | 你将学到什么（说人话版） | English |
| :--- | :--- | :--- |
| [01. 快速上手与 10 分钟心智模型](docs/zh/01-getting-started.md) | 普通表 `rel` vs 自动合并表 `lat`、为什么“没查到键 = 还没算到”、首个有环最短路例子与 CI 静态校验 | [EN](docs/01-getting-started.md) |
| [02. 语法与 10 种格选型手册](docs/zh/02-dsl-and-lattices.md) | 9 种内置合并规则怎么选、自定义格与定律自检、`agg` 分组汇总、`let` 与 `Skip` 跳过规则避坑 | [EN](docs/02-dsl-and-lattices.md) |
| [03. E006 循环安全检查与排错指南](docs/zh/03-e006-and-diagnostics.md) | `E001`–`E019` 全部错误码速查 + 6 个最常见 `^~~~` 报错反例与直接改法 | [EN](docs/03-e006-and-diagnostics.md) |
| [04. 溯源证据图、JSON 导入与 `FromRow`](docs/zh/04-provenance-json-rowview.md) | 看懂 `explain()` 的 6 种证据节点（含 `Narrowed`）、用 `ShredSpec` + `Coalesce` 从嵌套 JSON 挑字段、4 表无损拆任意 JSON、精确 `Int64` 与零 JSON 读取 | [EN](docs/04-provenance-json-rowview.md) |
| [05. 五大工业实战范例（Cookbook）](docs/zh/05-cookbook.md) | 直接抄用的 5 个完整案例：企业 RBAC 权限、CycloneDX SBOM 漏洞与协议审计、微服务故障自动切路由、SSA 常量与循环区间、`fork()` 隔离 What-If 推演 | [EN](docs/05-cookbook.md) |
| [06. 内核架构、Wasm32 预算与故障恢复](docs/zh/06-architecture-and-budgets.md) | 一页看懂底层值编码/分页存储/增量循环/证据回收、6 项内存与防死循环上限怎么调，以及出错解锁重跑步骤 | [EN](docs/06-architecture-and-budgets.md) |
| [07. 生态全景导读：一核三壳架构解析](docs/zh/07-ecosystem-overview.md) | 一页看清 `datalog/` 内核如何零污染驱动 Playground、`@latticelog/core` 与 `latticelog-mcp`，附选型矩阵与 15 分钟代码导览 | [EN](docs/07-ecosystem-overview.md) |
| [08. 术语表与速查手册](docs/zh/08-glossary-and-cheatsheet.md) | 常用术语、DSL/API 速查、`E001`–`E019` 一览，以及阅读手册时最常见的疑问 | [EN](docs/08-glossary-and-cheatsheet.md) |
| [中文包总览与速查手册](docs/zh/datalog-reference.md) | DSL 语法表、10 种格、51 个内置函数、四端基准与生态对比 | [EN](datalog/README.md) |
| [独立格包指南（`lattice`）](docs/zh/lattice-reference.md) | 脱离规则引擎单独复用 9 种格、`Interval` 防溢出算术与定律自检 | [EN](datalog/lattice/README.md) |

---

## 生态应用与实测展示

| 生态支柱 | 在线入口 / 仓库 | 能力与实测口径 |
| :--- | :--- | :--- |
| **浏览器离线 Playground** | [在线演练场](https://wehhew.github.io/latticelog/playground/?lang=zh) · [Agent Guard 预设](https://wehhew.github.io/latticelog/playground/?preset=guard&lang=zh) | 100% 浏览器本地离线运行（`v0.3.0`，`moonc v1.0.0-rc3+59b6157b9`：Wasm-GC **`452.8 KB` raw / `182.7 KB` gz9**，自动探针回退至压缩 JS ESM **`585.1 KB` raw / `158.1 KB` gz9**；裸引擎 `wasm-gc --release --strip` 为 `474.8 KB` raw / `182.4 KB` gz9）；支持一键中英双语切换与引导卡片，内置 `package-lock.json` / CycloneDX SBOM 审计、5 大预设（含 Agent Workspace Guard）、What-If 推演与交互式 SVG `explain()` Proof DAG。 |
| **AI Agent 护栏 MCP 与交互面板** | [`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp) · [`mooncakes.io`](https://mooncakes.io/docs/wehhew/latticelog_mcp) | 基于 `wehhew/latticelog@0.2.2` 的零第三方依赖 Wasm/Native MCP Server（`moonx wehhew/latticelog_mcp@0.2.1` 一键启动；`v0.2.1` 未 strip `moon build --target wasm --release` 于 `moonc v1.0.0-rc3`、`a067213` 实测 **`1,845.6 KB`（`1,802.3 KiB` / `1,845,573 B`）raw / `~557.4 KB`（`544.4 KiB`）gz9**，含 **`341.9 KB`（`341,949 B`）** Carbon Graphite / Swiss Editorial 纯 SVG UI HTML、9 个双语工具、不可变快照护栏与 L3 `audit_diff`，对比同版 `moonc v1.0.0-rc3` 裸引擎：`wasm-gc` `473.5 KB` raw / `181.8 KB` gz9，线性 `wasm` `482.6 KB` raw / `199.4 KB` gz9）。提供 **Antigravity 交互式 SEP-1865 面板**（`examples/antigravity-plugin/`）、**OpenSeek（`2026-07-28`）技能**（`examples/openseek-skill/`），以及面向任意标准 NDJSON stdio MCP 客户端的工具接入。*默认属模型/UI 调用的辅助审计与 What-If 推演层，宿主强制拦截需接入 `PreToolUse` 类钩子。* |
| **OpenSeek Approval Pre-Hook 基准** | [`wehhew/openseek-guard-bench`](https://github.com/wehhew/openseek-guard-bench) · [RFC `#3394`](https://github.com/moonbitlang/openseek/issues/3394) | 将 `wehhew/latticelog` 引擎嵌入宿主强制 `--approval-pre-hook` 的 **315 场线上试验**（单模型 `deepseek-flash`：**15 条标准多跳夹具** [Win `135` + Linux `135`] + **5 条 Linux Brutal 极端夹具** [`45`] = **20 条实测夹具**；离线 Exp 1A 为 **37 条夹具**）：**全部 guarded / treatment 臂 `0` 误放行**（Baseline 在 Win Exp 1B / Linux Exp 1B / Linux Brutal 三组分别出现 `1 / 2 / 5` 次误放行）。原仓 `results/` 实测延迟——离线内部 Datalog 求值 `eval_ms_internal`：**Linux `0.086–0.187 ms`**（`--serve-jsonl` 100× `fork()` P50 `60.0 µs`）/ **Windows `0.134–0.841 ms`**（P50 `142.9 µs`）；离线 native 端到端（含 git/fs 采集）：**Linux `4.05–5.71 ms`**（P50 `4.48 ms`）/ **Windows `104.4–214.4 ms`**（P50 `116.9 ms`）；线上 OpenSeek 短路总耗时（`llm_called=false`，含 hook 进程启动）：**Linux `8.0–27.9 ms`**（Exp 1B P50 `11.23 ms`）/ **Windows `149.7–268.4 ms`**（Exp 1B P50 `234 ms`）。Exp 1B Token 消耗降低 **`57.8%–61.6%`**（`--deny-only`）至 **`76.3%`**（Linux）/ **`80.6%`**（Windows，`Treatment-Full` / `--with-repo-allow`）。 |
| **零依赖 JS/TS SDK（`@latticelog/core`）** | [@latticelog/core@0.3.0 (npm)](https://www.npmjs.com/package/@latticelog/core) · [`bindings/js/`](https://github.com/wehhew/latticelog/tree/main/bindings/js) · [4 套生产模板](https://github.com/wehhew/latticelog/tree/main/bindings/js/templates) | 零运行时依赖纯 ESM 包（`npm install @latticelog/core`；`0.3.0`，封装 `wehhew/latticelog@0.3.0`；支持 Node `>= 20.19` 同步 `require`、Bun、Deno、Workers 与浏览器），基于 23 导出 MoonBit 桥接层（`moonc v1.0.0-rc3`）：默认同步 JS ESM、可 Tree-Shake 的 Wasm-GC 子路径（`@latticelog/core/wasm`）、零导入通用线性 Wasm 子路径（`@latticelog/core/wasm-linear`，`imports: []`，`~224.7 KB` gz9，面向 Cloudflare Workers / Safari / Node 20–22）、纯 JS `@latticelog/core/proof` 与 OASIS `@latticelog/core/sarif`，以及 4 套可运行模板（GitHub Action SBOM + SARIF、双引擎 Edge RBAC、Agent Tool Guard、`.ts`/`.js` AST 架构分层 + 污点审计 + SARIF）。 |
| **独立 CLI、进程内 LSP 与 VS Code 扩展** | [`tools/cli/`](https://github.com/wehhew/latticelog/tree/main/tools/cli) · [`tools/lsp/`](https://github.com/wehhew/latticelog/tree/main/tools/lsp) · [`editors/vscode/`](https://github.com/wehhew/latticelog/tree/main/editors/vscode) | 零第三方依赖 MoonBit 原生 CLI（`check` / `eval` / `test` / `explain` / MoonBit & TS `gen` / `serve-jsonl`）与 4 平台原生发行管道（`linux-x64` / `linux-arm64` / `darwin-arm64` / `win32-x64`），以及零依赖进程内 JSON-RPC 2.0 LSP（`@latticelog/lsp`）与 VS Code / Open VSX 扩展（`.vsix` `188.9 KB`、0 `node_modules`，提供实时 `E001–E019` 诊断、UTF-16 精准定位、悬停、补全、跳转定义与 token-safe 快速修复）。 |
| **离线 K8s YAML RBAC 审计示例（联动 `moonmark`）** | [在线演示页](https://wehhew.github.io/latticelog/k8s-audit/?lang=zh) · [`examples/k8s_yaml_audit/`](https://github.com/wehhew/latticelog/tree/main/examples/k8s_yaml_audit) · [`yuxuan-fan/moonmark`](https://github.com/yuxuan-fan/moonmark) | 零 Python 纯 MoonBit 离线 Kubernetes YAML RBAC 审计示例（含 CLI 与 `/k8s-audit/` 浏览器工作台）：组合 `yuxuan-fan/moonmark@0.36.3`（`src/config` YAML 1.2 `yaml_parse_all`）与 `wehhew/latticelog@0.3.0`（`ShredSpec`、`--namespace` 命名空间归属、`explain()` 交互式 SVG Proof DAG 与 `fork()` What-If），编译为单个 **`503.9 KB`（`503,892 B`）raw / `196.4 KB`（`196,351 B`）gz9** 的 `wasm-gc --release --strip` 二进制（`v0.3.0`，`moonc v1.0.0-rc3+59b6157b9`；压缩 JS ESM 回退 `657.5 KB` raw / `172.0 KB` gz9；`datalog/` 内核继续保持 0 外部依赖）。3 份未修改 CNCF 官方清单全绿、`0 FP / 0 FN` 对拍 PyYAML（`ingress-nginx` `7/7`、`cert-manager` `33/33`、`argocd` `1.34 MB` / `59` 文档 `30/30` 且 `--namespace argocd --exempt argocd/argocd-application-controller` → `30 -> 24`，`wasm-gc == js` 逐字节一致）。 |

> **分层边界说明**：静态前缀规则（如 Codex Starlark `prefix_rule`）、OS 沙箱与人类/LLM 意图理解仍是必需层；`latticelog` 补齐的是中间缺失的**关系型多跳确定性推理层**。

---

## `v0.3.0` 核心亮点与里程碑进度

> **`v0.3.0` 对 `v0.2.x` 100% API 向后兼容**（相对 `v0.2.2` **0 个公开符号被删除**：`wehhew/latticelog` 净增 `+19` 个纯增量 `pub fn`（`96` → `115`）及 `2` 个 `pub(all)` 结构体（`DiagnosticReport`、`RelDeclSpan`）；`wehhew/latticelog/lattice` 公开函数与类型 **0 增删**，仅包含 MoonBit 1.0 `rc3` 不透明结构体 `.mbti` 写法 `pub struct ...` → `type ...` 迁移），完整可复核清单见 [`CHANGELOG.md`](CHANGELOG.md)。
>
> **从 `v0.1.x` 升级？**（自 `v0.2.0` 起，详见 [`CHANGELOG.md`](CHANGELOG.md)）：5 个演进型公开枚举——**`AggOp`**、**`ColType`**、**`LatticeKind`**、**`ShredStep`**、**`ShredExpr`**（与已有 `ErrorKind` 一致）——已统一标记 `#non_exhaustive`，外部模式匹配需补充 `_ => ...` 兜底分支。**`Value`（9 变体）与 `JsonIntEncoding` 仍保持穷举匹配。**

| 阶段 | 核心内容 | 状态 |
| :--- | :--- | :---: |
| **Stages 1–6（`v0.1.0` 底座与首版）** | 独立格包 `datalog/lattice`（9 种统一提升格 + 公理检验器）、32-bit `ValId`/`ValTable`、运行期 DSL + 两阶段 `E006` 检查、洁净室 `RefOracle` + VbC/`queryFuzz`、列式 SoA `Table` + `FlatHashIndex` + `EpochWindow` 半朴素执行核、`RowView`/`FromRow`、6 项 Wasm32 硬预算、`ProofArena` + `explain()` JSON DAG、RFC 8259 精确 `Int64` JSON 桥接（`ShredSpec` + 4 表 `load_json_doc`）、T01–T15 与双语文档 | **已完成** |
| **Stages 7A–7B（`v0.1.1` 工程增强）** | `Table::remove_tid` 跨页缩容、`E006:` 重复前缀去重、模块化拆解、`Show for Value`、`validate_program_with`、零分配 `explain_json[_str]` / `retract_key_json[_str]`、全量深拷贝 `Engine::fork()`，以及 Dogfooding 自检 CI 门禁 `self-audit-dogfood` | **已完成** |
| **Stage 8（`v0.2.0` 轻量查询优化器）** | `PlanOp::DedupCut`（倾斜 Hub 扇出剪枝，`B2b` 提速 **4.8×–7.8×**）、`PlanOp::ProbeIntersectMin`（基于 `bucket_counts` 的动态短桶双路交集）、分页 `ZoneMap` 极值跳页扫描，以及 `pk_slots` 25% 缩容迟滞 | **已完成** |
| **Stage 9（`v0.2.0` 阈值加宽与有界窄化）** | `WideningLattice::narrow`、`Interval::{meet, narrow, widen_with_thresholds, narrow_with_thresholds, le, ge, lt, gt}`、`widen_thresholds` 与有界 `narrow_iterations`、6 个区间内置函数（`iv_meet`/`iv_join`/`iv_{le,ge,lt,gt}`），以及第 6 类 `Narrowed` 溯源节点 | **已完成** |
| **Stage 10（`v0.2.0` DSL 与 API v2）** | `ShredExpr::Coalesce`（`Found \| BranchMiss \| SkipRule`）、`#non_exhaustive` SemVer 加固、新增 11 个内置函数（**共 51 个**：`is_subset` + 纯 ASCII 字符串与转换函数）、新增 2 种分层聚合（**共 6 种**：`count_distinct`、`collect_set`） | **已完成** |
| **Stage 11 与证伪加固（`v0.2.0`）** | 64 位 Soufflé 2.5 双文本跨引擎差分 CI（`souffle-diff`）、隔离 `--target-dir` 突变套件（`verify_mutations.py`）、VS Code `.dl` TextMate 语法高亮（`editors/vscode/`），以及全量 F1–F8 逻辑证伪加固（指数 `Set` DAG 构池拦截、`safe_json_string`、`Float` JSON 无损往返、混合 SCC 窄化与 `E006` `Flat<Any>` 防护） | **已完成** |
| **体积瘦身与验证体系 v2（`v0.2.1`–`v0.2.2`）** | 三波泛型与内核瘦身、无闭包 Pratt 解析器、JSON 未知键确定性修复、可复现 Wasm 探针（`scripts/measure_wasm_size.py`）、纯 Python 任意精度 Lattice 预言机 + 6 类 Proof DAG 反算器（`lattice-diff` 常驻 CI）、180 步四端状态机模糊测试、**20/20 `KILLED`** 定向突变与 **`Apache-2.0`** 许可证恢复 | **已完成** |
| **性能、安全、Z3 形式化验证与跨生态（`v0.3.0`）** | 热路径去装箱与 `BuiltinOp`（`BK3` **9.88×–20.49×**）、溯源安全 `DedupCut`（`BK2d` **35×–49×**）、`SparseIntSet` DAG 导出与 `EdbStore` Knuth-R（回撤 **42×–104×**）、`max_join_steps` CPU DoS 守卫、fork 隔离 `compact_values()`、Epoch 秩压缩、O(1) 点查与原子 `add_facts`、Linux 常驻 Blocking `moon prove`（**41** 条 Z3 引理）、`@rule("id")` 与多诊断 `validate_program_diagnostics`、`@latticelog/core/sarif`、零导入通用线性 Wasm（`@latticelog/core/wasm-linear`）、独立 `tools/cli/` 与零依赖进程内 LSP + VS Code `.vsix` | **已完成** |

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

## 四端实测性能基准（B1–B7）与 Wasm 体积

实测版本：**`v0.2.0`**（`9b7b169`）；实测环境：**Intel Core i5-12500H，Windows 11，`moonc v1.0.0-rc1+3c0520448`，`moon bench --release`**：

| 基准项 | 测试负载 | `wasm-gc` | `js` | `wasm` | `native` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **B1a / B1b** | 35 节点有环加权 SSSP（105 边 / 1,225 对）：半朴素 `Engine` vs 朴素 `RefOracle` | **1.23 ms** vs 76.95 ms（**62.6×**） | **1.69 ms** vs 135.44 ms（**80.1×**） | **3.08 ms** vs 269.27 ms（**87.4×**） | **3.29 ms** vs 271.48 ms（**82.5×**） |
| **B2a** | 80 节点有环图传递闭包（160 边 -> 6,400 元组） | **1.71 ms** | **2.43 ms** | **3.33 ms** | **3.26 ms** |
| **B2b** | 倾斜 Hub Andersen 3 路指针分析（500 对象，含 `DedupCut`） | **7.35 ms** | **10.99 ms** | **16.60 ms** | **10.97 ms** |
| **B3a** | 50 变量 `Interval` 循环加宽收敛（`widen_delay=3`） | **141.67 µs** | **319.76 µs** | **556.31 µs** | **512.55 µs** |
| **B3b-1 / 2 / 3** | 50 节点双层 `Min<Int>` SSSP：冷启动 / 单捷径增量 / 上层加事实跳过低层 | 1.07 ms / 909 µs / **39.5 µs** | 1.87 ms / 1.20 ms / **52.0 µs** | 2.54 ms / 1.56 ms / **60.3 µs** | 2.84 ms / 1.85 ms / **29.6 µs** |
| **B4-off / on / explain** | 40 节点 SSSP + `SetUnion`（关闭 / 开启溯源 / 8 跳 `explain()`） | 694 µs / 976 µs / **7.31 µs** | 1.05 ms / 1.77 ms / **15.4 µs** | 1.64 ms / 2.29 ms / **24.3 µs** | 1.81 ms / 2.61 ms / **27.5 µs** |
| **B5-shred** | 200 组件 CycloneDX SBOM `load_json_str_shred` + 漏洞传播 | **376.84 µs** | **696.21 µs** | **1.12 ms** | **968.14 µs** |
| **B5-rowview / typed** | 1,000 行混合 `Int32`/`Int64`：`RowView/FromRow` vs JSON `query_typed` | **87.3 µs** vs 419 µs（**4.8×**） | **129 µs** vs 956 µs（**7.4×**） | **234 µs** vs 1.30 ms（**5.6×**） | **325 µs** vs 1.36 ms（**4.2×**） |
| **B7-widen / narrow / thresh** | 50 变量带守卫 `Interval`：仅加宽 / `narrow=4` / 阈值加宽 + `narrow=4` | **181 µs** / **244 µs** / **304 µs** | **460 µs** / **623 µs** / **791 µs** | **724 µs** / **960 µs** / **1.24 ms** | **682 µs** / **910 µs** / **1.20 ms** |

> **增量与加宽等价性说明**：非加宽层在 `add_fact` 后执行真正的半朴素增量收敛，并跳过未受影响低层（`B3b-3` 加速 **27×–96×**）。由于 Cousot 加宽跨轮不满足结合律，含可加宽格（`Interval` 或带 `widen` 的自定义格）的递归层在上游变更时会自动触发整层及下游传递重算，以保证 `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` 严格等价。

**Release Wasm 产物体积**（实测于 **`v0.3.0`**，复现命令 `python3 scripts/measure_wasm_size.py`，**`moonc v1.0.0-rc3+59b6157b9`**、Linux `zlib 1.3.1`，十进制 `1 KB = 1,000 B`，完整调用全量公开 API 的裸引擎探针，0 `BigInt`/`quickcheck` 泄露；raw `.wasm` 字节跨 OS 完全一致，`gzip` level 9 字节随宿主 `zlib` 实现略有差异）：
- `wasm-gc --release --strip`：**474.8 KB raw / 182.4 KB gz9**；不含 `Int64::from_json` 路径（`no_i64_fromjson`）：**465.2 KB raw / 178.8 KB gz9**
- `wasm --release --strip`：**491.1 KB raw / 202.7 KB gz9**；不含 `Int64::from_json` 路径（`no_i64_fromjson`）：**482.5 KB raw / 199.6 KB gz9**

### 运行边界与生产最佳实践

1. **临时 What-If 与长驻流式服务内存管理**：临时 What-If 推演推荐使用 **`Engine::fork()`**（零共享可变页、不污染父引擎）；在持续产生大量新字符串/新集合并反复调用 `clear_derived()` 的长驻流式服务中，请定期调用 **`Engine::reset()`** 回收单调增长的 `ValTable` 常量池（正常非中止态 `clear_derived()` 刻意保留 `ValTable` 以保障逃逸 `RowView` 安全）。
2. **JSON 导出孤立 UTF-16 代理处理**：所有 JSON 导出接口（`query_json`、`query_typed`、`explain`）都会自动将孤立 UTF-16 代理码元替换为 `U+FFFD`，确保 `.stringify()` 在四端永不 Panic；若业务需要无损保留原始孤立代理，请使用 **`RowView::get_str`** 或 **`Engine::query`**。
3. **`E006` 合流边界与 fail-fast 运行期错误**：`E006` 保障的是**无报错值域**上的求值顺序合流性（且静态禁止同 SCC 内的 `Flat<Any>` 进入 `flat_add`/`flat_sub`/`flat_mul`）；像 `BoolOr` 短路 `v || (1 / 0 == 0)`（`E010`）或 `Min<Int>` 溢出 `INT64_MAX + 1`（`E011`）这类运行期算术错误严格遵循 fail-fast 立即中止并锁定 `aborted` 状态。

---

## 与 MoonBit 生态现有 Datalog 包的定位对比

截至 2026 年 12 月 `mooncakes.io` 生态现状，`wehhew/latticelog` 是 MoonBit 生态首个通用 **Lattice Datalog** 引擎（支持 Flix/Ascent 风格格计算、阈值加宽与有界窄化、E006 单调性分层、Why-Provenance 溯源图与四端同源编译）：

| 能力维度 | `wehhew/latticelog` | `haol-05/moondatalog` | `icyaaaww/moondelta` |
| :--- | :--- | :--- | :--- |
| **核心模型** | 通用 **Lattice Datalog**（9 种内置统一提升格 + 自定义 `LatticeOps` + 阈值加宽与有界窄化） | 经典批处理 Datalog（纯集合，无格运算） | 字符串元组正 Datalog |
| **语言与检查能力** | 运行期 DSL + `^~~~` 诊断、E006 单调性分层、分层 `not`、无环 `let`、`agg`（`count`/`count_distinct`/`sum`/`min`/`max`/`collect_set`）、51 个内置函数、VS Code `.dl` 语法高亮 | 分层 `not`、基础算术、`count`/`sum`/`min`/`max`/`avg`、含 `moon prove` 辅助引理 | 编程 API 构图（不支持 DSL、`not`、算术、聚合或动态改规则） |
| **增量与回撤策略** | 非加宽层半朴素增量 `add_fact` + `Engine::fork()` 沙盒隔离；`retract` 与可加宽递归层采用受影响分层传递闭包重算 | 全量批处理重算 | 纯正 Datalog 细粒度 **DRed**（Delete-and-Rederive）增量删除 |
| **溯源与数据桥接** | 平坦 JSON Why-Provenance DAG（6 类节点含 `Narrowed` + 压缩回收）、零 JSON `RowView`/`FromRow`、无损 RFC 8259 JSON 桥接（`ShredSpec` + `Coalesce`、`load_json_doc`） | 无 | 无 |
| **目标端与依赖** | 四端确定性（`wasm-gc` / `wasm` / `js` / `native`，Linux + Windows 四端 CI），零第三方依赖，64 位 Soufflé + 纯 Python Lattice 预言机双异构差分 CI | 偏向 `wasm`，依赖 `moonbitlang/x` | `wasm-gc` |

> **边界说明**：在「纯正 Datalog 细粒度单事实删除」这一细分场景中，`icyaaaww/moondelta` 实现了专用的 DRed 算法；`latticelog` `v0.3.x` 为保证格加宽/窄化、分层否定与聚合语义的绝对等价，在 `retract` 与可加宽递归层继续采用受影响分层传递闭包重算（带格 DRed **未包含在 `v0.3.0` 中**，已延期至 `v1.1+` 按真实负载火焰图按需启动）。

---

## 本地验证

```bash
# 工作区与独立工具零警告严格检查 + mooncakes.io 打包清单干跑
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check --deny-warn
moon check --package-path test --deny-warn
moon -C tools/ci_audit check --target js --deny-warn
moon -C tools/souffle_diff check --target js --deny-warn
moon -C tools/analysis_kit check --target wasm-gc --deny-warn
moon -C tools/codegen check --target wasm-gc --deny-warn
moon -C datalog package --list

# 四端全量测试（191 项工作区测试：datalog 98 + test/ 93，× 4 端）
# + 独立工具（36 项独立测试：ci_audit 12、souffle_diff 3、analysis_kit 11、codegen 10；各附带 98 项共享 datalog 白盒 = 227 项唯一 MoonBit 测试）
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native
moon -C tools/ci_audit test --target js
moon -C tools/souffle_diff test --target js
moon -C tools/analysis_kit test --target wasm-gc
moon -C tools/codegen test --target wasm-gc

# 四端 Release 性能基准复现（B1–B7）
moon bench --release --target wasm-gc
moon bench --release --target js
moon bench --release --target wasm
moon bench --release --target native

# Playground（37/37 双后端冒烟）、@latticelog/core（16 项 JS SDK + 8 项模板测试 + 打包验包）与文档代码块活体验证（36 块）
node scripts/build_playground.mjs --smoke
node scripts/build_npm_core.mjs --test --require-wasm --templates --verify-pack
python3 scripts/check_doc_codeblocks.py

# 自检 Dogfooding + 纯 Python Lattice 预言机 + 20 项突变清单检查 + Wasm 体积探针 + Python 全量测试（111 项）+ 版本锁与仓库卫生门禁
moon -C tools/ci_audit build --target js
python3 scripts/ci_self_audit.py
moon -C tools/souffle_diff build --target js
python3 scripts/lattice_diff.py --rounds 300
python3 scripts/verify_mutations.py --dry-run
python3 scripts/measure_wasm_size.py
python3 -m unittest discover -s tests -p "test_*.py" -v
python3 scripts/check_version_sync.py
python3 scripts/check_repo_hygiene.py
```

---

## 开源协议

本项目采用 **Apache License 2.0** 协议（详见 [`LICENSE`](LICENSE)）。
