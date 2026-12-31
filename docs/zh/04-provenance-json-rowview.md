# 因果溯源图（`explain()`）、JSON 桥接与零 JSON 快速读取

本手册介绍数据进出 `wehhew/latticelog` 的三大边界能力：

1. **因果溯源图（`explain()`，术语叫 Why-Provenance DAG）**——直接问引擎“这条结果怎么算出来的”，返回一张带编号的证据图，一步步追回原始输入和触发的规则。
2. **无损 JSON 桥接（RFC 8259 JSON Fact Bridge）**——支持结构化行导入导出、按规则从嵌套 JSON 里挑字段写表（`ShredSpec`），以及无须提前写结构、把任意 JSON 拆成 4 张通用表（`load_json_str_doc`），完整保住 64 位整数精度，绝不混淆缺键、`null`、`[]` 和 `{}`。
3. **零 JSON 快速读取（`RowView` / `FromRow`）**——不经 JSON 中转、直接按列下标把结果读成 MoonBit 结构体，比走 JSON 快 **4.2×–7.4×**，且天然支持 `Int32` 与 `Int64` 混排。

---

## 1. 因果溯源图（`explain()` / Why-Provenance DAG）

做权限审计、漏洞排障或策略复核时，经常要追问“为什么会得出这条结论”。溯源记录默认**关闭**，需要时通过 `EngineConfig::new(enable_provenance=true)` 按需开启：

- **默认关闭**：表不会分配 `proofs` 页，证据池（`ProofArena`）保持为空（`stats.proof_nodes() == 0`），规则执行零额外开销。
- **开启后**：不动点计算耗时增加约 40%–69%（`B4-off` 对比 `B4-on`：`wasm-gc` 上为 694 µs → 976 µs）；单次冷导出 8 跳 `explain()` 仅需 **7.31 µs**（`wasm-gc`）到 **27.47 µs**（`native`）。

