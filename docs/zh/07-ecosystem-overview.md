# 生态全景导读：一核三壳架构解析

这篇导读用大白话拆开 `latticelog` 的整套生态——看清纯 MoonBit 1.0 内核（`datalog/`）如何以**零第三方依赖**驱动浏览器离线 Playground、零依赖 `@latticelog/core` npm SDK、独立仓 `wehhew/latticelog-mcp` Agent 护栏服务，以及仓内 `tools/*` 工具链。

---

## 1. “一核三壳”系统全景图

```mermaid
flowchart TB
  K["datalog/ (wehhew/latticelog@0.3.0) — 零依赖 MoonBit 1.0 核心内核 (wasm-gc | wasm | js | native)"]

  S1["壳 1：playground/ — 浏览器离线 SBOM 审计与演练场 (Wasm-GC + JS ESM 回退 + SVG 溯源图)"]
  S2["壳 2：bindings/js/ (@latticelog/core) — 23 导出薄句柄桥接 + 同步 JS ESM + /wasm、/wasm-linear、/proof、/sarif + 4 套模板"]
  S3["壳 3：wehhew/latticelog-mcp（独立仓）— Stdio MCP 服务 + SEP-1865 面板 + 快照护栏 & audit_diff"]
  T["仓内工具 tools/* 与 editors/vscode — cli | lsp | ci_audit | souffle_diff | analysis_kit | codegen"]

  K --> S1
  K --> S2
  K --> S3
  K --> T
```

- **唯一语义真源**：所有外壳编译自同一份 MoonBit 源码（`datalog/` 与 `datalog/lattice/`）。固定种子哈希、字典序/语义序规范输出、防溢出算术以及静态 `E006` 单调性分层，确保四端计算结果与 Proof DAG 逐字节一致。
- **内核零污染**：`playground/`、`bindings/js/bridge/` 以及 `tools/*` 下的每个工具都维护各自的独立 `moon.work` 与 `moon.mod`，游离于根 `moon.work` 之外，绝不把前端/打包/CI 依赖带入 `datalog/moon.mod` 或 `moon -C datalog package --list`。

---

## 2. 四种接入形态选型决策矩阵

