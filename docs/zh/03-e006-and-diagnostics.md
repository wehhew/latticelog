# E006 单调性、分层与诊断排错

想象你在循环里算最短路径：刚跑第一轮时，`Dist("s", "t")` 还是 `20`。如果同一循环里的规则现在就去查 `d >= 10`（或者 `d == 20`），它立刻就成立并产出了新数据；可下一轮找到捷径后，`Dist("s", "t")` 降成了 `5`，刚才的条件瞬间反悔变成假！循环里一旦漏出一条“会反悔的结果”，后面整条链路都可能永久算歪。

`latticelog` 不会等跑出脏结果才让你抓瞎，而是在**加载规则的静态检查阶段**就拦下这类隐患：先做计算阶段划分（分层，`E003`），再做两遍循环内安全检查（域索引单调性检查，`E006`）。

---

## `latticelog` 如何划分计算阶段（分层）

加载程序时，引擎会按规则依赖（`表体 -> 表头`）建一张依赖图，依次跑两遍静态检查：

1. **第一遍：找循环组，并标记“必须等算完”的边（Tarjan SCC）**
   - 凡是 `not Atom(...)` 和 `agg ... over Atom(...)`，都必须等被引用的表彻底算定才能读，标记为 `Strict` 边。
   - 每条规则正向读取 `lat` 表时，只要用到了“会反悔的操作”（比如 `Min<Int>` 上查 `d >= 10`），也标记为 `Strict` 边（`E006`）。
   - 引擎把互相依赖的表归成同一个**循环组（SCC）**，并按从底层到上层的顺序排成多个**计算阶段（层 / Stratum）**。只要任意一条 `Strict` 边绕回了**同一个循环组**，加载立刻失败：否定或聚合环报 `E003`，格读不安全报 `E006`。
2. **第二遍：把同一循环组里所有在变的格放在一起复查（`ValTone` 检查）**
   - 来自**更早阶段**的表已经彻底算定、不再变化，它们的值全部视为普通固定值（`Discrete`）——想怎么过滤、判等、拆包、当主键都行。
   - 留在**当前循环组**里的所有 `lat` 表会一起参与检查，每个表达式会被打上三种安全标签（`ValTone`）之一：
     - `Discrete` —— 固定值，不依赖本循环里任何还在变化的格变量。
     - `Mono(LatticeKind)` —— 只朝某一种格的安全方向变化（如果在同一个循环里把 `Min<Int>` 和 `Max<Int>` 混在一起算，就会立刻降级为 `NonMono`）。
     - `NonMono` —— 在循环里不安全（条件可能反悔、把在变的格值塞进主键列，或把两个还在变的格变量直接等值连接）-> 直接报 `E006`。

```mermaid
flowchart TD
  P["解析后的规则与表声明"] --> E["第一遍: 标记安全边 vs 必须等算完边"]
  E --> SCC["划分循环组与计算阶段 (Tarjan SCC)"]
  SCC -->|"必须等算完的边留在同一循环组"| ERR["报错拦截: E003 (not/agg) 或 E006 (格读)"]
  SCC -->|"必须等算完的边跨到下一阶段"| NEXT["进入下一阶段 (前阶段格值已定死 / Discrete)"]
  SCC -->|"循环内单条边均安全"| P2["第二遍: 合并检查循环内表达式 (ValTone)"]
  P2 -->|"全部安全 (仅 Mono)"| OK["生成合法执行计划 (PlanSummary)"]
  P2 -->|"联合冲突或混用不同方向格"| ERR2["报错拦截: E006 (NonMonotoneLatticeRead)"]
  NEXT -->|"任意过滤、拆包或投影为主键皆合法"| OK
```

**记住这一条黄金法则就行**：在循环里面，只做和当前格同方向的安全运算；凡是判等（`==`）、反方向阈值、`flat_unwrap`、`iv_lo`/`iv_hi`、拿格值当主键，全都挪到**下一阶段的新表**里做——等循环算完定死之后，怎么读都合法。

