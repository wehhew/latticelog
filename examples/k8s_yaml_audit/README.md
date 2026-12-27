# Offline Kubernetes YAML RBAC Auditor (Pure MoonBit: `moonmark` + `latticelog`)

**English** | [简体中文](README.zh-CN.md)

A standalone, zero-Python example combining two pure MoonBit 1.0 packages into a **single ~193 KB gzip Wasm-GC binary** (or JS ESM module):

- **[`yuxuan-fan/moonmark`](https://github.com/yuxuan-fan/moonmark) (`@0.36.3`, `src/config`)** — parses multi-document Kubernetes YAML 1.2 manifests directly via `yaml_parse_all` + `yaml_to_json`.
- **[`wehhew/latticelog`](https://github.com/wehhew/latticelog) (`@0.2.2`)** — shreds the parsed manifests via `ShredSpec` + `ShredExpr::Coalesce`, evaluates declarative Lattice Datalog RBAC escalation rules (`HighRiskBinding`, `SubjectMaxRisk` over `Max<Int>`), emits causal `explain()` Proof DAGs, and runs isolated `Engine::fork()` What-If exemption checks.

> **Architecture isolation**: this example owns its own `moon.work` and `moon.mod` outside the root workspace, keeping `datalog/` (`wehhew/latticelog`) strictly at **zero external dependencies**.

---

## Quick Start

```bash
cd examples/k8s_yaml_audit

# 1. Run built-in MoonBit tests (multi-doc RBAC, proof DAG, fork() What-If, moonmark 0.36.3 regression)
moon test --target wasm-gc
moon test --target js

# 2. Build the single-file offline Wasm-GC & JS ESM binaries
moon build --target wasm-gc --release --strip
moon build --target js --release

# 3. Audit the included multi-document sample manifest (with What-If service-account exemption)
node run_k8s_audit.mjs sample_rbac.yaml --exempt platform/deploy-bot
```

To audit a real CNCF release manifest (e.g., Argo CD, cert-manager, or ingress-nginx):

```bash
curl -fsSL https://raw.githubusercontent.com/argoproj/argo-cd/v2.13.3/manifests/install.yaml -o argocd.yaml
node run_k8s_audit.mjs argocd.yaml --exempt argocd/argocd-application-controller
```

*(Node `>= 24` runs the Wasm-GC binary directly; older Node `>= 20.19` automatically falls back to the compiled JS ESM build via `--backend js` or `auto`.)*

---

## Verified Real-World CNCF Benchmark (`moonc v1.0.0-rc3`)

Measured with `yuxuan-fan/moonmark@0.36.3` + `wehhew/latticelog@0.2.2` against independent PyYAML + `latticelog` ground truth across 3 unmodified CNCF official release manifests:

- **Combined `wasm-gc --release --strip` binary**: **`494.3 KB` (`494,255 B`) raw / `193.3 KB` (`193,312 B`) gzip-9**

| Manifest | Raw YAML | Docs | Wasm-GC E2E (Warm P50 / Cold) | JS ESM (Warm P50) | `wasm-gc == js` | High-Risk Findings (vs PyYAML) | `explain()` & `fork()` What-If |
| :--- | ---: | :---: | ---: | ---: | :---: | :---: | :--- |
| **`ingress-nginx` `v1.12.0`** | `16.2 KB` | `19 / 19` | **`10.0 ms`** / `59.8 ms` | `20.1 ms` | Byte-identical | **`7 / 7` (`0 FP / 0 FN`)** | `7/7` · `7 -> 2` (`parent_unchanged=true`) |
| **`cert-manager` `v1.16.2`** | `986.8 KB` | `49 / 49` | **`66.8 ms`** / `97.0 ms` | `136.4 ms` | Byte-identical | **`33 / 33` (`0 FP / 0 FN`)** | `33/33` · `33 -> 30` (`parent_unchanged=true`) |
| **`argocd` `v2.13.3`** | **`1.34 MB`** | **`59 / 59`** | **`80.6 ms`** / `87.6 ms` | `154.7 ms` | **Byte-identical** | **`30 / 30` (`0 FP / 0 FN`)** | **`30/30` · `30 -> 27` (`parent_unchanged=true`)** |

---

## Files

- `audit.mbt` — `K8S_RBAC_RULES`, `build_k8s_shred_spec()`, and exported `yaml_to_items_json` / `audit_k8s_yaml`.
- `audit_test.mbt` — Offline tests covering multi-document RBAC auditing, causal `explain()`, `Engine::fork()` isolation, `moonmark@0.36.3` multiline folded plain-scalar regression, and fail-closed YAML errors.
- `sample_rbac.yaml` — Compact 5-document Kubernetes YAML fixture (CRD + `ClusterRole` + `ClusterRoleBinding` + `Role` + `RoleBinding`).
- `run_k8s_audit.mjs` — Zero-dependency Node.js CLI runner supporting `--backend wasm-gc|js`, `--exempt <ns>/<sa>`, and `--json`.
