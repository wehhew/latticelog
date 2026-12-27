# Offline Kubernetes YAML RBAC Auditor (Pure MoonBit: `moonmark` + `latticelog`)

**English** | [简体中文](README.zh-CN.md)

A standalone, zero-Python example combining two pure MoonBit 1.0 packages into a **single ~500 KB raw / ~192–194 KB gzip-9 Wasm-GC binary** (or JS ESM module):

- **[`yuxuan-fan/moonmark`](https://github.com/yuxuan-fan/moonmark) (`@0.36.3`, `src/config`)** — parses multi-document Kubernetes YAML 1.2 manifests directly via `yaml_parse_all` + `yaml_to_json`.
- **[`wehhew/latticelog`](https://github.com/wehhew/latticelog) (`@0.2.2`)** — shreds the parsed manifests via `ShredSpec` + `ShredExpr::Coalesce`, evaluates declarative Lattice Datalog RBAC escalation rules (`HighRiskBinding`, `SubjectMaxRisk` over `Max<Int>`), resolves namespaced `Role`/`RoleBinding` default namespaces via `--namespace`, emits causal `explain()` Proof DAGs, and runs isolated `Engine::fork()` What-If exemption checks.

> **Architecture isolation**: this example owns its own `moon.work` and `moon.mod` outside the root workspace, keeping `datalog/` (`wehhew/latticelog`) strictly at **zero external dependencies**.

---

## Quick Start

```bash
cd examples/k8s_yaml_audit

# 0. Fetch mooncakes.io registry index & dependencies (needed once on fresh MoonBit installs)
moon update

# 1. Run built-in MoonBit tests (multi-doc RBAC, omitted-namespace inheritance, proof DAG, fork() What-If, moonmark 0.36.3 regression)
moon test --target wasm-gc
moon test --target js

# 2. Build the single-file offline Wasm-GC & JS ESM binaries
moon build --target wasm-gc --release --strip
moon build --target js --release

# 3. Audit the included multi-document sample manifest (with What-If service-account exemption)
node run_k8s_audit.mjs sample_rbac.yaml --exempt platform/deploy-bot
```

To audit a real CNCF release manifest (e.g., Argo CD `v2.13.3` — whose official `manifests/install.yaml` omits `metadata.namespace` on its 6 `Role`s and 6 `RoleBinding`s because it is meant for `kubectl apply -n argocd -f install.yaml`):

```bash
curl -fsSL https://raw.githubusercontent.com/argoproj/argo-cd/v2.13.3/manifests/install.yaml -o argocd.yaml
node run_k8s_audit.mjs argocd.yaml --namespace argocd --exempt argocd/argocd-application-controller
```

*(Node `>= 24` runs the Wasm-GC binary directly; older Node `>= 20.19` automatically falls back to the compiled JS ESM build via `--backend js` or `auto`. Pass `--json` for CI machine-readable output; invalid manifests exit with code `1` in both text and `--json` modes.)*

---

## Verified Real-World CNCF Benchmark (`moonc v1.0.0-rc3+59b6157b9 (2026-12-22)`)

Measured with `yuxuan-fan/moonmark@0.36.3` + `wehhew/latticelog@0.2.2` against independent PyYAML + `latticelog` ground truth across 3 unmodified CNCF official release manifests:

- **Reproducible clean build size** (`moon -C examples/k8s_yaml_audit build --target wasm-gc --release --strip` on `moonc v1.0.0-rc3+59b6157b9 (2026-12-22)`):
  **`499,975 B` (`500.0 KB`) raw / `193,704 B` (`193.7 KB`) gzip-9** (Node `zlib` level 9; host `gzip -9` implementations vary by ~1–2 KB while raw bytes are OS-independent).

| Manifest | Raw YAML | Docs | Wasm-GC E2E (Warm P50 / Cold) | JS ESM (Warm P50) | `wasm-gc == js` | High-Risk Findings (vs PyYAML) | What-If `fork()` Exemption (`parent_unchanged=true`) |
| :--- | ---: | :---: | ---: | ---: | :---: | :---: | :--- |
| **`ingress-nginx` `v1.12.0`** | `16.2 KB` | `19 / 19` | **`8.7 ms`** / `54.5 ms` | `19.9 ms` | Byte-identical | **`7 / 7` (`0 FP / 0 FN`)** | `--exempt ingress-nginx/ingress-nginx`: `7 -> 2` (`7/7` explained) |
| **`cert-manager` `v1.16.2`** | `986.8 KB` | `49 / 49` | **`81.1 ms`** / `72.8 ms` | `166.7 ms` | Byte-identical | **`33 / 33` (`0 FP / 0 FN`)** | `--exempt cert-manager/cert-manager-cainjector`: `33 -> 30` (`33/33` explained) |
| **`argocd` `v2.13.3`** | **`1.34 MB`** | **`59 / 59`** | **`110.6 ms`** / `94.3 ms` | `181.3 ms` | **Byte-identical** | **`30 / 30` (`0 FP / 0 FN`)** | `--namespace argocd --exempt argocd/argocd-application-controller`: **`30 -> 24`** (merges 6 `RoleBinding`s + `ClusterRoleBinding`s onto 6 SAs; without `--namespace`, `30 -> 27`) |

---

## Files

- `audit.mbt` — `K8S_RBAC_RULES` (with `DefaultNamespace` / `EffectiveObjNs` scoping), `build_k8s_shred_spec()`, and exported `yaml_to_items_json` / `audit_k8s_yaml_in_namespace` / `audit_k8s_yaml`.
- `audit_test.mbt` — Offline tests covering static rule validation, multi-document RBAC auditing, omitted-namespace `RoleBinding` inheritance & dual-binding What-If exemption, `Group` cluster scoping, `moonmark@0.36.3` multiline folded plain-scalar regression, and fail-closed YAML errors.
- `sample_rbac.yaml` — Compact 5-document Kubernetes YAML fixture (CRD + `ClusterRole` + `ClusterRoleBinding` + `Role` + `RoleBinding`).
- `run_k8s_audit.mjs` — Zero-dependency Node.js CLI runner supporting `--namespace <ns>` (`-n`), `--exempt <ns>/<sa>`, `--backend wasm-gc|js`, and `--json`.