> **值域单调性与 fail-fast 运行期错误边界**：`E006` 保障的是**无报错值域**上的求值顺序合流性（同时静态禁止同 SCC 内的 `Flat<Any>` 进入数值运算 `flat_add`/`flat_sub`/`flat_mul`，同循环仅允许 `Flat<Int>` / `Flat<Float>`，跨层离散态不受影响）。由于引擎坚持 fail-fast 事务安全而绝不静默吞错，若中间尚未收敛的格值先触发了运行期算术错误——例如 `BoolOr` 短路 `v || (1 / 0 == 0)` 在 `false` 上触发 `E010 DivisionByZero`，或 `Min<Int>` 在 `INT64_MAX` 上先执行 `v + 1` 触发 `E011 IntegerOverflow`——引擎会立即中止并锁定 `aborted` 状态，不会等待后续更新掩盖错误。请显式加守卫条件，或将可能报错的表达式移至更高层执行。

---

## 错误码全表（`E001`–`E019`）

每个 `DatalogError` 都自带稳定的错误码（`err.code()`）、强类型分类（`err.kind()`）、可选源码位置（`Span`）、源码片段以及直接可操作的 `hint`。

| 错误码 | `ErrorKind` | 常见原因 | 常见修法 |
| :--- | :--- | :--- | :--- |
| `E001` | `Syntax` | 词法或语法错（`~A(x)`、`Int?`、`lat` 漏写 `;`、`a < b < c`、`not (x > 0)`、规则体为空、嵌套超过 256 层） | 对照[手册 02](02-dsl-and-lattices.md)修正 DSL 写法 |
| `E002` | `UnboundVariable` | 变量没来源（Range Restriction：表头、`not`、过滤条件、`let`、`agg` 里用了未绑定变量），或 `let`/`agg` 循环依赖/重名 | 在正向表匹配里先绑定变量，用 `_` 占位，或拆开 `let`/`agg` 环 |
| `E003` | `StratificationCycle` | 递归循环穿过了 `not Atom(...)` 或 `agg ... over Atom(...)` | 先在低层算完基础递归，再放到下一阶段做否定或聚合 |
| `E004` | `TypeMismatch` | 列数不对、`rel` 误写 `;` 或 `lat` 漏写 `;`、列/运算/函数类型不匹配、在 `Flat<T>` 以外使用 `Top` | 对齐列类型，必要时用 `to_float`/`to_int` 显式转换 |
| `E005` | `UnknownRelation` | 引用了未声明的表名，或者把 `not` 写在了函数前面（`not fn(...)`） | 声明该表、改拼写，布尔取反请改用 `!fn(...)` |
| `E006` | `NonMonotoneLatticeRead` | 循环还没停就做了会反悔的判断、把格值塞进主键列，或混用了不同方向的格 | 循环内只留安全运算，其余读取挪到下一阶段的新表 |
| `E007` | `UnknownLattice` | `lat` 声明里用了未注册的自定义格名 | 在 `load_program` 之前先调 `eng.register_lattice(...)` |
| `E008` | `UnknownFunction` | 表达式里调用了未注册的函数名 | 修正拼写，或在 `load_program` 前调用 `eng.register_fn(...)` |
| `E009` | `DuplicateDeclaration` | 表名、列名或注册项重复，或表名与内置/自定义函数重名 | 给重复或冲突的符号改名 |
| `E010` | `DivisionByZero` | 运行期 `/` 或 `%` 除数为 `0` 或 `0.0` | 在规则体里加 `d != 0` 或 `d != 0.0` 保护 |
| `E011` | `IntegerOverflow` | 64 位受检整数溢出（`+`、`-`、`*`、`-MIN`、`MIN / -1`、`MIN % -1`、`agg sum`、`to_int` 或 `+9223372036854775808`） | 撤回异常输入事实、调 `clear_derived()`，或限制数值范围 |
| `E012` | `FloatNonFinite` | 浮点输入、运算、`agg sum` 或 JSON 中出现 `NaN` 或 `±Infinity` | 确保所有浮点输入和中间计算保持有限值 |
| `E013` | `InvalidJson` | JSON 语法坏掉、结构不对、包含未知字段（`strict_keys=true`），或缺少必填的 `ShredRule` 路径 | 校验 JSON 结构，或把可选字段标成 `ShredRule(..., optional=true)` |
| `E014` | `JsonPrecisionError` | JSON 整数列里传了小数/超范围数，或 `AsNumber` 导出超过 `±(2^53 - 1)` | 改传整数，或改用 `JsonIntEncoding::AsString` |
| `E015` | `DecodeError` | `RowView` 下标越界、列类型不匹配、`get_int32` 溢出，或 `@json.FromJson` 失败 | 对齐列索引与类型，或改用 `get_int64` |
| `E016` | `InvalidLatticeResult` | 自定义 `widen(old, joined)` 缩水未盖住两个输入（`!(old <= w)` 或 `!(joined <= w)`），或自定义 `narrow(old, rhs)` 违反三明治定律 `rhs <= n <= old` | 确保 `widen` 永远返回覆盖 `old` 与 `joined` 的上界，且 `narrow` 结果始终落在 `rhs <= n <= old` 之间 |
| `E017` | `ResourceLimitExceeded` | 触发了 6 项 Wasm32 硬预算之一（`max_iterations`、`max_facts` 等） | 在 `EngineConfig::new(...)` 里调高预算，或排查失控递归 |
| `E018` | `EngineAborted` | 上次 `run()` 出错后引擎进入锁定状态，却直接调用了其他操作 | 必要时先撤回坏事实，再调 `clear_derived()` 或 `reset()` 解锁 |
| `E019` | `ProvenanceDisabled` | 没开 `enable_provenance=true` 就调用了 `explain()` | 创建引擎时传入 `EngineConfig::new(enable_provenance=true)` |

