# 引擎内部原理、Wasm32 内存预算与故障恢复

本手册带你打开 `wehhew/latticelog` 的引擎盖：看清一条规则如何从文本跑成结果、底层数据结构如何做到**零引用计数环（零 Perceus RC 循环）**与**四端完全一致**（`wasm-gc` / `wasm` / `js` / `native`），如何按需调优 **6 项 Wasm32 硬预算**，以及遇到运行期故障时怎么安全解锁恢复。

---

## 1. 一张图看懂执行管线

```mermaid
flowchart TD
  A["DSL 源码 (StringView)"] --> B["词法与无闭包 Pratt 深度受限解析器 (MAX_PARSE_DEPTH = 256)"]
  B --> C["两遍类型与 E006 检查器 (类型统一 + Tarjan SCC + ValTone)"]
  C --> D["线性 PlanOp 编译器 (IndexRegistry + Delta 优先 + 两级守卫)"]
  D --> E["EpochWindow 半朴素执行核 (轮次屏障 StagedTable + LazyGroupCache)"]
  E --> F["统一列式 SoA Table (PagedU32 / PagedI32 + pk_slots + EdbStore)"]
  E --> G["FlatHashIndex 扁平索引 (buckets + next_tid, val_version 追踪)"]
  E --> H["ValTable 常量池 (32 位 ValId + 6 类去重池)"]
  E --> I["ProofArena 证据池 (只追加 Int32 图 + 标记压缩回收 GC)"]
```

- **零第三方依赖**：纯 MoonBit 1.0 实现（仅依赖 `moonbitlang/core`），Release 产物不含 `BigInt` 或测试/quickcheck 代码泄露（`v0.2.2`，`python3 scripts/measure_wasm_size.py`，`moonc v1.0.0-rc3`，十进制 `1 KB = 1,000 B`，Linux `zlib 1.3.1`：`wasm-gc --release --strip`：**473.5 KB raw / 181.8 KB gz9**；`wasm --release --strip`：**482.6 KB raw / 199.4 KB gz9**，gz9 体积较 `rc2` 下降 `-19.4%`）。
- **零引用计数循环（Zero Perceus RC Cycles）**：所有内部图结构（`ValTable`、`Table`、`FlatHashIndex`、`ProofArena`）全部用紧凑的 `UInt32` / `Int32` 数组下标互指，绝不构造循环堆指针，在引用计数目标（`wasm` / `native`）上天然零内存泄漏。

---

## 2. 核心数据结构与工程设计

### 统一 32 位值编号（`ValId` 与 `ValTable`）

引擎不给每个数字、字符串或集合单独装箱成堆对象，而是统一编成一个 **32 位整数编号 `ValId(UInt32)`**：

- **常用小整数直接塞进编号里**，零堆分配。
- **长字符串、大整数、浮点数、集合、区间去重只存一份**（Hash-Consing），放在 `ValTable` 的扁平池里。
- 同一个 `ValTable` 中，两个值相等当且仅当它们的 `ValId` 按位完全一致——**比较相等就是一次 `UInt32` 整数对比（`a == b`）**。

高 3 位 `[31:29]` 存类型标签，低 29 位 `[28:0]` 存内联载荷或池下标（`MAX_POOL_IDX = 536_870_911`）：

| 标签 | 名称 | 载荷 / 底层去重池 | Arena 预算计费 |
| :-: | :--- | :--- | :--- |
| `0` | `TAG_INLINE_INT` | 29 位补码有符号 `Int64`，覆盖 `[-2^28, 2^28 - 1]`（`[-268_435_456, 268_435_455]`） | **0 单元**（零堆分配） |
| `1` | `TAG_SPECIAL` | 立即常量：`0=false`、`1=true`、`2=val_bottom`（内部用）、`3=val_top`、`4=val_interval_empty`、`5=val_skip`（内部 `Skip` 哨兵，禁止入库） | **0 单元** |
| `2` | `TAG_STR` | 去重 UTF-16 `strings: Array[String]`（命中 `StringView` 时零分配查找） | `1` 单元 + `2 * utf16_len` 字节 |
| `3` | `TAG_BIG_INT` | 超出 `[-2^28, 2^28 - 1]` 的大 `Int64` 池 | `2` 单元 |
| `4` | `TAG_FLOAT` | 规范有限 `Double` 池（`-0.0 -> +0.0`，按 `UInt64` 位模式去重；拒绝 `NaN`/`±Inf`） | `2` 单元 |
| `5` | `TAG_SET` | CSR 扁平数组池（`set_elems: Array[ValId]`、`set_offsets: Array[Int32]`，0 号槽固定为 `set[]`） | `len + 1` 单元 |
| `6` | `TAG_INTERVAL` | 并行扁平池（`iv_lo`、`iv_hi`、`iv_flags` 无穷标志位，0 号槽固定为 `[-inf, +inf]`） | `3` 单元 |
| `7` | `TAG_EXT` | 自定义值（`tag: Int32`、`payload: Bytes`） | `payload.len / 4 + 2` 单元 |

