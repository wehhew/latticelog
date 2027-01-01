# 离线 Kubernetes YAML RBAC 审计示例（纯 MoonBit：`moonmark` + `latticelog`）

[English](README.md) | **简体中文**

这是一个完全零 Python、独立隔离的 MoonBit 1.0 组合示例，将两颗纯 MoonBit 库编译为**单个 ~502 KB raw / ~195 KB gzip-9 的 Wasm-GC 二进制**（同时支持压缩 JS ESM），既可在 Node.js 命令行运行，也可在浏览器 **100% 离线在线体验：[`https://wehhew.github.io/latticelog/k8s-audit/?lang=zh`](https://wehhew.github.io/latticelog/k8s-audit/?lang=zh)**：

- **[`yuxuan-fan/moonmark`](https://github.com/yuxuan-fan/moonmark)（`@0.36.3`，`src/config`）**：通过 `yaml_parse_all` + `yaml_to_json` 直接解析多文档 Kubernetes YAML 1.2 清单。
- **[`wehhew/latticelog`](https://github.com/wehhew/latticelog)（`@0.3.0`）**：通过 `ShredSpec` + `ShredExpr::Coalesce` 自动抽取 RBAC 事实表，结合 `--namespace` 解析省略了 `metadata.namespace` 的 `Role` / `RoleBinding` 命名空间，运行声明式 Lattice Datalog 权限提权规则（`HighRiskBinding` 与 `Max<Int>` 风险格 `SubjectMaxRisk`），产出完整 `explain()` 因果证明图，并在隔离的 `Engine::fork()` 副本中执行 ServiceAccount 豁免 What-If 推演。

> **架构隔离说明**：本示例拥有独立的 `moon.work` 与 `moon.mod`，游离于根工作区之外，核心内核 `datalog/`（`wehhew/latticelog`）继续严格保持**零外部依赖**。

---

## 快速运行

```bash
cd examples/k8s_yaml_audit

# 0. 同步 mooncakes.io 索引与依赖（全新 MoonBit 环境首次运行必需）
moon update

# 1. 运行内置 MoonBit 单测（多文档 RBAC、省略 namespace 继承、Proof DAG、fork() What-If 与 moonmark 0.36.3 回归）
moon test --target wasm-gc
moon test --target js

# 2. 编译单文件离线 Wasm-GC 与 JS ESM 产物
moon build --target wasm-gc --release --strip
moon build --target js --release

# 3. 审计内置示例清单（同时模拟豁免 platform/deploy-bot 的 What-If 推演）
node run_k8s_audit.mjs sample_rbac.yaml --exempt platform/deploy-bot

# 4. 构建并双后端烟雾校验浏览器离线工作台（产物输出至 web/dist/）
node build_web.mjs --smoke --require-wasm
```

直接审计真实 CNCF 官方发布清单（以 Argo CD `v2.13.3` 为例——其官方 `manifests/install.yaml` 面向 `kubectl apply -n argocd -f install.yaml`，6 个 `Role` 和 6 个 `RoleBinding` 均省略了 `metadata.namespace`，传入 `--namespace argocd` 即可正确归属命名空间）：

```bash
curl -fsSL https://raw.githubusercontent.com/argoproj/argo-cd/v2.13.3/manifests/install.yaml -o argocd.yaml
node run_k8s_audit.mjs argocd.yaml --namespace argocd --exempt argocd/argocd-application-controller
```

*（Node `>= 24` 直接运行 Wasm-GC；Node `>= 20.19` 自动回退至 JS ESM 或显式指定 `--backend js`。支持 `--json` 输出供 CI 消费，非法 YAML 在文本与 `--json` 模式下均以退出码 `1` 失败。）*

---

## 真实 CNCF 官方清单实测（`moonc v1.0.0-rc3+59b6157b9 (2026-12-22)`）

基于 `yuxuan-fan/moonmark@0.36.3` + `wehhew/latticelog@0.2.2`，在 3 份未修改的 CNCF 官方发布 YAML 上与独立 PyYAML + `latticelog` 真值逐条对拍：

- **可复现干净重编体积**（`moon -C examples/k8s_yaml_audit build --target wasm-gc --release --strip`，`moonc v1.0.0-rc3+59b6157b9 (2026-12-22)`）：
  **`501,835 B`（`501.8 KB`）raw / `194,907 B`（`194.9 KB`）gzip-9**（Node `zlib` level 9；`esbuild@0.28.2` 压缩 JS ESM 回退产物为 **`638,007 B`（`638.0 KB`）raw / `166,297 B`（`166.3 KB`）gzip-9**；不同平台 `gzip -9` 实现存在 ~1–2 KB 差异，raw 字节跨平台完全一致）。

| 清单 | 原始 YAML | 文档数 | Wasm-GC 端到端（热态 P50 / 冷启） | JS ESM（热态 P50） | `wasm-gc == js` | 高危检出（vs PyYAML） | What-If `fork()` 豁免实测（`parent_unchanged=true`） |
| :--- | ---: | :---: | ---: | ---: | :---: | :---: | :--- |
| **`ingress-nginx` `v1.12.0`** | `16.2 KB` | `19 / 19` | **`8.7 ms`** / `54.5 ms` | `19.9 ms` | 逐字节一致 | **`7 / 7`（`0 FP / 0 FN`）** | `--exempt ingress-nginx/ingress-nginx`：`7 -> 2`（`7/7` 溯源） |
| **`cert-manager` `v1.16.2`** | `986.8 KB` | `49 / 49` | **`81.1 ms`** / `72.8 ms` | `166.7 ms` | 逐字节一致 | **`33 / 33`（`0 FP / 0 FN`）** | `--exempt cert-manager/cert-manager-cainjector`：`33 -> 30`（`33/33` 溯源） |
| **`argocd` `v2.13.3`** | **`1.34 MB`** | **`59 / 59`** | **`110.6 ms`** / `94.3 ms` | `181.3 ms` | **逐字节一致** | **`30 / 30`（`0 FP / 0 FN`）** | `--namespace argocd --exempt argocd/argocd-application-controller`：**`30 -> 24`**（将 `RoleBinding` 与 `ClusterRoleBinding` 合并归属至 6 个 SA；不传 `--namespace` 时为 `30 -> 27`） |

---

## 目录说明

- `audit.mbt`：`K8S_RBAC_RULES`（含 `DefaultNamespace` / `EffectiveObjNs` 命名空间规则）、`build_k8s_shred_spec()`、CLI 导出函数（`yaml_to_items_json` / `audit_k8s_yaml_in_namespace` / `audit_k8s_yaml`），以及浏览器交互会话导出（`engine_version` / `k8s_rules_dsl` / `k8s_load` / `k8s_toggle_exempt` / `k8s_explain`）。
- `audit_test.mbt`：离线单元测试（静态校验、多文档 RBAC 审计、省略 namespace 的 `RoleBinding` 继承与双绑定联合豁免、`Group` 集群作用域、交互会话 `fork()`/`explain()` 往返、`moonmark@0.36.3` 多行折叠普通标量回归与非法 YAML Fail-Closed）。
- `sample_rbac.yaml`：精简 5 文档 Kubernetes YAML 样例（含 CRD + `ClusterRole` + `ClusterRoleBinding` + `Role` + `RoleBinding`）。
- `run_k8s_audit.mjs`：零依赖 Node.js CLI 运行器，支持 `--namespace <ns>`（`-n`）、`--exempt <ns>/<sa>`、`--backend wasm-gc|js` 与 `--json`。
- `build_web.mjs`：浏览器工作台构建、压缩与 Wasm-GC / JS ESM 双后端一致性烟雾脚本。
- `web/`：零 CDN、零 `innerHTML`、中英双语 Carbon Graphite 浏览器工作台（部署于 `https://wehhew.github.io/latticelog/k8s-audit/`，支持拖拽 `.yaml`、`-n` 命名空间归属、纯 SVG 交互式 `explain()` Proof DAG、亚毫秒 `Engine::fork()` What-If 豁免推演与 SARIF 2.1.0 / JSON / SVG 导出）。