---

## 6 个高频报错反例与精确修法

### 1. 在 `Min<Int>` 循环里写反方向阈值或判等

`Min<Int>` 的数值只往**小**走（`20 -> 5`），所以 `d >= 10` 或 `d == 1` 刚成立完，下一轮找到更短路径就会反悔变成假。

**报错反例（`E006`）**：
<!-- doc-test: expect-error=E006 -->
```datalog
rel Edge(a: Str, b: Str, w: Int).
lat Dist(a: Str, b: Str; cost: Min<Int>).
Dist(a, b; w) :- Edge(a, b, w).
Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
```

```text
error[E006]: non-monotone filter on `d` (Min<Int>) (tone NonMono, requires Discrete or Mono(BoolOr)) (cycle: `Dist` -> `Dist`)
  --> line 4, column 52
  |
4 | Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d >= 10.
  |                                                    ^~~~~~~
  = hint: move the non-monotone read of `Dist` into a separate relation in a strictly higher stratum
```

**正确修法**：上限过滤（`d <= 100`）随数值变小永远不会反悔，可以留在循环里；把 `d >= 10` 或 `d == 1` 挪到下一阶段的新表：
```datalog
rel Edge(a: Str, b: Str, w: Int).
lat Dist(a: Str, b: Str; cost: Min<Int>).
rel Far(a: Str, b: Str).
Dist(a, b; w) :- Edge(a, b, w).
Dist(a, c; d + w) :- Dist(a, b; d), Edge(b, c, w), d <= 100.
Far(a, b) :- Dist(a, b; d), d >= 10.
```

---

### 2. 把还在变的格值塞进主键列，或直接按格值做连接

把循环里还在变的格值当主键（或者用同一个变量把两个正在变的格连接起来：`Dist(x; d), Dist(y; d)`），会把半成品数值永久写进主键空间，后续没法擦除。

**报错反例（`E006`）**：
<!-- doc-test: expect-error=E006 -->
```datalog
lat Dist(x: Int; d: Min<Int>).
Dist(d; d + 1) :- Dist(x; d).
```

```text
error[E006]: lattice variable `d` (Min<Int>) escapes into key column of head `Dist` (cycle: `Dist` -> `Dist`)
  --> line 2, column 6
  |
2 | Dist(d; d + 1) :- Dist(x; d).
  |      ^
  = hint: move the non-monotone read of `Dist` into a separate relation in a strictly higher stratum
```

**正确修法**：等 `Dist` 跑完收敛，再在下一阶段的新表里把格值投影成主键，或做等距离连接：
```datalog
lat Dist(x: Int; d: Min<Int>).
rel DistAsKey(k: Int).
rel EqualDist(x: Int, y: Int).
DistAsKey(d) :- Dist(_; d).
EqualDist(x, y) :- Dist(x; d), Dist(y; d).
```

---

### 3. `BoolAnd` 裸条件（`b`）与 `Flat<Bool>`（`v == true`）陷阱

- **`BoolAnd`** 的合并方向是 `Bottom < true < false`（用 `&&` 合并）。某个键一开始是 `true`，后面一旦有一条失败路径进来就会翻成 `false`——所以在循环里直接写 `b` 是会反悔的！`BoolAnd` 循环里只有 `!b` 和 `b == false` 不会反悔。
- **`Flat<Bool>`** 的方向是 `Bottom < Const(true) < Top`。一开始是 `true`，后面进来一个冲突的 `false` 就会升成 `Top`，让 `v == true` 翻成假！`Flat<T>` 循环里只有 `is_top(v)` 和 `v == Top` 不会反悔。

