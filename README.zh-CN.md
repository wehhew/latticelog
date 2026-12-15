# latticelog

[English](README.md) | **简体中文**

> 纯 **MoonBit 1.0** 实现的现代 **Lattice Datalog** 推理引擎——零外部依赖、四端确定性（`wasm-gc` / `wasm` / `js` / `native`），内置 Flix/Ascent 风格统一提升格、域索引 E006 单调性分层检查、Why-Provenance 推导 DAG 与零 JSON 中转的 `RowView` / JSON 事实桥接。

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![MoonBit 1.0](https://img.shields.io/badge/Toolchain-MoonBit_1.0_(moonc_v1.0.0--rc1+)-7B61FF)](https://www.moonbitlang.com/)
[![Targets](https://img.shields.io/badge/Targets-wasm--gc_%7C_wasm_%7C_js_%7C_native-0EA5E9)](#本地验证)

---

## 当前工程进度

| 阶段 | 核心内容 | 状态 |
| :--- | :--- | :---: |
| **Stage 1 (`datalog/lattice`)** | `Lattice` / `BoundedLattice` / `WideningLattice` 三大 Trait、9 种统一提升格（`MinInt`/`MaxInt`/`MinFloat`/`MaxFloat`/`BoolOr`/`BoolAnd`/`Flat[T]`/`Interval`（含饱和算术与 Cousot 加宽）/`ValSet[T]`）、代数公理检验器、300U QuickCheck、`proof-enabled` `laws.mbtp` 形式化引理试点 | **已完成** |
| **Stage 2（运行时底座）** | 规范唯一 32-bit `ValId`（29-bit 有符号内联整数优先）、全池 Hash-Consing `ValTable`（CSR 扁平 `Set` + 并行 `Interval` + 原子预算守卫）、固定种子 `UInt32` 哈希混合器、四端受检 `Int64`/`Double` 算术、结构化 `DatalogError` 诊断 | **已完成** |
| **Stage 3 + 3.5（DSL 前端与 E006 检查器）** | 零拷贝词法与深度受限语法解析（`rel`/`lat`、`;` 分隔、0-arity/0-key、`not`、无环 `let` DAG、`agg`、`set[...]`）、顺序无关两遍 `ExprType` 类型统一、域索引 `ValTone` 两阶段 E006 单调性分层检查 | **已完成** |
| **Stage 4（执行内核与 Naive 预言机门禁）** | Epoch 标签化 `RelTable`/`LatTable` 半朴素不动点、`FlatHashIndex`、增量追加与诚实按层回撤、Widening 生命周期、白盒 Naive 预言机 Tier 1 差分门禁 | 下一阶段 |
| **Stage 5（Provenance、`RowView` 与 JSON 桥接）** | 只追加 `ProofNodeId` Arena（普遍吸收替换 + Mark-and-Compact GC）、`RowView`/`FromRow`、`ShredSpec` + `load_json_doc` | 规划中 |
| **Stage 6（验证护城河与基准）** | T01–T15 杀手级回归套件、`queryFuzz` 蜕变测试、B1–B5 `moon bench` | 规划中 |

---

## 本地验证

```bash
# datalog/lattice 零警告严格检查（含 proof-enabled 与 laws.mbtp）
moon check --package-path datalog/lattice --deny-warn

# 四端全量测试
moon -C datalog test --target wasm-gc
moon -C datalog test --target wasm
moon -C datalog test --target js
moon -C datalog test --target native

# 仓库卫生门禁（UTF-8/LF、禁止产物、密钥与本机路径泄露扫描）
python scripts/check_repo_hygiene.py
```

---

## 开源协议

本项目采用 **Apache License 2.0** 协议（详见 [`LICENSE`](LICENSE)）。