- **四端完全确定性**：所有开放寻址哈希表都用固定种子 32 位混合器（`HASH_SEED = 0x811C_9DC5U`）对 UTF-16 码元做哈希（`hash_str_utf16`）；所有对外可见顺序（`query`、`query_json`、`EachEntry`、`load_json_doc`、`Float` 的 `agg sum` 左折叠）统一按 `String::lexical_compare` 和规范 `semantic_compare` 排序。
- **不踩 Wasm 陷阱的受检算术**：`Int64` 算术显式检查溢出（含 `MIN_VALUE / -1` 与 `MIN_VALUE % -1`）；`to_int` 在截断 `Double` 前先验 `[-2^63, 2^63)`；`Interval` 乘法用 `UInt64` 外扩饱和（且 `0 * ±inf = 0`）；`Int` 的 `agg sum` 用精确 128 位补码累加器（`Int128Acc`，零 `BigInt` 依赖）。

### 按列分页存数据（统一列式 SoA `Table`）

`rel` 普通表和 `lat` 格表共用同一套**按列分页存储**（Structure-of-Arrays，`rel` 有 `key_arity` 列，`lat` 有 `key_arity + 1` 列，最后一列 `cols[key_arity]` 放格值）：

- **小表省内存，大表零拷贝扩容（`PagedU32` / `PagedI32`）**：第 0 页按 `0 -> 16 -> 64 -> 256 -> 1024` 槽阶梯增长，小表起手只占 16 槽，不白白浪费 4 KB；后续每页固定 `1024` 槽（`4 KB`），通过 `tid >> 10` 和 `tid & 1023` 直接定位，扩容时绝不搬迁旧页。
- **按需分配元数据列**：`epochs: PagedI32` 始终存在，记录每行最后变更的版本号；`upgrades: PagedI32` **仅**为可加宽格（`Interval` 或带 `widen` 的自定义格）分配；`proofs: PagedI32` **仅**在 `enable_provenance=true` 时分配。
- **0 主键表零槽快路径**：无主键开关表（`rel HasLeak().`、`lat Alert(; f: BoolOr).`）分配 **0** 个 `pk_slots`，直接靠 `tbl.len` 在 O(1) 判断存在性。
- **纯输入表与混合表（`EdbStore`）**：从不被规则头写入的纯 EDB `rel` 表不保留多余 `EdbStore`（`edb == None`），删除时原地执行 Knuth Algorithm R 后移 + 末尾交换 + 25% 迟滞 `pk_slots` 收缩（仅在 `len <= cap / 4` 时减半、`len == 0` 时清空，杜绝 50% 临界震荡重哈希）；既有外部输入又有规则推导的混合 `rel` 表以及所有 `lat` 表，则维护一份去重 `EdbStore`，保证 `clear_derived()` 和局部重算总能准确还原原始输入。
- **分页级 Min/Max 区域摘要（Zone Map，`v0.2.0`）**：对 `Int` 与 `Float` 列，每个 1024 槽数据页按需维护 `(min, max, valid)` 极值摘要（非数值列零内存开销；在插入、`remove_tid` 搬移、`overwrite_lat_val` 原位覆写与清表时同步维护/标脏），让带 `<`/`<=`/`>`/`>=` 范围过滤的 `ScanFull` 在 O(1) 内跳过整页不交数据。

### 扁平数组索引（`FlatHashIndex`）与跨层新鲜度