**报错反例（`E006`）**：
<!-- doc-test: expect-error=E006 -->
```datalog
lat AllOk(k: Str; b: BoolAnd).
AllOk(k; false) :- AllOk(k; b), b.
```

```text
error[E006]: non-monotone filter on `b` (BoolAnd) (tone Mono(BoolAnd), requires Discrete or Mono(BoolOr)) (cycle: `AllOk` -> `AllOk`)
  --> line 2, column 33
  |
2 | AllOk(k; false) :- AllOk(k; b), b.
  |                                 ^
  = hint: move the non-monotone read of `AllOk` into a separate relation in a strictly higher stratum
```

**正确修法**：循环里用 `!b` / `b == false`（对 `BoolAnd`）或 `is_top(v)` / `v == Top`（对 `Flat<T>`），把判断最终 `b` 或 `v == true` 的规则放到下一阶段：
```datalog
lat AllOk(k: Str; b: BoolAnd).
lat Flag(k: Str; v: Flat<Bool>).
rel Passed(k: Str).
rel DefinitelyTrue(k: Str).

AllOk(k; false) :- AllOk(k; b), !b.          // BoolAnd 循环内安全
Flag(k; Top) :- Flag(k; v), is_top(v).       // Flat<Bool> 循环内安全
Passed(k) :- AllOk(k; b), b.                 // 下一阶段：结果已定死，任意读取皆可
DefinitelyTrue(k) :- Flag(k; v), v == true.  // 下一阶段：结果已定死，任意读取皆可
```

---

### 4. 在循环里对 `Interval` 直接拆边界（`iv_lo` / `iv_hi`）

区间一旦加宽（`[0, 5] -> [-inf, 5]`），`iv_lo(r)` 会从 `0` 变成 `Skip`，`iv_is_bounded(r)` 也会从 `true` 翻成 `false`。因此 `iv_lo`、`iv_hi`、`iv_is_empty`、`iv_is_bounded`、`iv`、`iv_point` 都只能在循环外对已定死的区间使用。

**报错反例（`E006`）**：
<!-- doc-test: expect-error=E006 -->
```datalog
lat Bounds(x: Str; r: Interval).
Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
```

```text
error[E006]: non-monotone filter on `r` (Interval) (tone NonMono, requires Discrete or Mono(BoolOr)) (cycle: `Bounds` -> `Bounds`)
  --> line 2, column 49
  |
2 | Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo(r) <= 0.
  |                                                 ^~~~~~~~~~~~~
  = hint: move the non-monotone read of `Bounds` into a separate relation in a strictly higher stratum
```

**正确修法**：循环里改用即使加宽到无穷也不会反悔的区间谓词（`iv_lo_le`、`iv_hi_ge`、`iv_contains`、`iv_not_empty`）；要取具体端点值，放到下一阶段的表里做：
```datalog
lat Bounds(x: Str; r: Interval).
rel Summary(x: Str, lo: Int, hi: Int).

Bounds(x; iv_add(r, iv(1, 1))) :- Bounds(x; r), iv_lo_le(r, 0), iv_not_empty(r).
Summary(x, iv_lo(r), iv_hi(r)) :- Bounds(x; r), iv_is_bounded(r).
```

---

### 5. `not fn(...)` 与 `!fn(...)` 写混（`E005`），以及否定/聚合环（`E003`）

`not` 只能接表名，用来判断“表里不存在这一行”。把 `not` 写在函数前面会直接报 `E005`：

**报错反例（`E005`）**：
<!-- doc-test: expect-error=E005 -->
```datalog
lat F(x: Str; v: Flat<Int>).
rel Out(x: Str).
Out(x) :- F(x; v), not is_top(v).
```

```text
error[E005]: `is_top` is a function, not a relation; `not` is reserved for relation negation
  --> line 3, column 24
  |
3 | Out(x) :- F(x; v), not is_top(v).
  |                        ^~~~~~~~~
  = hint: use `!is_top(...)` for boolean negation
```

**正确修法**：改成 `Out(x) :- F(x; v), !is_top(v).`（`Out` 在 `F` 之后的下一阶段，直接取反完全合法）。