### 调用约定与错误矩阵

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
// 对 `lat` 格表，只传分号 `;` 左侧的主键列，不要传右侧的格值列。
let proof : @json.Json? = eng.explain("Dist", [Str("s"), Str("t")])
// 对 0 主键 `rel`（`rel Alert().`）或 0 主键 `lat`（`lat Alert(; f: BoolOr).`），传空数组 `[]`：
let global_proof : @json.Json? = eng.explain("Alert", [])
```

| 场景条件 | 返回结果 / 错误类型 | 错误码 | 说明 |
| :--- | :--- | :---: | :--- |
| 引擎因运行期故障处于安全锁状态 | `EngineAborted` | `E018` | 先调用 `clear_derived()` 或 `reset()` 解锁。 |
| `enable_provenance=false` | `ProvenanceDisabled` | `E019` | 错误提示会建议开启 `enable_provenance=true`。 |
| 表名未声明 | `UnknownRelation` | `E005` | 附带编辑距离 `<= 2` 的拼写建议（`did you mean ...?`）。 |
| 主键列数不匹配 | `TypeMismatch` | `E004` | 长度必须等于 `key_arity`（不含格值列）。 |
| 主键中包含 `NaN` 或 `±Infinity` | `FloatNonFinite` | `E012` | 校验所有主键槽位，不会污染 `ValTable`。 |
| 活跃表中查无此主键 | `Ok(None)`（`None`） | — | 纯只读查询，不会把陌生值写入内部常量池。 |
| 活跃表中存在该主键 | `Ok(Some(dag))` | — | 平坦、去重的 JSON 证据图（`version: 1`）。 |

### 平坦证据图结构与编号顺序

如果把推导过程展开成嵌套树，多条规则复用同一个中间结果时体积会指数爆炸。因此 `explain()` 返回一张**平坦的带编号证据图**（DAG）：所有可达步骤按升序重新编成 `0 ..< N` 放进 `"nodes"` 字典，`"root"` 指向你要查的那条最终结论。

整个导出过程**纯迭代实现、零递归调用**（已在 2,500 跳长链与 25 层菱形图上验证——把 `2^25` 条树路径压缩为 51 个节点）：

```json
{
  "version": 1,
  "root": 4,
  "nodes": {
    "0": { "...": "..." },
    "4": { "...": "..." }
  }
}
```

- **严格拓扑序**：所有子节点引用（`premises`、`negations`、`inputs`、`prev_node`、`trigger_node`、`prior_node`、`rhs_node`）都严格满足 `0 <= child < parent`。单次从 `0` 扫到 `root` 就能按因果先后渲染或校验整张图。
- **回收无关的确定性**：不管后台 `ProofArena` 跑过多少次标记压缩回收（Mark-and-Compact GC），相同的推导过程总能导出字节级完全一致的 JSON。
- **无损值编码**：`explain()` 里的所有值字段统一用字符串编码 `Int64`（`AsString`），并采用下方第 2 节的 `$` 哨兵格式。

### 全部 6 类证据节点字段规范

`"nodes"` 里的每个节点都有 `"type"` 字段，共 6 种：

| `type` | 精确 JSON 字段 | 含义与可选字段说明 |
| :--- | :--- | :--- |
| `EdbFact` | `type`, `rel`, `key`, `value?`, `epoch` | 外部输入的原始事实（EDB）。`value` **仅**在 `lat` 格表时输出。 |
| `RuleDerivation` | `type`, `rule_id`, `rule_name`, `head`（`{rel, key, value?}`）, `premises`, `negations`, `aggregates` | 单次规则触发。若规则带有可选注解 `@rule("stable_id")`，`rule_name` 原样记录该稳定 ID；未加注解时沿用规则源码切片。无正前提原子时 `premises` 为 `[]`；`head.value` 仅在 `lat` 表头时出现。`aggregates` 每项是 O(1) 摘要：`{"op": "count"\|"count_distinct"\|"sum"\|"min"\|"max"\|"collect_set", "rel": "<name>", "group_key": [...], "matched_count": <int>, "result": <val>}`，不会因聚合 10 万行而把 JSON 撑爆。 |
| `LatticeJoin` | `type`, `rel`, `key`, `value`, `inputs` | 多路来源合并出一个格值（`inputs.length() >= 2`）。同一个 `(rel, key)` 上的多层嵌套合并会沿 `prev_id` 和 `contrib_id` 两条链迭代拍平为单个 `inputs` 数组。 |
| `Widened` | `type`, `rel`, `key`, `prev_node`, `trigger_node`, `prev_value`, `trigger_value`, `joined_value`, `widened_value`, `upgrades_count`, `threshold_k` | **仅**在加宽真正改写了边界时产出（`widened_value != joined_value`）。`trigger_value` 对应 `trigger_node` 的推导值；`joined_value` 为加宽前的 `join(prev_value, trigger_value)`；`threshold_k` 等于 `EngineConfig::widen_delay`。 |
| `Narrowed` | `type`, `rel`, `key`, `prior_node`, `rhs_node`, `prior_value`, `rhs_value`, `narrowed_value`, `step` | **仅**在有界窄化（`narrow_iterations > 0`）严格收紧了已加宽的值时产出（`narrowed_value != prior_value`）。`prior_node` 指向窄化前的后不动点证据，`rhs_node` 指向重算规则右端产出 `rhs_value` 的证据，`step` 为 1-based 窄化轮次。 |
| `NegatedAbsence` | `type`, `rel`, `key_pattern`, `val_pattern?`, `stratum`, `epoch`, `reason`, `expected?`, `actual?` | 分层否定 `not Atom(...)` 成立的证据，分 3 种 `reason` 状态（见下）。 |

**证据合并策略与 `NegatedAbsence` 三态**：

- **全序胜出直接覆盖**（`Min<Int>`、`Max<Int>`、`Min<Float>`、`Max<Float>`、`BoolOr`、`BoolAnd`，或任意满足 `merged == cand` 的合并）：新值更优时 O(1) 替换证据指针，产生 **0** 个 `LatticeJoin` 节点。
- **`Flat<T>` 冲突冻结**：遇到前 **2** 个冲突来源推到 `Top` 后即冻结证据，后续再来的冲突推导直接吸收，不再膨胀节点。
- **`NegatedAbsence.reason` 的 3 种状态**：
  - `"absent_in_stratum"`：被否定的 `rel` 元组不存在，或被否定的 `lat` 主键位置带通配符 `_`（通配符在 `key_pattern` 中序列化为 `"_"`）。
  - `"bottom_value"`：被否定的 `lat` 所有主键列都已绑定，但该主键在 `stratum` 层中根本没有记录（即 `Bottom`）。
  - `"value_mismatch"`：被否定的 `lat` 所有主键列都已绑定，且该主键存在，但当前格值 `actual != expected`（同时输出 `val_pattern`、`expected` 和 `actual`）。

> **`SetUnion` 在 `explain()` 与 `query_json()` 中的区别**：两个接口共用同一套 `encode_value_json` 编解码器，所以 `Value::Set` 永远序列化为**按规范排序的普通 JSON 数组**（没有 `{"$set": ...}` 包装对象）。区别只有两点：(1) `explain()` 始终把 `Int64` 集合元素编成十进制字符串（`AsString`，如 `["1", "2"]`），并将多路并集归在同一个拍平的 `LatticeJoin` 节点（`"inputs": [...]`）下；(2) `query_json()` 返回平坦行对象，并把你传入的 `int_encoding` / `col_encodings`（`AsString` 或 `AsNumber`）递归应用到 `Set` 和 `Interval` 内部元素上。

---

## 2. 结构化 JSON 行与无损 `Int64` 编解码

普通 JSON 解析器会把数字转成 IEEE-754 `Double`，超过 `±(2^53 - 1)`（约 `±9 × 10^15`）的雪花 ID、纳秒时间戳或 64 位整数会被静默截断。只要输入可能包含大整数，就应优先调用**字符串入口**（`load_json_str_rows`、`load_json_str_shred`、`load_json_str_doc`），不要传已提前解析的 `@json.Json`：

- **RFC 8259 精确 `Int64` 解析**：字符串加载器通过 `@json.parse(..., preserve_number_repr=true)` 保留原始数字字面量，用负数域累加直接把十进制/科学计数法转成 `Int64`。像 `9007199254740993`、`-9223372036854775808`（`INT64_MIN`）、`0e9999999999`（`0L`）和 `1000000000000000000000e-18`（`1000L`）都能无损读入。
- **严格报错边界**：小数（`1.5`）、`Int64` 溢出（`9223372036854775808`），以及超出 `±(2^53 - 1)` 且丢失原始字面量的预解析 `Json::Number(..., repr=None)` 会报 `JsonPrecisionError`（`E014`）；`NaN` / `±Infinity`（无论数字还是字符串形式）报 `FloatNonFinite`（`E012`）；未配对 UTF-16 代理项（`\uD800`）报 `InvalidJson`（`E013`）；超大单行 JSON 语法错会把片段截断在 160 字符单元内，保证 `format_diagnostic()` 清爽可读。
- **字段校验与往返无损**：`load_json_str_rows(rel, json_str, strict_keys=true)` 遇到多余字段会报错并给出拼写提示（`did you mean ...?`）。十进制整数字符串（如 `"-9223372036854775808"`）写入 `Int` / `Min<Int>` / `Max<Int>` 列时自动还原为整数（支持 `query_json` → `load_json_rows` 无损往返），写入 `Any` 列时则原样保留为 `Value::Str`。

### `query_json` 与 `query_typed` 的 `col_encodings`

`query_json` 与 `query_typed[T : @json.FromJson]` 默认采用 `int_encoding=AsString`（无损 `Int64`，对齐 MoonBit 1.0 的 `Int64::from_json`）。如果一个 MoonBit 结构体里既有 `Int32`（需要 JSON 数字 `AsNumber`，并在 `±(2^53 - 1)` 内做范围校验）又有 `Int64`（`AsString`），用 `col_encodings` 按列覆写即可：

```moonbit
#derive(Eq, @debug.Debug, @json.FromJson)
struct AuditRowJson {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

let encs : Map[String, @latticelog.JsonIntEncoding] = Map([])
encs["service_id"] = AsNumber
// `query_typed` 逐行编码并解码，可把 Wasm32 峰值内存减半。
let rows : Array[AuditRowJson] = eng.query_typed(
  "Audit",
  int_encoding=AsString,
  col_encodings=encs,
)
```

如果 `col_encodings` 里写了不存在的列名，会立刻报 `DecodeError`（`E015`）并提示最相近的列名。

### 统一值与 `$` 哨兵编解码表

这套编码规则在 `load_json[_str]_rows`、`load_json[_str]_shred`、`query_json`、`query_typed` 和 `explain()` 中完全一致：

| `Value` 变体 | JSON 表示形式 | 规则与校验 |
| :--- | :--- | :--- |
| `Int(i)` | `"9007199254740993"`（`AsString`）/ `42`（`AsNumber`） | `AsNumber` 超出 `±(2^53 - 1)` 时报 `JsonPrecisionError`。 |
| `Float(d)` | `1.25`、`1.0`、`0.0` | 仅接受有限数（`-0.0` 归一化为 `0.0`）；`NaN`/`±Inf` → `FloatNonFinite`。导出时显式携带小数/指数 `repr`（如 `1.0`），确保整数值浮点在 `Any`/`Set` 列经内存态 `Json` 与 `.stringify()` 文本态均 100% 无损往返。预解析 `Json::number`（`repr=None`）若整数值超出 `±(2^53 - 1)`，在 `Any` 列与 `load_json_doc` 中统一报 `JsonPrecisionError`（`E014`）。 |
| `Bool(b)` | `true` / `false` | 严格 JSON 布尔值。 |
| `Str(s)` | `"hello"` | UTF-16 字符串；JSON 输入拒绝未配对代理项（`InvalidJson`）。JSON 导出（`query_json`、`query_typed`、`explain`）会将孤立 UTF-16 代理码元（例如 `str_slice` 切出的半个代理对）统一替换为 `U+FFFD`，确保 `.stringify()` 在四端永不 Panic；如需无损读取孤立代理，请使用 `RowView::get_str` 或 `Engine::query`。 |
| `Set(xs)` | `[elem0, elem1, ...]` | 按规范排序的普通 JSON 数组（无 `$set` 哨兵）；嵌套上限 64 层且单集合展开树节点上限 `min(max_arena_cells, 262,144)`（指数级共享 DAG 报 `ResourceLimitExceeded`）；向下透传 `int_encoding`。 |
| `IntervalEmpty` | `{"$interval": "empty"}` | 严格单键哨兵对象。 |
| `Interval(lo~, hi~)` | `{"$interval": {"lo": <int\|null>, "hi": <int\|null>}}` | 外层严格 1 键、内层严格 `lo`/`hi` 两键。**`null` 仅在此处合法**（`lo: null` 表示 `-∞`，`hi: null` 表示 `+∞`）。 |
| `Top` | `{"$top": true}` | 严格单键哨兵对象（用于 `Flat<T>` 或 `Any` 列）。 |
| `Custom(tag~, payload~)` | `{"$custom": <Int32>, "payload": "<lowercase-hex>"}` | 严格 2 键；`tag` 必须落入 `Int32`；`payload` 须为偶数长度十六进制串（输出统一小写）。 |

> **为什么其他地方一律拒绝 `null`**：`latticelog` 没有 SQL 的 `NULL`——“缺键”本身就代表格底 `Bottom`。在普通关系列里塞入 `null` 会报 `InvalidJson`（`E013`）。若需处理可空或可选 JSON 字段，请用第 3 节的 `ShredRule(..., optional=true)` 或第 4 节的 4 表 `load_json_str_doc`。

---

## 3. 按规则从嵌套 JSON 里挑字段写表（`ShredSpec` / `ShredRule`）

真实业务里的 JSON（如 CycloneDX SBOM、Kubernetes 配置、云 IAM 策略）往往嵌套很深，而规则只需要其中几个字段。**按规则选择性拆解**（`load_json_str_shred(json_str, spec)`）不用把整份 JSON 铺开，只按路径挑出你要的字段直接写进窄表，整批要么全部提交，要么完全回滚。

内部用显式堆工作栈迭代遍历（不吃 Wasm32 有限的调用栈，默认 `max_depth=256`）。

### `ShredStep` 与 `ShredExpr` 速查

| `ShredStep`（`path=[...]`） | 行为 |
| :--- | :--- |
| `Field(key)` | 进入对象的精确键名 `key`（键名含 `.`、`/`、`@`、`:`、`-` 也无需转义）。 |
| `Index(i)` | 进入数组第 `i` 个元素（从 0 开始；`i < 0` 静态拦截并报 `DecodeError`）。 |
| `EachElem` | 按下标顺序遍历数组所有元素。 |
| `EachElemIndexed(var_name)` | 遍历数组元素，并把 0 基 `Int64` 下标绑定到词法变量 `var_name`。 |
| `EachEntry(var_name)` | 按确定的 `lexical_compare` 键序遍历对象条目，把键名 `Str` 绑定到 `var_name`。 |

| `ShredExpr`（`cols` / `bind`） | 取值来源 |
| :--- | :--- |
| `SelfVal` | `path` 当前落点的 JSON 节点。 |
| `Field(key)` | 当前 JSON 对象的直接字段 `key`。 |
| `Path(["a", "b"])` | 从当前对象出发的嵌套对象键链（不做数组展开）。 |
| `Ctx(var_name)` | 外层 `bind`、`EachElemIndexed` 或 `EachEntry` 绑定的上下文变量。 |
| `Const(val)` | 常量 `@latticelog.Value`（加载前静态校验有限浮点数与 `MAX_SET_DEPTH = 64`）。 |
| `Coalesce([e1, e2, ...])` | 非递归从左到右求值候选表达式，返回首个存在且非 `null` 的值（`BranchMiss` 回退下一分支；当前节点 `cur == null` 遇 `Field`/`Path` 判结构不匹配：`optional=true` 返回 `SkipRule` 跳过、`optional=false` 报 `InvalidJson`，绝不伪造默认值；真实对象上的 `Path` 中间步命中 `null` 视为 `BranchMiss` 正常回退，命中非 `null` 错类型或发生 `TypeMismatch`/`JsonPrecisionError` 绝不吞错）。 |

> **`#non_exhaustive` 枚举边界（`v0.2.0`）**：`ShredStep` 与 `ShredExpr`（以及 `AggOp`、`ColType`、`LatticeKind`、`ErrorKind`）已标记 `#non_exhaustive` 以保证后续新增变体不破坏 SemVer；`Value`（9 变体）与 `JsonIntEncoding` 保持穷举匹配。

### 静态预检与 `optional=true` 的严格边界

在读 JSON 之前，`load_json_shred` 会先迭代静态校验整份 `ShredSpec`：`max_depth > 0`、`ShredRule` 树嵌套深度 `<= 64` 且展开规则节点总数 `<= 4096`、`Index >= 0`、`Coalesce` 非空且嵌套深度 `<= 64`、展开节点总数 `<= 4096`、每个 `Ctx(...)`（含 `Coalesce` 内部）都在词法作用域内、每个 `Const(v)` 均通过有限浮点、`Set` 深度 `<= 64` 及展开树节点 `<= 262,144` 校验、`rel=None` 不能配 `cols`、每个 `rel=Some(r)` 都已声明（`UnknownRelation` 带拼写提示）且列数匹配（`TypeMismatch`）。遍历期间同时启用 `max_facts` 与 `max_arena_cells` 在线熔断，防止扇出爆炸在提交前耗尽内存。

给 `ShredRule` 设置 `optional=true` 后，**仅**在缺键、数组越界或字段值为 `null` 时静默跳过当前规则/行（父规则的 `bind` 或 `cols` 被跳过时同步跳过其 `children`，彻底杜绝幽灵子行）；**真正的类型或精度错误照样大声报错**（例如给 `Int` 列传了 `"NOT_INT"` 会报 `InvalidJson`，并干净回滚整批导入）。

```moonbit
let spec = @latticelog.ShredSpec::new([
  @latticelog.ShredRule::new(
    path=[Field("components"), EachElemIndexed("idx")],
    rel="Comp",
    cols=[Field("bom-ref"), Field("name"), Ctx("idx")],
    bind=[("cref", Field("bom-ref"))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("props"), EachEntry("pk")],
        rel="Prop",
        cols=[Ctx("cref"), Ctx("pk"), SelfVal],
        optional=true,
      ),
    ],
  ),
  @latticelog.ShredRule::new(
    path=[Field("vulnerabilities"), EachElem],
    bind=[("sev", Path(["rating", "sev"]))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("affects"), Index(0)],
        rel="Vuln",
        cols=[Field("ref"), Ctx("sev")],
      ),
    ],
  ),
])
let added : Int32 = eng.load_json_str_shred(sbom_json, spec)
```

### 规范 `ShredSpec` v1 JSON 线协议（`@latticelog/core` 与 `latticelog-mcp` 共享）

当通过 JSON 传递 `ShredSpec`（包括 `@latticelog/core` 的 `engine.loadJsonShred(data, spec)` 与 `wehhew/latticelog-mcp` 的 `ingest_json`）时，统一使用**规范 `ShredSpec` v1 JSON 线协议**，两仓双向完全一致：

- **顶层 `ShredSpec` 对象**（严格键白名单——未知字段或显式 `null` 一律报 `E013 InvalidJson`）：
  - `rules`（必填）：`ShredRule[]`
  - `maxDepth`（可选）：正整数 `Int32`（`1..2147483647`，默认 `256`）；`<= 0` 或非整数报 `E013`，超过 `2147483647` 报 `E014 JsonPrecisionError`。
- **`ShredRule` 对象**（严格键白名单：`path`、`rel`、`cols`、`bind`、`children`、`optional`；缺省字段直接省略，禁止传 `null`）：
  - `path?`：`ShredStep[]`
  - `rel?`：`string`
  - `cols?`：`ShredExpr[]`（省略 `rel` 时不可含非空 `cols`）
  - `bind?`：`[string, ShredExpr][]`（有序二元组数组，绝非无序 JSON 对象）
  - `children?`：`ShredRule[]`
  - `optional?`：`boolean`（默认 `false`）
- **`ShredStep` 标签联合体**（严格键白名单，统一用 `"op"` 区分）：

| MoonBit 变体 | 规范 `ShredSpec` v1 JSON |
| :--- | :--- |
| `Field(name)` | `{"op": "field", "name": "<key>"}` |
| `Index(i)` | `{"op": "index", "index": <Int32 >= 0>}` |
| `EachElem` | `{"op": "eachElem"}` |
| `EachElemIndexed(bind)` | `{"op": "eachElemIndexed", "bind": "<var>"}` |
| `EachEntry(bind)` | `{"op": "eachEntry", "bind": "<var>"}` |

- **`ShredExpr` 标签联合体**（严格键白名单，统一用 `"op"` 区分）：

| MoonBit 变体 | 规范 `ShredSpec` v1 JSON |
| :--- | :--- |
| `SelfVal` | `{"op": "self"}` |
| `Field(name)` | `{"op": "field", "name": "<key>"}` |
| `Path(segments)` | `{"op": "path", "segments": ["<a>", "<b>"]}` |
| `Ctx(name)` | `{"op": "ctx", "name": "<var>"}` |
| `Const(val)` | `{"op": "const", "value": <RFC 8259 / $ 哨兵 ValueJson>}` |
| `Coalesce(exprs)` | `{"op": "coalesce", "exprs": [<ShredExpr>, ...]}`（至少 1 项） |

#### 解码预算与错误码对照表

| 限制 / 错误场景 | `datalog/`（MoonBit API） | `@latticelog/core`（`shred_codec.mbt`） | `latticelog-mcp`（`ingest_json`） |
| :--- | :---: | :---: | :---: |
| 规则树嵌套深度（`MAX_SHRED_DEPTH`） | `<= 64`（65 层，`E015`） | `<= 64`（65 层，`E017`） | `<= 31`（32 层，`ToolError`） |
| `Coalesce` 嵌套深度（`MAX_SHRED_DEPTH`） | `<= 64`（`E015`） | `<= 64`（`E017 ResourceLimitExceeded`） | `<= 32`（`ToolError`） |
| 规则总数（`MAX_SHRED_RULES`） | `<= 4,096`（`E015`） | `<= 4,096`（`E017 ResourceLimitExceeded`） | `<= 128`（`ToolError`） |
| 单个 `ShredExpr` 节点数（`MAX_SHRED_EXPR_NODES`） | `<= 4,096`（`E015`） | `<= 4,096`（`E017 ResourceLimitExceeded`） | `<= 4,096`（`ToolError`） |
| 全 Spec 表达式总节点数（`MAX_SHRED_EXPRS`） | `<= 65,536`（`E015`） | `<= 65,536`（`E017 ResourceLimitExceeded`） | `<= 4,096`（`ToolError`） |
| 路径步长 / `Path.segments`（`MaxShredPathLen`） | `rule.path` 受 `maxDepth` 与 `max_arena_cells` 约束；`Path.segments` 无固定上限 | `rule.path` 受 `maxDepth` 与 `max_arena_cells` 约束；`Path.segments` 无固定上限 | `<= 32`（`ToolError`） |
| 单节点 `Coalesce` 候选数（`MaxCoalesceLen`） | `<= 4,095`（`E015`，受 `MAX_SHRED_EXPR_NODES` 约束） | `<= 4,095`（`E017`，受 `MAX_SHRED_EXPR_NODES` 约束） | `<= 32`（`ToolError`） |
| 结构非法 / 未知字段 | — | `E013 InvalidJson` | `ToolError` |
| 可选类型字段传显式 `null` | — | `E013 InvalidJson` | 视为省略*（旧版兼容）* |
| `index` / `maxDepth` 超过 `Int32::max_value` | — | `E014 JsonPrecisionError` | `ToolError` |
| 空 `Coalesce([])` / 未绑定 `ctx` / 无 `rel` 配 `cols` | `E015 DecodeError` | `E015 DecodeError` | `ToolError` |

> **跨仓互操作说明**：`@latticelog/core` 严格校验规范 `ShredSpec` v1（对 `kind`/`type`/`step`、`max_depth`、顶层规则数组、对象形式 `bind` 或显式 `null` 可选字段一律报 `E013` 拒绝）；`latticelog-mcp` 以规范 `ShredSpec` v1 为主协议，同时对不可信输入保留更紧的预算上限（`MaxShredDepth=32`、`MaxShredRules=128`、`MaxShredPathLen=32`、`MaxCoalesceLen=32`）并向后兼容旧版 MCP 调用方别名。

#### 跨仓共享黄金夹具（`CYCLONEDX_SHRED_SPEC`）

以下规范 JSON 在 `@latticelog/core`（`bindings/js/test/core.test.mjs`、`bindings/js/templates/01-github-action-sbom/`）与 `wehhew/latticelog-mcp` 中结构完全一致并通过端到端验证：

```json
{
  "maxDepth": 64,
  "rules": [
    {
      "rel": "CdxMetaRoot",
      "path": [{"op": "field", "name": "metadata"}, {"op": "field", "name": "component"}],
      "cols": [{
        "op": "coalesce",
        "exprs": [
          {"op": "field", "name": "bom-ref"},
          {"op": "field", "name": "purl"},
          {"op": "field", "name": "name"}
        ]
      }],
      "optional": true
    },
    {
      "path": [{"op": "field", "name": "components"}, {"op": "eachElem"}],
      "bind": [["pkg", {
        "op": "coalesce",
        "exprs": [
          {"op": "field", "name": "bom-ref"},
          {"op": "field", "name": "purl"},
          {"op": "field", "name": "name"}
        ]
      }]],
      "children": [
        {
          "rel": "CdxRawLicense",
          "path": [{"op": "field", "name": "licenses"}, {"op": "eachElem"}],
          "cols": [
            {"op": "ctx", "name": "pkg"},
            {
              "op": "coalesce",
              "exprs": [
                {"op": "field", "name": "expression"},
                {"op": "path", "segments": ["license", "id"]},
                {"op": "path", "segments": ["license", "name"]},
                {"op": "const", "value": "UNKNOWN"}
              ]
            }
          ],
          "optional": true
        }
      ],
      "optional": true
    },
    {
      "path": [{"op": "field", "name": "dependencies"}, {"op": "eachElem"}],
      "bind": [["parent", {"op": "field", "name": "ref"}]],
      "children": [
        {
          "rel": "Dep",
          "path": [{"op": "field", "name": "dependsOn"}, {"op": "eachElem"}],
          "cols": [{"op": "ctx", "name": "parent"}, {"op": "self"}],
          "optional": true
        }
      ],
      "optional": true
    }
  ]
}
```

---

## 4. 无须提前写结构：把任意 JSON 拆成 4 张通用表（`load_json_str_doc`）

如果要审计结构不固定的配置文件，懒得提前建表，可以直接调用 `eng.load_json_str_doc(json_str, prefix="cfg_", max_depth=256)`。它会把任意 JSON 无损拆成 **4 张通用表**，并返回一个严格递增的根节点编号 `root_id : Int64`（同一个引擎里可以连续塞进多份文档，ID 互不冲突）：

| 自动声明的表 | 列结构 | 写入范围 |
| :--- | :--- | :--- |
| `<prefix>j_node` | `(id: Int, kind: Str, len: Int)` | 所有 JSON 节点。`kind` ∈ `{"null","bool","int","float","str","array","object"}`；`len` 为容器元素数（标量与 `null` 为 `0`）。 |
| `<prefix>j_val` | `(id: Int, val: Any)` | 仅标量节点（`bool`、`int`、`float`、`str`）；`null`、`array`、`object` 刻意不写此表。 |
| `<prefix>j_prop` | `(obj_id: Int, key: Str, val_id: Int)` | 对象键值对（按键名 `lexical_compare` 顺序遍历，确保四端节点 ID 完全一致）。 |
| `<prefix>j_elem` | `(arr_id: Int, idx: Int, val_id: Int)` | 数组元素（`0 <= idx < len`）。 |

缺失的表**仅在**迭代遍历和全部预算预检通过后才自动声明——万一触发 `max_depth` 或 `max_facts`，绝不残留半截空表。已有兼容表直接复用；已有同名表但列结构冲突时报错 `TypeMismatch`。

### 防坍塌保证：8 种易混淆值严格区分

在配置安全审计里，“没写这个键”、`null`、`[]`、`{}`、`0`、`0.0`、`"0"`、`false` 往往含义截然不同。这 4 张表把它们彻底拆开，绝不混成一团：

| JSON 输入 | `<p>j_prop` 是否有行？ | `<p>j_node(cid, kind, len)` | `<p>j_val(cid, val)` |
| :--- | :---: | :--- | :--- |
| 没有这个键 | 否 | — | — |
| `"k": null` | 是 | `(cid, "null", 0)` | 无记录 |
| `"k": []` | 是 | `(cid, "array", 0)` | 无记录 |
| `"k": {}` | 是 | `(cid, "object", 0)` | 无记录 |
| `"k": 0` | 是 | `(cid, "int", 0)` | `(cid, Int(0L))` |
| `"k": 0.0` | 是 | `(cid, "float", 0)` | `(cid, Float(0.0))` |
| `"k": "0"` | 是 | `(cid, "str", 0)` | `(cid, Str("0"))` |
| `"k": false` | 是 | `(cid, "bool", 0)` | `(cid, Bool(false))` |

---

## 5. 不经 JSON 中转直接读结构体（`RowView` & `FromRow`）

在 MoonBit 业务热路径里，把查询结果先转 JSON 再反序列化成结构体既费 CPU 又涨内存。实现 `FromRow` 并调用 `query_typed_rows`（或流式 `query_rows`），就能**直接按列下标把结果读成 MoonBit 结构体**，彻底绕开 JSON，同时轻松支持 `Int32` 与 `Int64` 混排：

```moonbit
#derive(Eq, @debug.Debug)
struct AuditRowFast {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

impl @latticelog.FromRow for AuditRowFast with fn from_row(rv) {
  {
    service_id: rv.get_int32(0),
    trace_id: rv.get_int64(1),
    name: rv.get_str(2),
    latency_ms: rv.get_float(3),
  }
}

let rows : Array[AuditRowFast] = eng.query_typed_rows("Audit")
```

### `RowView` 接口与快照逃逸安全

- **列元数据与按列取值方法**：`len()`、`col_index(name) -> Int32?`、`col_name(col) -> String?`、`col_names() -> Array[String]`（返回防御性拷贝）、`get_int32(col)`（带 `[-2^31, 2^31 - 1]` 范围检查）、`get_int64(col)`、`get_float(col)`、`get_bool(col)`、`get_str(col)`、`is_top(col)`（用于 `Flat<T>`）、`get_set(col) -> Array[Value]`（规范排序并受节点预算保护）、`get_interval(col) -> (Int64?, Int64?)?`（`None` 表示 `IntervalEmpty`，否则为 `Some((lo, hi))`）、`get_custom(col) -> (Int32, Bytes)`、`get_value(col)`、`to_values()`。下标越界、类型不符或整数越界均报 `DecodeError`（`E015`）。对 `lat` 格表，`cols[key_arity]` 就是格值列。
- **`to_values()` 分配与顺序契约**：`to_values()` 每次调用都会按声明列顺序（主键列在前、格值列在后）新分配一个 `Array[Value]` 并递归按规范顺序物化嵌套 `Value::Set`。在热路径或处理不可信嵌套集合时，优先使用强类型读取器（`get_int32`、`get_int64`、`get_str`、`get_interval`、`get_custom`、`get_set`）或带预算保护的 `get_value(col)`。
- **引擎重置后依然可读**：每个 `RowView` 都保存一份不可变的 `FixedArray[ValId]` 快照并持有对应 `ValTable` 引用。就算你把 `query_rows` 或 `query_key_row` 返回的 `RowView` 存下来，之后再调 `eng.clear_derived()`、`eng.compact_values()` 或 `eng.reset()`（会给引擎换上新的 `ValTable`），手里留存的 `RowView` 仍然 100% 安全可读。

### 实测提速与查询接口选型表

基于 1,000 行混合 `Int32`/`Int64` 数据的四端实测（`B5-rowview` 对比 `B5-typed`，`moon bench --release`）：

| 编译目标 | `query_typed_rows`（`RowView`） | `query_typed`（JSON） | 加速比 |
| :--- | ---: | ---: | ---: |
| `wasm-gc` | **87.25 µs** | 418.84 µs | **4.8×** |
| `js` | **128.58 µs** | 956.40 µs | **7.4×** |
| `wasm` | **233.83 µs** | 1.30 ms | **5.6×** |
| `native` | **324.61 µs** | 1.36 ms | **4.2×** |

| 你的使用需求 | 推荐接口 |
| :--- | :--- |
| `O(1)` 活行数统计或主键存在性/单行点查（免全表排序，`v0.3.0`） | `count_rows(rel)` / `contains_key(rel, keys)` / `query_key(rel, keys)` / `query_key_row(rel, keys)`（命中与未命中均零 `ValTable` 分配） |
| 原子单 epoch 批量写入 EDB（中途报错全量回滚，`v0.3.0`） | `add_facts(rel, rows)`（复用 `FactBatchStager`） |
| 检测是否存在脏层、回撤层或可加宽递归暂存事实（`v0.3.0`） | `needs_run()`（向可加宽递归 `Interval` 写入事实后在 `run()` 前返回 `true`） |
| 转 MoonBit 结构体、追求极限速度、含混合 `Int32`/`Int64` | `query_typed_rows[T : FromRow]` |
| 边扫边汇总、不分配中间结果数组 | `query_rows(rel, rv => ...)` |
| 已有 `@json.FromJson` 结构体或对接外部 JSON 协议 | `query_typed` + `col_encodings` |
| HTTP / RPC / 前端界面输出 JSON 或无损往返导出 | `query_json`（默认 `AsString`） |
| 临时查看结果或写单测断言（`Array[Array[Value]]`） | `query` |
| 从 JS/Wasm/HTTP 直接按 JSON 主键查溯源或回撤（`v0.1.1`） | `explain_json[_str]` / `retract_key_json[_str]`（纯只读解码，零 `ValTable` 写入） |
| 不改父引擎的 What-If 沙盒模拟（`v0.1.1`） | `Engine::fork()`（全量深拷贝，零共享可变底层页） |

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [因果溯源图（`explain()`）、JSON 桥接与零 JSON 快速读取](04-provenance-json-rowview.md) *（当前页面）*
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [引擎内部原理、Wasm32 内存预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [核心包 API 与语法速查（`datalog-reference.md`）](datalog-reference.md)