二级索引采用**扁平数组结构**（`buckets: FixedArray[Int32]` + `next_tid: PagedI32`，并在需要 `ProbeIntersectMin` 时按需维护 `bucket_counts: FixedArray[Int32]` 以 O(1) 估算桶长），没有任何额外的桶数组堆对象。`IndexRegistry` 按 `(rel_id, sorted_cols)` 复用索引（跳过 0 主键表和已由 `pk_slots` 覆盖的全主键查询），支持按需懒建：

- **纯主键列索引**（`includes_val_col == false`）：懒建且增量补齐，每次只给新增行 `[indexed_rows ..< tbl.len)` 补建索引。
- **含格值列索引**（`includes_val_col == true`）：比对 `built_val_version` 与 `Table.val_version`（每次插入、格值覆写、删除或清空都会递增），过期时整洁重建。
- **递归环内严禁建格值索引**：在格值会原地升级的活跃递归环（SCC）内部禁止对格值列建二级索引（`allow_val_col = atom_stratum < rule_stratum && sch.lattice is Some(_)`），只对已经冻结的低层表（含 `NegAtom` 探测）启用。

### 按版本号时间窗增量扫（`EpochWindow`）、线性 `PlanOp`、安全守卫排序与证据池 GC

- **按版本号时间窗只扫本轮新数据（`EpochWindow` 半开区间 `(lo_excl, hi_incl]`）**：引擎用同一条版本窗谓词 `ep > lo_excl && ep <= hi_incl`，统一驱动冷启动、增量第 1 轮以及递归第 2+ 轮：

| 执行阶段 | `old_win` | `delta_win` | `total_win` | 激活分支 |
| :--- | :--- | :--- | :--- | :--- |
| **第 1 轮**（冷启动 `seen=0` 或增量 `seen=last_seen_epoch`） | `(0, seen]` | `(seen, frozen_limit]` | `(0, frozen_limit]` | 仅执行满足 `max_epoch > lo_excl` 的分支 |
| **第 2+ 轮**（递归环提交 `prev_delta_ep` 之后） | `(0, prev_delta_ep - 1]` | `(prev_delta_ep - 1, prev_delta_ep]`（`use_delta_tids=true`） | `(0, prev_delta_ep]` | 仅执行 `drive_in_stratum == true` 分支；直接遍历 `tbl.delta_tids` |

  每条规则为每个正前提原子编译一个 `CompiledBranch`（按规范 AST 顺序先分配 `Old` / `Delta` / `Total` 角色，**之后**再做 Delta 优先的贪心连接重排，彻底杜绝重复推导）。已初始化的分层若在第 1 轮没有任何激活分支，整层直接 O(1) 跳过。
- **11 指令线性执行器（`PlanOp`）**：规则编译成 11 条平坦指令（`ScanFull`、`ProbePk`、`ProbeIndex`、`ProbeIntersectMin`、`DedupCut`、`NegCheck`、`Filter`、`EvalLet`、`CheckLetEq`、`Agg`、`EmitHead`）。非循环指令在平直 `while` 循环里执行，只在循环扫描（`ScanFull`/`ProbeIndex`/`ProbeIntersectMin`）处递归，把 Wasm32 调用栈深度牢牢锁在循环正原子个数以内。`DedupCut` 结合编译期后向活跃变量分析，在严格满足三条健全性铁律时（不影响格头变量、子树不含 `agg`、子树静态无运行期错误；在 `enable_provenance=true` 下同样安全启用并保持 `explain()` 见证 DAG 比特一致）对扇出子查询去重；`ProbeIntersectMin` 则对共享单一未绑定变量的双路探测动态选短桶驱动，同时严格校验两侧 `EpochWindow`。
- **安全条件永远跑在危险算术前面（两级 `can_error` 守卫调度）**：连接规划阶段只把经静态类型证明无错、无 `Skip`、零分配的项（`NegAtom`、保证返回布尔的 `Filter`、无错 `CheckLetEq` 以及后续连接用到的 L1 `EvalLet` 别名）提前下推到连接之间——严格排除 `Flat`/`Any`/`TopLit`/`Custom` 操作数且绝不越过前置可错项；连接之后先按 **Tier 0** 跑完所有无错项（`!plan_item_can_error`，含 `agg count()`），再按源码原序用 **Tier 1** 跑可能报错的操作（`/`、`%`、`+`、`-`、`*`、`sum`/`min`/`max`、自定义函数）——所以 `d != 0` 永远能挡在 `100 / d` 前面。
- **证据池自动回收整理与 `O(|SubDAG|)` 导出（`ProofArena` 节点级有界 Mark-and-Compact GC）**：读取任何 `Table.proofs` / `StagedTable.proofs` 编号之前，都会先调用 `ensure_proof_capacity(need, extra_staged)`。每个分层通过单调 `ProofArena.total_allocated` 记录本层分配的节点数上界（`StratumState.proof_alloc_bound`），重算时将失效节点上界汇入 `dead_hint`，使大型证据池（`> 4096` 节点）不再因单次局部重算就触发全池压缩，仅在容量吃紧或满足 `len >= next_gc_at`（初始阈值 `PROOF_GC_MIN_THRESHOLD = 65_536`，之后按 `2 * live` 调整）且 `dead_hint > len / 2` 时运行保序 Mark-and-Compact（直接跳过未变动的活跃前缀 `[0 ..< first_dead)` 并在原地向前紧缩 `dst <= old`，始终维持 `0 <= child < parent`）；`explain()` 使用双稀疏整数集，单节点导出复杂度为 `O(|SubDAG|)` 而非 `O(|ProofArena|)`。