同样地，如果一张表经过 `not` 或 `agg` 又绕回了自己，两头都得等对方先算完，根本没法排阶段，会报 `E003`：

**报错反例（`E003`）**：
<!-- doc-test: expect-error=E003 -->
```datalog
rel Node(x: Str).
rel P(x: Str).
rel Q(x: Str).
P(x) :- Node(x), not Q(x).
Q(x) :- P(x).
```

```text
error[E003]: unstratifiable cycle through negation `not Q`: `Q` -> `P` -> `Q`
  --> line 4, column 18
  |
4 | P(x) :- Node(x), not Q(x).
  |                  ^~~~~~~~
  = hint: break the cycle so negation or aggregation only reads relations from strictly lower strata
```

**正确修法**：拆开反馈环，让 `Q` 在更早阶段彻底算定，再由 `P` 去查 `not Q(x)`（`agg ... over R(...)` 也同理，不能把结果再推导回 `R`）。

---

### 6. 变量没来源（`E002` / Range Restriction）

规则表头、过滤条件、`not` 匹配和 `agg` 分组键里出现的每一个变量，都必须先从某条正向表匹配里拿到值（或者由基于正向表算出来的无环 `let`/`agg` 给出）。否则引擎根本不知道该给这个变量枚举什么值。

**报错反例（`E002`）**：
<!-- doc-test: expect-error=E002 -->
```datalog
rel Node(x: Str).
rel Edge(u: Str, v: Str).
rel Isolated(x: Str).
Isolated(x) :- Node(x), not Edge(x, y).
```

```text
error[E002]: variable `y` in negated atom `not Edge` is not positively bound
  --> line 4, column 37
  |
4 | Isolated(x) :- Node(x), not Edge(x, y).
  |                                     ^
  = hint: bind `y` in a positive body atom or use `_`
```

**正确修法**：想表达“没有任何出边”时，把 `not` 里不关心的列换成通配符 `_`（`Isolated(x) :- Node(x), not Edge(x, _).`）；用 `agg` 时，确保分组键先在前面的正向表里绑定（例如 `Dept(d), let s = agg sum(w) over Salary(d, w)`）。

---

## 在线上使用 `format_diagnostic()` 与 `explain_plan()`

日志和 CI 排查用 `err.format_diagnostic()`，业务分支处理用 `err.code()` / `err.kind()`，审计分层拓扑和自动规划的二级索引则调 `eng.explain_plan()`（或 `validate_program()`）：

```moonbit
fn load_and_inspect(
  eng : @latticelog.Engine,
  dsl : String,
) -> Result[@latticelog.PlanSummary, String] {
  try {
    eng.load_program(dsl)
    let plan = eng.explain_plan()
    // 查看阶段顺序、递归标记与去重后的二级索引：
    // for s in plan.strata { println("stratum \{s.stratum}: \{s.relations} (rec=\{s.is_recursive})") }
    // for idx in plan.indexes { println("index: \{idx}") }
    Ok(plan)
  } catch {
    err => {
      // 结构化错误码（如 `"E006"`）+ 带 `^~~~` 下划线与建议的完整诊断文本
      let report = "[\{err.code()}] failed to load policy:\n\{err.format_diagnostic()}"
      Err(report)
    }
  }
}
```

`DatalogError` 和 `PlanSummary` 都派生了 `@json.ToJson`，可以直接序列化进结构化日志，或者原样返回给 HTTP 接口。

如果是在编辑器/LSP 或 CI 批量校验中希望**单次扫描返回全部独立错误**（语法、类型、`E003` 分层、`E006` 单调性）并同时拿到每条 `rel`/`lat` 声明的精确 UTF-16 位置（`RelDeclSpan` 含 `span` 与 `name_span`），请调用 `validate_program_diagnostics(source, custom_lattices=..., custom_fns=...)`。它会返回按源码偏移与错误码确定性排序的 `DiagnosticReport { plan, diagnostics, decl_spans }`（派生 `@json.ToJson`），即便下游规则有报错也保留全部已解析的 `decl_spans`；原有的 `validate_program` / `validate_program_with` 则继续保持首错即停语义不变。

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md) *（当前位置）*
- **04** · [溯源 DAG、JSON 桥接与 FromRow](04-provenance-json-rowview.md)
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [包使用指南（`datalog-reference.md`）](datalog-reference.md)