| 接入形态 | 适用场景 | 运行时 | 实测体积与依赖 | 信任与运行边界 |
| :--- | :--- | :--- | :--- | :--- |
| **MoonBit 核心库（`datalog/`）** | 直接嵌入 MoonBit 应用、编译器，或宿主强制执行的 `PreToolUse` 钩子 | `wasm-gc` / `wasm` / `js` / `native` | 裸引擎 `wasm-gc --release --strip`（`v0.3.0`，`moonc v1.0.0-rc3+59b6157b9`）：`474.8 KB` raw / `182.4 KB` gz9（`probe_with_typed`）；**0 外部依赖** | 确定性决策核心（PDP）；宿主负责 I/O、OS 沙箱与执行拦截 |
| **浏览器离线 Playground**（[在线打开](https://wehhew.github.io/latticelog/playground/?lang=zh)） | 零安装上手、`package-lock.json` / CycloneDX SBOM 离线审计、SVG `explain()` 交互排查 | 任意现代浏览器（100% 本地运行，零上传） | Wasm-GC `452.8 KB` raw / `182.7 KB` gz9（`v0.3.0`），零下载探针自动回退至压缩 JS ESM `585.1 KB` raw / `158.1 KB` gz9；**0 外部 CDN** | 仅用于交互审计与反事实 What-If 推演 |
| **JS/TS SDK（`@latticelog/core`）**（[@latticelog/core@0.3.0](https://www.npmjs.com/package/@latticelog/core) · [`bindings/js/`](https://github.com/wehhew/latticelog/tree/main/bindings/js)） | GitHub Actions SBOM 门禁、Edge/Workers RBAC 中间件、JS/TS Agent 护栏、`.ts`/`.js` AST 静态分析（`npm install @latticelog/core`） | Node `>= 20.19`（ESM 与同步 `require`）、Bun、Deno、Workers、浏览器 | 同步 JS ESM `601,906 B` raw / `154.9 KiB` gz9；可 Tree-Shake `/wasm` `472,979 B` raw / `184.4 KiB` gz9（esbuild/Vite/Webpack 5 实测泄漏 `0 B` JS 引擎）；**0 运行时依赖** | JS 层 L1b 决策层（护栏模板如实标注 `toctou_protected: false`）；强执行隔离需配合 OS/容器沙箱 |
| **MCP 护栏服务**（[`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp) · [`wehhew/latticelog_mcp@0.2.1`](https://mooncakes.io/docs/wehhew/latticelog_mcp)） | AI 编程代理接入（Claude Desktop、Cursor、OpenSeek `2026-07-28`、Antigravity SEP-1865 面板） | Native 原生二进制或 `moonx wehhew/latticelog_mcp@0.2.1` 运行 Wasm（NDJSON stdio） | `v0.2.1` 未 strip `wasm --release`（`moonc v1.0.0-rc3`、`a067213`）：`1,845.6 KB` raw / `~557.4 KB` gz9（含 `341.9 KB` 纯 SVG UI HTML）；**0 第三方 MoonBit 依赖**（仅 `wehhew/latticelog@0.2.2` + `moonbitlang/core`） | 默认属辅助审计与 What-If 层（L1a/L1b 快照预检 + L3 `audit_diff` 事后复核）；强制拦截需宿主 PEP 钩子 |

---

## 3. 各外壳内部数据流去黑盒解剖

### 为什么 `datalog/` 绝不会被外壳污染

仓库用 `latticelog` 自身在 CI 里审计自己（`tools/ci_audit/audit.mbt` + `scripts/ci_self_audit.py`）：

- `ForbiddenProdDep` 拦截 `datalog/` 生产代码引入任何非 core 依赖（以及 `bigint`/`bench`/`quickcheck`）。
- `LatticePurityViolation` 确保 `datalog/lattice/` 绝不反向依赖主引擎。
- `PublishManifestViolation` 扫描 `moon -C datalog package --list`，拦截构建产物或仓内其他目录泄漏进 `mooncakes.io` 发布包。
- `UnexpectedLayerViolation` 与 `UnexpectedFileCycle` 在 `datalog/*.mbt` 之间强制维护 0–11 层单向依赖有向无环图。

### `@latticelog/core`（`bindings/js/`）内部机制

1. **23 导出薄句柄桥接（`bindings/js/bridge/`）**：用从 `1` 开始单调递增的 `Int32` 句柄表管理活跃 `@latticelog.Engine`（避免 Wasm 中 `ToInt32(undefined) == 0` 误命中，句柄触顶时返回 `E017`），并提供 `validateProgramDiagnostics` 一次性返回多诊断、可选 `plan` 与 `decl_spans`。
2. **严格数值与 JSON 无损往返**：`addFacts` 先按表结构整批校验并归一化，再单次原子调用 `load_json_rows`。整数列遇到不安全浮点（`9007199254740992.0`）或浮点列遇到超界 `BigInt` 会直接报 `E014`；`Int` 列传入 `float(42)` 报 `E004`；查询结果通过按列 `colEncodings` 无损还原 `BigInt` / `Float` / `Set` / `Interval`，孤立 UTF-16 代理统一替换为 `U+FFFD`。
3. **可 Tree-Shake 的拆分打包**：`scripts/build_npm_core.mjs` 使用单遍 `esbuild --splitting` 产出 `index`、`proof`、`sarif`、`wasm-node`、`wasm-browser`、`wasm-linear-node`、`wasm-linear-browser` 七入口，并设 `"sideEffects": ["./dist/index.js"]`。业务方仅写 `import { Engine } from "@latticelog/core"` 时，esbuild / Vite / Webpack 5 均能保留默认桥接注册；而引入 `@latticelog/core/wasm`、`@latticelog/core/wasm-linear`、`@latticelog/core/proof` 或 `@latticelog/core/sarif` 的打包产物含 **0 字节** `bridge-js.js`。加载 Wasm-GC `.wasm` 前，`assertWasmRuntimeSupported()` 先运行 50 字节零网络探针，在 Node 22 或 Safari 等不支持环境上直接以 `E_WASM_UNSUPPORTED` 拒绝，绝不白下载 `.wasm`。
4. **通用零导入线性 Wasm（`bindings/wasm-universal/` 与 `@latticelog/core/wasm-linear`）**：以 `--target wasm --release --strip` 编译出 **`imports: []`**（零宿主导入）的标准 WebAssembly 1.0 二进制，通过 Perceus RC 安全的固定缓冲槽（`Pinned FixedArray[Byte] / Bytes`）导出 `memory`、`ll_abi_version`、`ll_alloc`、`ll_free`、`ll_exec` 及长度前缀 UTF-8 二进制帧（`<= 235 KB` gz9、1,000 轮循环 `0 B` 内存增长、与 JS ESM / Wasm-GC 23 个操作 100% 逐字节等价），并附带 [`wit/latticelog.wit`](https://github.com/wehhew/latticelog/blob/main/wit/latticelog.wit) 草案，一步打通 Node 20/22/24、Cloudflare Workers（`workerd`）、Safari、Bun、Deno 及非 JS Wasm 宿主。
5. **OASIS SARIF 2.1.0 代码扫描集成（`@latticelog/core/sarif` 与 `ci_self_audit.py --sarif`）**：将 `explain()` Proof DAG 映射为有界多位置 `codeFlows`（严格遵守 OASIS SARIF 2.1.0 §3.38.8 标准 `threadFlowLocation.kinds` 词表、逐跳文件/行号解析器、确定性 SHA-256 `partialFingerprints`，原始 `proofDag` 默认 `includeRawProofDag: false` 按需开启）。已接入 `templates/01-github-action-sbom/cli.mjs`、`templates/04-ts-code-audit/cli.mjs` 以及带 `FnDef`/`FnCall`/`DocLink` 行号映射的 `scripts/ci_self_audit.py --sarif`，并在 CI 中以官方 OASIS `sarif-schema-2.1.0.json` 校验。
6. **独立 `latticelog` CLI 与双语强类型代码生成（`tools/cli/` 与 `tools/codegen/`）**：零第三方依赖原生 CLI（提供 `check`、`eval --format json|table|sarif`、声明式 `test`、`explain --format json|mermaid|tree`、`gen --lang moonbit|ts --check` 以及支持 `fork()` 隔离的常驻 `serve-jsonl` stdio JSON-RPC 守护进程），通过 4 平台原生二进制（`linux-x64`、`linux-arm64`、`darwin-arm64`、`win32-x64`，避免带宿主异步导入的 WASI 产物）以及 `moonx` / 可选 `@latticelog/cli` 分发。`tools/codegen` 为 MoonBit 生成 `#derive(Eq, @debug.Debug)`、`retract_key_*` 与 `explain_*`，为 TypeScript 生成严格 ES2022 `ValSet`/`IntervalValue` 包装（全部 17 套 DSL 均在 CI 中实时通过 `moon check --deny-warn` 与 `tsc --noEmit --strict`）。
7. **零依赖进程内 LSP 与 VS Code / Open VSX 扩展（`tools/lsp/` 与 `editors/vscode/`）**：直接由 `@latticelog/core` 的 `validateProgramDiagnostics()` 驱动，提供实时 `E001–E019` 诊断与精确 UTF-16 `Span.offset` 坐标转换（多字节 Emoji 0 偏移）、悬停 Schema/内置函数提示（编辑语法报错期间保留最后有效 `PlanSummary`）、51 个内置函数与格类型补全、注释/字符串感知跳转定义、严格按区间过滤的词法级快速修复（`quickfix`）以及规范的 JSON-RPC `-32601 MethodNotFound` 响应；由 `scripts/build_vscode_vsix.mjs --test` 零外部运行时依赖打包为确定性 `.vsix`。

### `04-ts-code-audit`（直接分析 `.ts`/`.js` AST）

- **Tier A（`tier_a_arch.mjs`）** 直接用 `ts.createSourceFile()` 遍历 AST（绝不用只做词法预扫描的 `ts.preProcessFile()`），通过 `ts.readConfigFile` + `ts.parseJsonConfigFileContent` 解析带注释/尾逗号的 JSONC `tsconfig.json` `paths`，自动处理 `.js` → `.ts` 与 `index.ts`，并精准过滤 `import type`、全类型具名导入与 `export type`，再把运行时 `Imports` 交给引擎做分层违规与循环依赖检测。
- **Tier B（`tier_b_taint.mjs`）** 是一套独立 DSL，与 `tools/analysis_kit` 一致采用按标签隔离的 2 元 `Sanitized(var, label)`，避免 `escapeHtml`（清洗 `xss`）误放行 `sqli` 漏洞；同时按语句做句法 SSA 编号（`<file>::<fn>#<var>#<ver>`），防止“先入槽再清洗”的洗白绕过（`let q = req.body.q; db.exec(q); q = escapeSql(q)` 仍精准命中 `q#0`）。*能力边界*：这是单遍 AST 句法 SSA，不构建控制流图 phi 节点、可变堆别名图或动态派发解析。

### `wehhew/latticelog-mcp` 的 PDP 与 Host PEP 分层

`latticelog` 承担的是**策略决策点（PDP）**：输入工作区清单、软链接、git 状态或变更 diff，输出确定性的多跳裁决、最小因果 Proof DAG 与父会话零污染的 `fork()` 反事实推演。真正的拦截执行属于**策略执行点（PEP）**——即 OS 沙箱、容器或宿主 `PreToolUse` 钩子（见 [`wehhew/openseek-guard-bench`](https://github.com/wehhew/openseek-guard-bench) 基准验证），并辅以落盘后的 L3 `audit_diff` 复核。

---

## 4. 一段跨形态共享的可运行 Datalog 示例

同一份策略规则可以直接原样运行在 MoonBit（`Engine::load_program`）、浏览器 Playground、`@latticelog/core`（JS ESM / Wasm-GC）以及 `latticelog-mcp` 中，并由 CI 里的 `scripts/check_doc_codeblocks.py` 自动活体验证：

```datalog
rel Dep(consumer: Str, pkg: Str).
rel PublicRelease(pkg: Str).
rel EditedPkg(pkg: Str).
rel ExemptPkg(pkg: Str).

lat BlastHops(edited: Str, pkg: Str; hops: Min<Int>).
rel ReleaseAlert(edited: Str, release_pkg: Str, hops: Int).

BlastHops(p, p; 0) :- EditedPkg(p).
BlastHops(edited, consumer; h + 1) :- BlastHops(edited, dep; h), Dep(consumer, dep).

ReleaseAlert(edited, rel_pkg, h) :-
  BlastHops(edited, rel_pkg; h),
  PublicRelease(rel_pkg),
  not ExemptPkg(edited).
```

- 在 `fork()` / `withFork()` 子实例里注入 `ExemptPkg("core")`，即可无污染验证豁免是否消除 `ReleaseAlert`。
- 调用 `explain("ReleaseAlert", ...)` 会返回从 `EditedPkg` 经由每条 `Dep` 边与 `not ExemptPkg`（`NegatedAbsence`）构成的完整因果 Proof DAG。

---

## 5. 15 分钟代码库导览

按以下顺序阅读 5 个核心入口文件，即可掌握整个仓库的骨架：

1. [`datalog/pkg.generated.mbti`](https://github.com/wehhew/latticelog/blob/main/datalog/pkg.generated.mbti) — `wehhew/latticelog` 冻结公开 ABI（全部公开类型、`Engine` 方法与 `#non_exhaustive` 枚举）。
2. [`datalog/engine.mbt`](https://github.com/wehhew/latticelog/blob/main/datalog/engine.mbt) — `Engine` 内部状态组织（`ValTable`、列式表、轮次窗口、`ProofArena`、`fork()`、`clear_derived()`、`reset()`）。
3. [`datalog/e006.mbt`](https://github.com/wehhew/latticelog/blob/main/datalog/e006.mbt) — 两阶段静态单调性与分层检查器，在编译期阻断不合流的循环格读。
4. [`bindings/js/bridge/bridge.mbt`](https://github.com/wehhew/latticelog/blob/main/bindings/js/bridge/bridge.mbt) — 将 `wehhew/latticelog` 封装为零依赖 JS ESM + Wasm-GC `foreign_library` 的标准范本。
5. [`tools/ci_audit/audit.mbt`](https://github.com/wehhew/latticelog/blob/main/tools/ci_audit/audit.mbt) — 用 `latticelog` 自身守护架构分层、发布包纯净度与双语文档一致性的 Dogfooding 审计规则。

### 核心仓库不变量速查

- **`datalog/` 零外部依赖**，且 `datalog/lattice/` 绝不依赖根包 `wehhew/latticelog`。
- **四端完全确定性**：固定种子哈希、规范排序输出、全整数索引内存池（杜绝 Perceus 引用计数环）。
- **全链路防漂移 CI**：每次 PR 覆盖四端编译测试、JS/Wasm-GC 双后端对账、64 位 Soufflé 与纯 Python 格预言机差分、文档 `.dl` 代码块活体验证、跨模块版本号锁以及 Wasm-GC 体积预算门禁。

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [溯源 DAG、JSON 桥接与 FromRow](04-provenance-json-rowview.md)
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md) *（当前位置）*
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [包使用指南（`datalog-reference.md`）](datalog-reference.md)