---

## 3. 7 项 Wasm32 硬预算与调优指南

在浏览器或边缘节点跑不可信策略时，一个写错的规则就可能把内存或 CPU 打爆。`latticelog` 通过 `EngineConfig::new(...)` 与 `EngineConfig::with_max_join_steps(...)` 提供 **7 项硬预算**（传入负数自动钳位到 `0`，其中 `max_join_steps = 0L` 表示不限），触顶时干净中止并抛出 `ErrorKind::ResourceLimitExceeded`（`E017`），精准点名哪项超标：

| `EngineConfig` 字段 / 构造器 | 默认值 | 管控对象 | 默认值估算 Wasm32 内存 / CPU | `RunStats` 观测指标 |
| :--- | ---: | :--- | :--- | :--- |
| `max_iterations` | `10_000` | 单次 `run()` 跨所有分层的总迭代轮数 | CPU / 延迟上限 | `stats.iterations()` |
| `max_join_steps`（`with_max_join_steps`） | `50_000_000L` | 单次 `run()` 内层连接/探测/扫描/否定/聚合步数上限（`0L` 不限） | CPU DoS 防护 | `stats.join_steps()` |
| `max_facts` | `1_000_000` | 所有 `rel` 与 `lat` 表的活跃去重主键总数 | 随 `arena_cells` 联动 | `stats.total_facts()` |
| `max_arena_cells` | `4_000_000` | `ValTable` 常量池、SoA `Table` 数据页与 `EdbStore` 共享总单元上限 | 约 16–32 MB（4–8 B/单元） | `stats.arena_cells()` |
| `max_index_entries` | `4_000_000` | `pk_slots` 与二级 `FlatHashIndex` 的 `buckets` + `next_tid` 总槽数 | 约 16 MB（4 B/槽） | `stats.index_entries()` |
| `max_string_bytes` | `32_000_000` | 去重字符串池占用的 UTF-16 总字节数（`2 * utf16_len`） | 32 MB | `stats.string_bytes()` |
| `max_proof_nodes` | `1_000_000` | `ProofArena` 活跃节点上限（触顶前会自动触发压缩回收） | 关闭时 0 B；开启约 32–48 MB | `stats.proof_nodes()` |

其他常用 `EngineConfig` 与 `RunStats` 项：
- `widen_delay`（默认 **`3`**）：递归层内单个主键在触发 `widen(old, joined)` 前允许的升级次数（实际触发次数见 `stats.widening_applied()`）。
- `widen_thresholds`（默认 **`[]`**）与 `narrow_iterations`（默认 **`0`**）：用于内置 `Interval` 的有序阈值加宽地标与有界下降窄化步数（实际窄化收紧次数见 `stats.narrowing_applied()`）。
- `enable_provenance`（默认 **`false`**）：控制是否启用 `ProofArena` 溯源记录。
- `stats.strata_evaluated()`：最近一次 `run()` 实际计算的分层数（不含 O(1) 跳过的层）。
- **Epoch 溢出防护**：内部 `Int32` 版本号在逼近 `Int32::max_value()` 时于静止边界自动将活跃版本号秩压缩至 `1..K`（单次 `run()` 内耗尽则抛出 `E017` `max_epoch`）。

