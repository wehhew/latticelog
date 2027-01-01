# latticelog

**English** | [简体中文](README.zh-CN.md)

> A pure **MoonBit 1.0** **Lattice Datalog** rule engine — zero third-party dependencies and identical results across `wasm-gc`, `wasm`, `js`, and `native`. Write declarative rules over graphs, policies, or JSON data; let the engine merge shortest paths, sets, and intervals automatically across cycles, catch unsafe recursive logic early (`E006`), and explain any result step-by-step with `explain()`.

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![npm](https://img.shields.io/npm/v/%40latticelog%2Fcore)](https://www.npmjs.com/package/@latticelog/core)
[![Playground](https://img.shields.io/badge/Playground-Try_Online_(Wasm--GC)-0D9488)](https://wehhew.github.io/latticelog/playground/?lang=en)
[![Docs](https://img.shields.io/badge/Docs-GitHub_Pages-2563EB)](https://wehhew.github.io/latticelog/)
[![MoonBit 1.0](https://img.shields.io/badge/Toolchain-MoonBit_1.0_(moonc_v1.0.0--rc1+)-7B61FF)](https://www.moonbitlang.com/)
[![Targets](https://img.shields.io/badge/Targets-wasm--gc_%7C_wasm_%7C_js_%7C_native-0EA5E9)](#verification)

> **Try it in your browser (100% offline, zero upload)**: launch the [**Online SBOM Auditor & Lattice Datalog Playground**](https://wehhew.github.io/latticelog/playground/?lang=en) (Wasm-GC with automatic minified JS ESM fallback, 1-click EN/ZH toggle, guided scenario cards, interactive SVG `explain()` Proof DAGs & What-If simulator), or jump straight to the [**Agent Workspace Guard preset**](https://wehhew.github.io/latticelog/playground/?preset=guard&lang=en) (2-hop symlink secret escape + 2-hop release blast radius rules, companion to the [`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp) MCP guardrail server).

See [`datalog/README.md`](datalog/README.md) for the `mooncakes.io` API reference, DSL quick reference, 10-lattice & 51-builtin tables, [`datalog/lattice/README.md`](datalog/lattice/README.md) for the standalone math lattices, and [`CHANGELOG.md`](CHANGELOG.md) for the **`v0.3.0`** / `@latticelog/core 0.3.0` release notes and `v0.2.0` migration guide. Full Chinese guides live in [`docs/zh/`](docs/zh/01-getting-started.md) and on the [bilingual GitHub Pages site](https://wehhew.github.io/latticelog/).

## Documentation Map

| Guide | Topic | 中文版 |
| :--- | :--- | :--- |
| [01. Getting Started](docs/01-getting-started.md) | 10-minute mental model (`rel` vs `lat`, missing key = `Bottom`), first program, `validate_program` CI check | [01. 快速上手](docs/zh/01-getting-started.md) |
| [02. DSL & 10-Lattice Handbook](docs/02-dsl-and-lattices.md) | Choosing among 9 built-in merge rules, custom `LatticeOps` & law checking, `agg`, `let`, `Skip` rules | [02. 语法与格选型](docs/zh/02-dsl-and-lattices.md) |
| [03. E006 & Diagnostics](docs/03-e006-and-diagnostics.md) | `E001`–`E019` lookup table + 6 common `^~~~` error patterns and direct fixes | [03. E006 与排错](docs/zh/03-e006-and-diagnostics.md) |
| [04. Provenance, JSON & `FromRow`](docs/04-provenance-json-rowview.md) | Step-by-step `explain()` JSON graph (6 node kinds), `ShredSpec` + `Coalesce`, 4-table `load_json_doc`, exact `Int64`, zero-JSON `RowView` | [04. 溯源与 JSON](docs/zh/04-provenance-json-rowview.md) |
| [05. Industrial Cookbook](docs/05-cookbook.md) | Complete recipes: Enterprise RBAC, CycloneDX SBOM CVE/license audit, microservice failover, SSA + loop bounds, isolated `fork()` What-If | [05. 实战范例](docs/zh/05-cookbook.md) |
| [06. Architecture & Budgets](docs/06-architecture-and-budgets.md) | Engine internals, tuning the 6 Wasm32 memory/loop limits, and recovering from `aborted` locks | [06. 架构与预算](docs/zh/06-architecture-and-budgets.md) |
| [07. Ecosystem Overview](docs/07-ecosystem-overview.md) | "One Kernel, Three Shells" map (`datalog/`, Playground, `@latticelog/core`, `latticelog-mcp`), dataflow anatomy & 15-min tour | [07. 生态全景导读](docs/zh/07-ecosystem-overview.md) |
| [08. Glossary & Cheat Sheet](docs/08-glossary-and-cheatsheet.md) | Term lookup, DSL/API cheat sheet, `E001`–`E019` glance table, and short answers to common confusions | [08. 术语表与速查](docs/zh/08-glossary-and-cheatsheet.md) |
| [`datalog/lattice/README.md`](datalog/lattice/README.md) | Standalone `wehhew/latticelog/lattice` subpackage guide | [独立格包指南](docs/zh/lattice-reference.md) |

---

## Ecosystem & Real-World Showcase

| Pillar | Live Entry / Repo | Capabilities & Measured Facts |
| :--- | :--- | :--- |
| **Interactive Browser Playground** | [Playground](https://wehhew.github.io/latticelog/playground/?lang=en) · [Agent Guard Preset](https://wehhew.github.io/latticelog/playground/?preset=guard&lang=en) | 100% offline client-side execution (`v0.3.0`, `moonc v1.0.0-rc3+59b6157b9`: Wasm-GC **`452.8 KB` raw / `182.7 KB` gz9** with automatic minified JS ESM **`585.1 KB` raw / `158.1 KB` gz9** fallback; compare bare engine `474.8 KB` raw / `182.4 KB` gz9 under `wasm-gc --release --strip`); 1-click EN/ZH toggle & guided scenario cards, built-in `package-lock.json` & CycloneDX SBOM auditor, 5 presets (incl. Agent Workspace Guard), What-If diffing, and interactive SVG `explain()` Proof DAGs. |
| **AI Agent Guardrail MCP & UI** | [`wehhew/latticelog-mcp`](https://github.com/wehhew/latticelog-mcp) · [`mooncakes.io`](https://mooncakes.io/docs/wehhew/latticelog_mcp) | Zero-third-party-dependency Wasm/Native MCP Server built on `wehhew/latticelog@0.2.2` (1-command `moonx wehhew/latticelog_mcp@0.2.1`; `v0.2.1` unstripped `moon build --target wasm --release` under `moonc v1.0.0-rc3`, `a067213`: **`1,845.6 KB` (`1,802.3 KiB` / `1,845,573 B`) raw / `~557.4 KB` (`544.4 KiB`) gz9**, incl. **`341.9 KB` (`341,949 B`)** Carbon Graphite / Swiss Editorial pure-SVG UI HTML, 9 bilingual tools, Immutable Snapshot Guard & L3 `audit_diff`, vs bare engine under `moonc v1.0.0-rc3`: `473.5 KB` raw / `181.8 KB` gz9 `wasm-gc`, `482.6 KB` raw / `199.4 KB` gz9 linear `wasm`). Ships an **Antigravity** interactive **SEP-1865** Verdict / Proof DAG / `fork()` What-If panel (`examples/antigravity-plugin/`), an **OpenSeek (`2026-07-28`)** skill (`examples/openseek-skill/`), and standard NDJSON stdio MCP tool integration for any MCP client. *Operates by default as a model/UI-invoked advisory audit & What-If layer; host-enforced interception requires a `PreToolUse`-style hook.* |
| **OpenSeek Approval Pre-Hook Benchmark** | [`wehhew/openseek-guard-bench`](https://github.com/wehhew/openseek-guard-bench) · [RFC `#3394`](https://github.com/moonbitlang/openseek/issues/3394) | **315 live trials** (`deepseek-flash`: **15 standard multi-hop fixtures** [Win 135 + Linux 135] + **5 Linux Brutal fixtures** [45] = **20 live fixtures**; offline Exp 1A covers **37 fixtures**) embedding `wehhew/latticelog` in a host-enforced `--approval-pre-hook`: **`0` false allows across all guarded/treatment arms** (vs Baseline `1 / 2 / 5` false allows in Win Exp 1B / Linux Exp 1B / Linux Brutal). Recorded `results/` latencies — offline Datalog kernel `eval_ms_internal`: **Linux `0.086–0.187 ms`** (`--serve-jsonl` 100× `fork()` P50 `60.0 µs`) / **Windows `0.134–0.841 ms`** (P50 `142.9 µs`); offline native E2E (git/fs collect + eval): **Linux `4.05–5.71 ms`** (P50 `4.48 ms`) / **Windows `104.4–214.4 ms`** (P50 `116.9 ms`); live OpenSeek short-circuit (`llm_called=false`, incl. hook spawn): **Linux `8.0–27.9 ms`** (Exp 1B P50 `11.23 ms`) / **Windows `149.7–268.4 ms`** (Exp 1B P50 `234 ms`). Exp 1B token savings: **`57.8%–61.6%`** (`--deny-only`) up to **`76.3%`** (Linux) / **`80.6%`** (Windows) (`Treatment-Full`, `--with-repo-allow`). |
| **Zero-Dep JS/TS SDK (`@latticelog/core`)** | [@latticelog/core@0.3.0 on npm](https://www.npmjs.com/package/@latticelog/core) · [`bindings/js/`](https://github.com/wehhew/latticelog/tree/main/bindings/js) · [4 Production Templates](https://github.com/wehhew/latticelog/tree/main/bindings/js/templates) | Zero-runtime-dependency ESM package (`npm install @latticelog/core`; `0.3.0`, wrapping `wehhew/latticelog@0.3.0`; Node `>= 20.19` sync `require` + Bun/Deno/Workers/Browser) over the 23-export MoonBit bridge (`moonc v1.0.0-rc3`): sync JS ESM default, tree-shakable Wasm-GC subpath (`@latticelog/core/wasm`), zero-import universal linear Wasm subpath (`@latticelog/core/wasm-linear`, `imports: []`, `~224.7 KB` gz9 for Cloudflare Workers / Safari / Node 20–22), pure-JS `@latticelog/core/proof` & OASIS `@latticelog/core/sarif`, plus 4 runnable templates (GitHub Action SBOM + SARIF, dual-engine Edge RBAC, Agent Tool Guard, and `.ts`/`.js` AST architecture + taint audit + SARIF). |
| **CLI, In-Process LSP & VS Code Extension** | [`tools/cli/`](https://github.com/wehhew/latticelog/tree/main/tools/cli) · [`tools/lsp/`](https://github.com/wehhew/latticelog/tree/main/tools/lsp) · [`editors/vscode/`](https://github.com/wehhew/latticelog/tree/main/editors/vscode) | Standalone zero-third-party-dep MoonBit CLI (`check`, `eval`, `test`, `explain`, `gen` for MoonBit/TS, `serve-jsonl`) with 4-platform native binaries (`linux-x64`, `linux-arm64`, `darwin-arm64`, `win32-x64`), plus a zero-dep in-process JSON-RPC 2.0 LSP (`@latticelog/lsp`) and VS Code / Open VSX extension (`.vsix` `188.9 KB`, 0 `node_modules`) providing live `E001–E019` diagnostics, UTF-16 spans, hover, completion, go-to-definition, and token-safe quick-fixes. |
| **Offline K8s YAML RBAC Auditor (with `moonmark`)** | [Live Web Demo](https://wehhew.github.io/latticelog/k8s-audit/?lang=en) · [`examples/k8s_yaml_audit/`](https://github.com/wehhew/latticelog/tree/main/examples/k8s_yaml_audit) · [`yuxuan-fan/moonmark`](https://github.com/yuxuan-fan/moonmark) | Pure MoonBit zero-Python offline Kubernetes YAML RBAC auditor (CLI + browser workbench at `/k8s-audit/`) combining `yuxuan-fan/moonmark@0.36.3` (`src/config` YAML 1.2 `yaml_parse_all`) with `wehhew/latticelog@0.3.0` (`ShredSpec`, `--namespace` scoping, `explain()` SVG Proof DAGs, `fork()` What-If) into a single **`503.9 KB` (`503,892 B`) raw / `196.4 KB` (`196,351 B`) gz9** `wasm-gc --release --strip` binary (`v0.3.0`, `moonc v1.0.0-rc3+59b6157b9`; minified JS ESM fallback `657.5 KB` raw / `172.0 KB` gz9; `datalog/` stays 0 external deps). Verified `0 FP / 0 FN` vs PyYAML across 3 unmodified CNCF manifests (`ingress-nginx` `7/7`, `cert-manager` `33/33`, `argocd` `1.34 MB` / `59` docs `30/30` with `--namespace argocd --exempt argocd/argocd-application-controller` → `30 -> 24`, `wasm-gc == js` byte-identical). |

> **Layering note**: static prefix rules (such as Codex Starlark `prefix_rule`), OS sandboxes, and human/LLM intent review remain necessary layers; `latticelog` fills the missing **deterministic relational multi-hop reasoning** layer in between.

---

## Release `v0.3.0` Highlights & Milestone Status

> **`v0.3.0` is 100% API backward-compatible with `v0.2.x`** (**0 removed public symbols** vs `v0.2.2`: `+19` additive `pub fn`s (`96` → `115`) + `2` new `pub(all)` structs (`DiagnosticReport`, `RelDeclSpan`) on `wehhew/latticelog`; `0` public functions/types added or removed on `wehhew/latticelog/lattice`, with only MoonBit 1.0 `rc3` `pub struct ...` → `type ...` `.mbti` notation updates on opaque structs). See [`CHANGELOG.md`](CHANGELOG.md) for the full verifiable list.
>
> **Migrating from `v0.1.x`?** (introduced in `v0.2.0`, see [`CHANGELOG.md`](CHANGELOG.md)): 5 evolving public enums — **`AggOp`**, **`ColType`**, **`LatticeKind`**, **`ShredStep`**, and **`ShredExpr`** (matching `ErrorKind`) — are marked `#non_exhaustive` so external `match` expressions require a `_ => ...` fallback arm. **`Value` (9 variants) and `JsonIntEncoding` remain exhaustive.**

| Stage | Scope | Status |
| :--- | :--- | :---: |
| **Stages 1–6 (`v0.1.0`)** | Standalone `datalog/lattice` (9 lifted lattices + law verifiers), 32-bit `ValId`/`ValTable`, runtime DSL + two-pass `E006` checker, clean-room `RefOracle` + VbC/`queryFuzz`, SoA `Table` + `FlatHashIndex` + `EpochWindow` semi-naive kernel, `RowView`/`FromRow`, 6 Wasm32 hard budgets, `ProofArena` + `explain()` JSON DAG, RFC 8259 exact `Int64` JSON bridge (`ShredSpec` + 4-table `load_json_doc`), T01–T15 & bilingual docs | **Done** |
| **Stages 7A–7B (`v0.1.1`)** | `Table::remove_tid` cross-page shrink, `E006:` prefix dedup, modular file split, `Show for Value`, `validate_program_with`, zero-alloc `explain_json[_str]` / `retract_key_json[_str]`, full deep-copy `Engine::fork()`, and Dogfooding CI gate `self-audit-dogfood` | **Done** |
| **Stage 8 (`v0.2.0` Optimizer)** | `PlanOp::DedupCut` (skewed Hub deduplication: **4.8×–7.8×** on `B2b`), `PlanOp::ProbeIntersectMin` (dynamic short-bucket 2-way intersection via `bucket_counts`), per-page `ZoneMap` min/max skipping on `ScanFull`, and `pk_slots` 25% shrink hysteresis | **Done** |
| **Stage 9 (`v0.2.0` Narrowing)** | `WideningLattice::narrow`, `Interval::{meet, narrow, widen_with_thresholds, narrow_with_thresholds, le, ge, lt, gt}`, `widen_thresholds` & bounded `narrow_iterations`, 6 Interval DSL built-ins (`iv_meet`/`iv_join`/`iv_{le,ge,lt,gt}`), 6th `Narrowed` proof node | **Done** |
| **Stage 10 (`v0.2.0` DSL/API v2)** | `ShredExpr::Coalesce` (`Found \| BranchMiss \| SkipRule`), `#non_exhaustive` SemVer hardening, 11 new built-ins (**51 total**: `is_subset` + pure-ASCII string/conversion ops), 2 new aggregates (**6 total**: `count_distinct`, `collect_set`) | **Done** |
| **Stage 11 & Hardening (`v0.2.0`)** | 64-bit Soufflé 2.5 dual-text differential CI (`souffle-diff`), isolated `--target-dir` mutation suite (`verify_mutations.py`), VS Code `.dl` TextMate grammar (`editors/vscode/`), plus full F1–F8 falsification hardening (exponential `Set` DAG cap, `safe_json_string`, `Float` JSON round-trip, mixed-SCC narrowing, `E006` `Flat<Any>` guard) | **Done** |
| **Slimming & Verification v2 (`v0.2.1`–`v0.2.2`)** | 3-wave generic & kernel slimming, closure-free Pratt parser, deterministic unknown-key JSON errors, reproducible Wasm probe (`scripts/measure_wasm_size.py`), pure-Python Lattice Oracle + Proof DAG verifier (`lattice-diff` CI), 180-step 4-target state-machine fuzzer, **20/20 `KILLED`** mutations, and **`Apache-2.0`** license restoration | **Done** |
| **Performance, Safety, Z3 Proofs & Ecosystem (`v0.3.0`)** | Eval unboxing & `BuiltinOp` (**9.88×–20.49×** `BK3`), provenance-safe `DedupCut` (**35×–49×** `BK2d`), `SparseIntSet` DAG export & `EdbStore` Knuth-R (**42×–104×** retract), `max_join_steps` CPU DoS guard, fork-safe `compact_values()`, epoch rank-compression, O(1) `query_key`/`contains_key`/`count_rows` & atomic `add_facts`, blocking Linux `moon prove` (**41** Z3 lemmas), `@rule("id")` & multi-diagnostic `validate_program_diagnostics`, `@latticelog/core/sarif`, zero-import universal linear Wasm (`@latticelog/core/wasm-linear`), standalone `tools/cli/`, and zero-dep in-process LSP + VS Code `.vsix` | **Done** |

---

## Quick Start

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

---

## Measured Cross-Target Benchmarks (B1–B7) & Wasm Size

Measured on **`v0.2.0`** (`9b7b169`) with `moon bench --release` on **Intel Core i5-12500H, Windows 11, `moonc v1.0.0-rc1+3c0520448`**:

| Benchmark | Workload | `wasm-gc` | `js` | `wasm` | `native` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **B1a / B1b** | 35-node cyclic SSSP: Semi-Naive `Engine` vs Naive `RefOracle` | **1.23 ms** vs 76.95 ms (**62.6×**) | **1.69 ms** vs 135.44 ms (**80.1×**) | **3.08 ms** vs 269.27 ms (**87.4×**) | **3.29 ms** vs 271.48 ms (**82.5×**) |
| **B2a** | 80-node cyclic Transitive Closure (6,400 facts) | **1.71 ms** | **2.43 ms** | **3.33 ms** | **3.26 ms** |
| **B2b** | Skewed Hub Andersen 3-way pointer analysis (500 objs, `DedupCut`) | **7.35 ms** | **10.99 ms** | **16.60 ms** | **10.97 ms** |
| **B3a** | 50-var `Interval` widening convergence (`widen_delay=3`) | **141.67 µs** | **319.76 µs** | **556.31 µs** | **512.55 µs** |
| **B3b-1 / 2 / 3** | 50-node 2-stratum SSSP: cold / inc shortcut / upper-stratum skip | 1.07 ms / 909 µs / **39.5 µs** | 1.87 ms / 1.20 ms / **52.0 µs** | 2.54 ms / 1.56 ms / **60.3 µs** | 2.84 ms / 1.85 ms / **29.6 µs** |
| **B4-off / on / explain** | 40-node SSSP + `SetUnion` (`prov=false` / `true` / 8-hop `explain`) | 694 µs / 976 µs / **7.31 µs** | 1.05 ms / 1.77 ms / **15.4 µs** | 1.64 ms / 2.29 ms / **24.3 µs** | 1.81 ms / 2.61 ms / **27.5 µs** |
| **B5-shred** | 200-component CycloneDX SBOM `load_json_str_shred` + fixpoint | **376.84 µs** | **696.21 µs** | **1.12 ms** | **968.14 µs** |
| **B5-rowview / typed** | 1,000-row mixed `Int32`/`Int64`: `RowView` vs JSON `query_typed` | **87.3 µs** vs 419 µs (**4.8×**) | **129 µs** vs 956 µs (**7.4×**) | **234 µs** vs 1.30 ms (**5.6×**) | **325 µs** vs 1.36 ms (**4.2×**) |
| **B7-widen / narrow / thresh** | 50-var guarded `Interval`: widen-only / `narrow=4` / thresholds + `narrow=4` | **181 µs** / **244 µs** / **304 µs** | **460 µs** / **623 µs** / **791 µs** | **724 µs** / **960 µs** / **1.24 ms** | **682 µs** / **910 µs** / **1.20 ms** |

> **Note on widening & incrementality**: non-widening strata perform true semi-naive incremental propagation and skip unaffected lower strata (`B3b-3`: **27×–96×** vs cold). Widenable recursive strata (`Interval` or custom `widen`) force stratum recomputation on upstream edits so `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` remains exact.

**Release Wasm binary size** (measured on **`v0.3.0`** via `python3 scripts/measure_wasm_size.py` with **`moonc v1.0.0-rc3+59b6157b9`** on Linux `zlib 1.3.1`, decimal KB where `1 KB = 1,000 B`, bare-engine probe exercising the full public API with 0 `BigInt`/`quickcheck` leakage; raw `.wasm` bytes are OS-independent while `gzip` level-9 sizes vary slightly by host `zlib` build):
- `wasm-gc --release --strip`: **474.8 KB raw / 182.4 KB gz9**; without `Int64::from_json` (`no_i64_fromjson`): **465.2 KB raw / 178.8 KB gz9**
- `wasm --release --strip`: **491.1 KB raw / 202.7 KB gz9**; without `Int64::from_json` (`no_i64_fromjson`): **482.5 KB raw / 199.6 KB gz9**

### Operational Boundaries & Best Practices

1. **What-If branching vs. long-lived streaming memory**: use **`Engine::fork()`** for transient speculative What-If simulations without mutating the base engine; in long-lived streaming services that churn unique strings/sets across many `clear_derived()` cycles, call **`Engine::reset()`** periodically to reclaim monotonic `ValTable` pools (normal non-aborted `clear_derived()` preserves `ValTable` so escaped `RowView` snapshots stay valid).
2. **UTF-16 lone surrogates on JSON export**: JSON exports (`query_json`, `query_typed`, `explain`) automatically replace unpaired UTF-16 surrogates with `U+FFFD` so `.stringify()` never panics across all 4 targets; use **`RowView::get_str`** or **`Engine::query`** when lossless raw lone surrogates are required.
3. **Fail-fast runtime errors vs. `E006` confluence**: `E006` guarantees evaluation-order confluence over the **error-free value domain** (and statically blocks same-SCC `Flat<Any>` in `flat_add`/`flat_sub`/`flat_mul`); runtime faults such as `BoolOr` short-circuit `v || (1 / 0 == 0)` (`E010`) or `Min<Int>` boundary `INT64_MAX + 1` (`E011`) remain intentionally fail-fast and lock the engine (`aborted`) for clean recovery.

---

## Comparison with Existing MoonBit Datalog Packages

As of December 2026 on `mooncakes.io`, `wehhew/latticelog` is the first general-purpose **Lattice Datalog** engine in MoonBit (supporting Flix/Ascent-style lifted lattices, threshold widening & bounded narrowing, E006 monotonicity stratification, Why-Provenance DAGs, and 4-target deterministic compilation):

| Capability | `wehhew/latticelog` | `haol-05/moondatalog` | `icyaaaww/moondelta` |
| :--- | :--- | :--- | :--- |
| **Core model** | General **Lattice Datalog** (9 built-in lifted lattices + custom `LatticeOps` + threshold widening & bounded narrowing) | Classic batch Datalog (sets only, no lattices) | Positive Datalog over string tuples |
| **Language & checking** | Runtime DSL + `^~~~` diagnostics, E006 monotonicity stratification, stratified `not`, acyclic `let`, `agg` (`count`/`count_distinct`/`sum`/`min`/`max`/`collect_set`), 51 builtins, VS Code `.dl` grammar | Stratified `not`, basic arithmetic, `count`/`sum`/`min`/`max`/`avg`, `moon prove` helpers | Programmatic API (no DSL, `not`, arithmetic, `agg`, or dynamic rule updates) |
| **Incremental & deletion** | Semi-naive incremental `add_fact` (non-widening strata) + `Engine::fork()` isolation; affected-stratum transitive recomputation on `retract` and widening strata | Full batch recomputation | Fine-grained **DRed** (Delete-and-Rederive) for positive Datalog deletions |
| **Provenance & data bridge** | Flat JSON Why-Provenance DAG (6 node kinds incl. `Narrowed`, Mark-and-Compact GC), zero-JSON `RowView`/`FromRow`, lossless RFC 8259 JSON (`ShredSpec` + `Coalesce`, `load_json_doc`) | None | None |
| **Targets & dependencies** | All 4 targets (`wasm-gc` / `wasm` / `js` / `native`, Linux + Windows 4-target CI), zero third-party deps, 64-bit Soufflé + pure-Python Lattice Oracle differential CI | `wasm` preferred, depends on `moonbitlang/x` | `wasm-gc` |

> **Scope note**: for pure positive-Datalog fine-grained single-fact deletion, `icyaaaww/moondelta` implements dedicated DRed. `latticelog` `v0.3.x` deliberately uses affected-stratum transitive recomputation on `retract` and widenable strata to preserve exact semantics across lattice widening/narrowing, stratified negation, and aggregation; lattice-aware DRed is not included in `v0.3.0` and remains deferred to `v1.1+` gated by real workload profiles.

---

## Workspace Layout

```text
.
├── moon.work                         # Multi-module MoonBit workspace (`./datalog`, `./test`)
├── AGENTS.md                         # Repository maintenance invariants & handbook routing
├── CHANGELOG.md                      # Versioned release notes & breaking changes
├── agent-docs/                       # 6 module-level engineering handbooks (`01..06`)
├── bindings/js/                      # Standalone zero-dep npm package `@latticelog/core` (bridge + SDK + 4 templates)
├── datalog/                          # `wehhew/latticelog` publishable module (zero third-party deps)
│   ├── moon.mod / moon.pkg / LICENSE / README.md
│   ├── lattice/                      # Standalone `wehhew/latticelog/lattice` subpackage
│   │   ├── README.md / trait.mbt / builtins.mbt / laws.mbt / laws.mbtp / extends.mbt
│   ├── error.mbt / arith.mbt / config.mbt / value.mbt / value_ops.mbt / row_view.mbt
│   ├── ast.mbt / lexer.mbt / parser.mbt / builtins.mbt / check_types.mbt / e006.mbt / check.mbt
│   ├── table.mbt / index.mbt / plan.mbt / eval.mbt / engine.mbt / ingest.mbt / narrow.mbt / exec.mbt
│   ├── provenance.mbt / json_codec.mbt / json_rows.mbt / json_shred.mbt / lib.mbt / extends.mbt
│   ├── pkg.generated.mbti            # Frozen public ABI
│   └── *_wbtest.mbt                  # Whitebox ValTable, RefOracle, VbC, Stage 4–10 parity, B1 bench
├── docs/                             # 8 bilingual topic guides (`docs/01..08` + `docs/zh/`)
├── editors/vscode/                   # VS Code TextMate syntax highlighting for `.dl` files
├── playground/                       # Standalone browser Offline SBOM Auditor & Lattice Datalog Playground
├── test/                             # Blackbox public-API test & benchmark suite (`wehhew/latticelog_test`)
│   ├── lattice_test.mbt / frontend_test.mbt / engine_test.mbt / stage5_test.mbt
│   ├── stage7b_test.mbt / stage8_test.mbt / stage9_test.mbt / stage10_test.mbt
│   ├── hardening_test.mbt / state_machine_fuzz_test.mbt / v030_prep_test.mbt
│   ├── scenarios_test.mbt            # T01–T15 canonical killer scenarios cookbook
│   └── bench_test.mbt / v030_prep_bench_test.mbt # B2–B7 & incremental retract release benchmarks
├── tools/ci_audit/                   # Self-hosted Dogfooding CI audit (`self-audit-dogfood`)
├── tools/souffle_diff/               # Isolated CLI bridge for Soufflé & Python Lattice Oracle CI
├── tools/analysis_kit/               # Standalone static-analysis rule templates (taint, constants, intervals)
├── tools/codegen/                    # Deterministic MoonBit `FromRow` struct & typed wrapper generator
├── tests/                            # Python unit tests (111 tests: SQLite CTE, Soufflé IR, Lattice Oracle, mutations, SDK, Playground, docs, CI)
├── scripts/                          # Hygiene, version sync, self-audit, diff oracles, 20-mutant runner, Playground & npm builders, doc codeblocks, Wasm probe, docs builder
└── .github/workflows/                # Linux/Windows 4-target CI, JS SDK, Soufflé & Lattice diff, dogfood audit, PR governance, docs Pages
```

---

## Verification

```bash
# Strict 0-warning check across workspace & standalone tools + publish manifest dry-run
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check --deny-warn
moon check --package-path test --deny-warn
moon -C tools/ci_audit check --target js --deny-warn
moon -C tools/souffle_diff check --target js --deny-warn
moon -C tools/analysis_kit check --target wasm-gc --deny-warn
moon -C tools/codegen check --target wasm-gc --deny-warn
moon -C datalog package --list

# 4-target full test suite (191 workspace tests: 98 datalog + 93 test/, × 4 targets)
# + standalone tools (36 own tests: ci_audit 12, souffle_diff 3, analysis_kit 11, codegen 10; each + 98 shared datalog wbtests = 227 unique MoonBit tests)
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native
moon -C tools/ci_audit test --target js
moon -C tools/souffle_diff test --target js
moon -C tools/analysis_kit test --target wasm-gc
moon -C tools/codegen test --target wasm-gc

# 4-target release benchmarks (B1-B7)
moon bench --release --target wasm-gc
moon bench --release --target js
moon bench --release --target wasm
moon bench --release --target native

# Playground (37/37 dual-backend smoke), @latticelog/core (16 JS SDK + 8 template tests + pack verify), live doc codeblocks (36 blocks)
node scripts/build_playground.mjs --smoke
node scripts/build_npm_core.mjs --test --require-wasm --templates --verify-pack
python3 scripts/check_doc_codeblocks.py

# Self-audit dogfooding + pure-Python Lattice Oracle + 20-mutant check + Wasm probe + Python suite (111 tests) + version sync & hygiene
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

## License

Licensed under the **Apache License 2.0** (see [`LICENSE`](LICENSE)).
