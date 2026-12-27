# 离线 Kubernetes YAML RBAC 审计示例（纯 MoonBit：`moonmark` + `latticelog`）

[English](README.md) | **简体中文**

这是一个完全零 Python、独立隔离的 MoonBit 1.0 组合示例，将两颗纯 MoonBit 库编译为**单个 ~193 KB gzip 的 Wasm-GC 二进制**（同时支持 JS ESM）：

- **[`yuxuan-fan/moonmark`](https://github.com/yuxuan-fan/moonmark)（`@0.36.3`，`src/config`）**：通过 `yaml_parse_all` + `yaml_to_json` 直接解析多文档 Kubernetes YAML 1.2 清单。
- **[`wehhew/latticelog`](https://github.com/wehhew/latticelog)（`@0.2.2`）**：通过 `ShredSpec` + `ShredExpr::Coalesce` 自动抽取 RBAC 事实表，运行声明式 Lattice Datalog 权限提权规则（`HighRiskBinding` 与 `Max<Int>` 风险格 `SubjectMaxRisk`），产出完整 `explain()` 因果证明图，并在隔离的 `Engine::fork()` 副本中执行 ServiceAccount 豁免 What-If 推演。

> **架构隔离说明**：本示例拥有独立的 `moon.work` 与 `moon.mod`，游离于根工作区之外，核心内核 `datalog/`（`wehhew/latticelog`）继续严格保持**零外部依赖**。

---

## 快速运行

```bash
cd examples/k8s_yaml_audit

# 1. 运行内置 MoonBit 单测（多文档 RBAC、Proof DAG、fork() What-If 与 moonmark 0.36.3 回归）
moon test --target wasm-gc
moon test --target js

# 2. 编译单文件离线 Wasm-GC 与 JS ESM 产物
moon build --target wasm-gc --release --strip
moon build --target js --release

# 3. 审计内置示例清单（同时模拟豁免 platform/deploy-bot 的 What-If 推演）
node run_k8s_audit.mjs sample_rbac.yaml --exempt platform/deploy-bot
```

直接审计真实 CNCF 官方发布清单（以 Argo CD `v2.13.3` 为例）：

```bash
curl -fsSL https://raw.githubusercontent.com/argoproj/argo-cd/v2.13.3/manifests/install.yaml -o argocd.yaml
node run_k8s_audit.mjs argocd.yaml --exempt argocd/argocd-application-controller
```

*（Node `>= 24` 直接运行 Wasm-GC；Node `>= 20.19` 可自动回退至 JS ESM 或显式指定 `--backend js`。）*

---

## 真实 CNCF 官方清单实测（`moonc v1.0.0-rc3`）

基于 `yuxuan-fan/moonmark@0.36.3` + `wehhew/latticelog@0.2.2`，在 3 份未修改的 CNCF 官方发布 YAML 上与独立 PyYAML + `latticelog` 真值逐条对拍：

- **合并后 `wasm-gc --release --strip` 体积**：**`494.3 KB`（`494,255 B`）raw / `193.3 KB`（`193,312 B`）gzip-9**

| 清单 | 原始 YAML | 文档数 | Wasm-GC 端到端（热态 P50 / 冷启） | JS ESM（热态 P50） | `wasm-gc == js` | 高危检出（vs PyYAML） | `explain()` 与 `fork()` What-If |
| :--- | ---: | :---: | ---: | ---: | :---: | :---: | :--- |
| **`ingress-nginx` `v1.12.0`** | `16.2 KB` | `19 / 19` | **`10.0 ms`** / `59.8 ms` | `20.1 ms` | 逐字节一致 | **`7 / 7`（`0 FP / 0 FN`）** | `7/7` · `7 -> 2`（父引擎零污染） |
| **`cert-manager` `v1.16.2`** | `986.8 KB` | `49 / 49` | **`66.8 ms`** / `97.0 ms` | `136.4 ms` | 逐字节一致 | **`33 / 33`（`0 FP / 0 FN`）** | `33/33` · `33 -> 30`（父引擎零污染） |
| **`argocd` `v2.13.3`** | **`1.34 MB`** | **`59 / 59`** | **`80.6 ms`** / `87.6 ms` | `154.7 ms` | **逐字节一致** | **`30 / 30`（`0 FP / 0 FN`）** | **`30/30` · `30 -> 27`（父引擎零污染）** |

---

## 目录说明

- `audit.mbt`：`K8S_RBAC_RULES`、`build_k8s_shred_spec()`，以及导出的 `yaml_to_items_json` / `audit_k8s_yaml`。
- `audit_test.mbt`：离线单元测试（多文档 RBAC 审计、因果 `explain()`、`Engine::fork()` 隔离、`moonmark@0.36.3` 多行折叠普通标量回归与非法 YAML Fail-Closed 校验）。
- `sample_rbac.yaml`：精简 5 文档 Kubernetes YAML 样例（含 CRD + `ClusterRole` + `ClusterRoleBinding` + `Role` + `RoleBinding`）。
- `run_k8s_audit.mjs`：零依赖 Node.js CLI 运行器，支持 `--backend wasm-gc|js`、`--exempt <ns>/<sa>` 与 `--json`。