### 爆预算排查速查表

| 触发的预算（`E017`） | 常见元凶 | 建议修复方式 |
| :--- | :--- | :--- |
| `max_iterations` | `Min<Int>` 出现负权环、无上界计数器（`x + 1`），或超长合法链（`> 10_000` 跳） | 改用 `Interval` 加宽或加上界过滤；确属合法长链再调高 `max_iterations` |
| `max_join_steps` | 高扇出中间连接探测被过滤或去重，导致大量无效扫描但未产生新事实 | 收紧连接键与前置过滤，检查 `explain_plan().indexes`，或通过 `with_max_join_steps(...)` 调整（`0L` 不限） |
| `max_facts` | 忘写关联变量导致意外笛卡尔积，或规则不断生成新主键 | 查看 `explain_plan().indexes`；补齐连接键或提前过滤 |
| `max_arena_cells` | 宽表列太多、`SetUnion` 集合过大，或长驻引擎未压缩 `ValTable` 历史池 | 轮次间调用 `eng.compact_values()` 回收死值，用 `ShredSpec` 减少列数，或调高 `max_arena_cells` |
| `max_index_entries` | 对大表写了过多不同列组合的查询，建出多张 `FlatHashIndex` | 检查 `explain_plan().indexes`；统一连接键顺序或调高 `max_index_entries` |
| `max_string_bytes` | 递归规则里反复 `str_concat` 拼字符串，或长驻服务字符串周转累积 | 撤回旧事实后调用 `eng.compact_values()`，避免递归内无界拼接，或只抽取所需字段 |
| `max_proof_nodes` | 开启 `enable_provenance=true` 时遇到高扇出 `SetUnion` 或超深推导链 | 热路径/批处理保持 `enable_provenance=false`，审计任务再调高 `max_proof_nodes` |

```moonbit
// 多租户边缘 Wasm32 Worker 的紧凑沙箱配置（约 8–12 MB 内存封顶）
let cfg = @latticelog.EngineConfig::new(
  max_iterations=2_000,
  max_facts=100_000,
  max_arena_cells=500_000,
  max_index_entries=500_000,
  max_string_bytes=4_000_000,
  max_proof_nodes=100_000,
  widen_delay=3,
  enable_provenance=false,
).with_max_join_steps(5_000_000L)
let eng = @latticelog.Engine::new(config=cfg)
// 在 `run()` 后或任意时刻通过 `eng.stats()` 查看实时遥测：
let st = eng.stats()
let _ = (
  st.total_facts(),
  st.arena_cells(),
  st.index_entries(),
  st.string_bytes(),
  st.proof_nodes(),
  st.iterations(),
  st.join_steps(),
  st.strata_evaluated(),
  st.widening_applied(),
  st.narrowing_applied(),
)
```

---

## 4. 事务安全与故障恢复手册

### 原子加载与导入（出错不触发安全锁）

所有写入口——`load_program`、`add_fact`、`load_json[_str]_rows`、`load_json[_str]_shred`、`load_json[_str]_doc`——在改动任何表或结构之前，都会先拍 `ValTable::snapshot()`（配 `errdefer rollback_to`），预求值基础事实和自定义格合并，并跑完预算预检：

- 一旦遇到语法错、类型错、E006、JSON 精度错、嵌套超深或超预算：**0 行写入**、**0 张表结构泄露**（含 `load_json_doc`）、`ValTable` 计数精确回退，且 **`eng.is_aborted()` 保持为 `false`**。

### 运行期“安全锁”（`aborted` / `E018`）与标准恢复步骤

每次 `run()` 开始时，引擎会保存一份 `pre_run_snap` 快照并挂上安全锁（`aborted = true`），只有正常收敛结束才会解锁。若计算中途触发任何运行期故障（`DivisionByZero` `E010`、`IntegerOverflow` `E011`、`FloatNonFinite` `E012`、`TypeMismatch` `E004`、`InvalidLatticeResult` `E016`、`ResourceLimitExceeded` `E017`），安全锁保持锁死，**彻底杜绝你读到算了一半的脏数据**：

| `is_aborted() == true` 时仍允许调用 | 被拦截并报错 `EngineAborted`（`E018`） |
| :--- | :--- |
| `is_aborted()`、`stats()`、`explain_plan()`、`retract()`、`retract_key()`、`retract_key_json[_str]()`、`clear_derived()`、`reset()` | `run()`、`query*()`、`explain()`、`explain_json[_str]()`、`fork()`、`compact_values()`、`load_program()`、`add_fact()`、`load_json_*()`、`register_lattice()`、`register_fn()` |

**4 步标准解锁恢复流程**（已在 `T15` 完整验证）：

```moonbit
// 1. 捕获运行期故障并确认进入 aborted 安全锁
let _ = try {
  ignore(eng.run())
} catch {
  _err => () // 例如 DivisionByZero (E010) 或 ResourceLimitExceeded (E017)
}
if eng.is_aborted() {
  // 2. 删掉惹祸的原始输入事实（锁定期间仍可调 `retract` / `retract_key`，
  //    纯只读查找，不会往常量池塞新值）
  ignore(eng.retract("Divisor", [Int(0L)]))
  // 3. 清空推导结果 + 紧缩证据池 + ValTable 回退到 run 前快照 + 解锁
  eng.clear_derived()
  // 4. 基于保留的正常输入和已编译规则干净重跑
  ignore(eng.run())
}
// 备选方案：`eng.reset()` 清空表结构、规则与全部事实并换上全新 `ValTable`，
// 但会保留 `EngineConfig`、自定义格与自定义函数。
```

> **内存生命周期最佳实践（`fork()` vs `compact_values()` vs `clear_derived()` vs `reset()`）**：
> - 做**临时 What-If 推演**（例如模拟豁免某条 CVE 或断开一条故障链路，同时不想污染主引擎）时，推荐使用 **`Engine::fork()`**——它会以亚毫秒级耗时（5.2 万行含证明约 0.5 ms）深拷贝所有可变数据页与池，用完丢弃即自动释放。
> - 在**长驻流式服务**里，如果业务不断灌入并撤回新字符串、`SetUnion` 集合或 `Custom(Bytes)` 载荷，可按水位线（例如观察 `stats.arena_cells()` 或 `stats.string_bytes()`）定期调用 **`Engine::compact_values()`** 原位回收无引用的 `ValTable` 死值，同时完整保留所有活跃表、原始 EDB、已编译规则与 `explain()` 溯源图。`compact_values()` 天生 **fork-safe**（重映射前深拷贝 `CompiledProgram` 与 `ProofNode` 载荷），并通过切换全新 `ValTable` 而非原地覆写旧池避免悬垂；`RowView` 仍建议仅在 `query_rows` 回调内消费（任何逃逸快照都会安全保留旧池直至释放）。仅在需要清空全部模式与数据时才调用 **`Engine::reset()`**。

### 增量更新、可加宽分层与 `retract` 等价性

| 变更操作 | 引擎执行策略 | 语义等价保证 |
| :--- | :--- | :--- |
| 向非加宽层调用 `add_fact` / `load_json_*` | 真正的 `EpochWindow` 半朴素增量传播；未受影响的低层直接 O(1) 跳过（`B3b-3` 比冷启动快 **27×–96×**） | 严格等价；碰到 `not`、`agg` 或非单调读取等跨层依赖时，仅重算受影响的下游闭包 |
| `add_fact` / `load_json_*` 触及可加宽递归层（`Interval` 或带 `widen` 的自定义格） | 自动将该层及其下游传递闭包标记为整层重播与重算 | 保证 `e0 + add_fact -> e1 == fresh(E0 ∪ E1)` 严格批处理等价（因为 Cousot 加宽结果与跨轮到达顺序相关） |
| `retract` / `retract_key` | 标记被修改层及其下游传递闭包重算（`mark_recompute_closure`）；无关的低层和旁支层原封不动 | 跨越加宽、分层否定与聚合仍与从头全新计算完全一致，绝不留脏推导 |

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [因果溯源图（`explain()`）、JSON 桥接与零 JSON 快速读取](04-provenance-json-rowview.md)
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [引擎内部原理、Wasm32 内存预算与故障恢复](06-architecture-and-budgets.md) *（当前页面）*
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [核心包 API 与语法速查（`datalog-reference.md`）](datalog-reference.md)
