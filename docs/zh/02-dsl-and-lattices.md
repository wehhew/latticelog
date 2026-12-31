# DSL 语义与 10 种格选型手册

这篇手册讲清 `latticelog` 的完整 DSL 语法、10 种自动合并表（格）怎么选、如何注册并测试自定义格和自定义函数，以及聚合（`agg`）与静默跳过（`Skip`）的细节和避坑点。

---

## DSL 语法速览

注释支持 `// 单行注释` 和 `/* 块注释 */`。每条语句以英文句号 `.` 结尾。只要表已经声明过，事实和规则的书写顺序随意，也可以分多次调用 `Engine::load_program` 增量载入。

### 1. 声明表（`rel` 与 `lat`）

```datalog
rel Edge(src: Str, dst: Str, w: Int).      // 带列名的普通表
rel Pair(Str, Str).                        // 省略列名时自动命名为 `_0`、`_1`
rel HasCycle().                            // 0 列关系表（相当于一个布尔标记）

lat Dist(src: Str, dst: Str; cost: Min<Int>).  // 格表必须用 `;` 隔开主键与格值列
lat Alert(; flag: BoolOr).                     // 0 主键格表（全局单值）
lat Score(u: Str; Max<Float>).                 // 省略格值列名时默认叫 `value`
```

- **合法的内置列名类型（`ColType`）**：只认 `Int`、`Float`、`Bool`、`Str`、`Set`、`Interval`、`Any` 这 7 个名字。写成 `String`、`Int?` 或小写 `set` 会直接报语法错 `E001`。
- **每张 `lat` 表只有一个合并值列**：v0.2 中分号 `;` 右边固定只允许声明一列格值。
- **命名不冲突（`E009`）**：同一张表内不能有重名列，表名也不能和 51 个内置函数或已注册的自定义函数重名。

### 2. 原始输入事实与特殊字面量

原始事实里可以直接写常量表达式，加载时会立刻算好：

<!-- doc-test: skip reason="fact literal snippet referencing section 1 tables" -->
```datalog
Edge("a", "b", 4).
Edge("b", "c", -9223372036854775808).      // 支持直接写 INT64_MIN
HasCycle().
Alert(; true).
Reach("a"; set["a", "b"]).                 // 集合字面量（空集写 `set[]`）
Bounds("x"; IntervalEmpty).                // 显式空区间（真实存在的行，不同于缺键 Bottom）
Bounds("y"; iv(0, 10)).                    // 常量内置函数调用
ConstVal("k"; Top).                        // `Top` 仅可用于 `Flat<T>` 或 `Any`
```

- 正数 `9223372036854775808` 超出了有符号 64 位整数上限，会报 `E011`；`-9223372036854775808` 可以直接写。
- 如果一条原始事实里的表达式算出了 `Skip`（例如 `Fact("k", flat_unwrap(Top)).`），这条事实会被安静跳过，不会报错。

### 3. 规则、`not` 与 `!`，以及 `let` 绑定

<!-- doc-test: skip reason="abstract rule grammar template" -->
```datalog
Head(k1, k2; val_expr) :- PosAtom(k1, x), not Denied(k1, _), let y = x + 1, !str_starts_with(k1, "tmp_"), y > 0.
```

- **正向表匹配保持简洁（`PosAtom`）**：写在表匹配括号里的只能是变量、通配符 `_` 或字面量。像 `Edge(a, b + 1)` 这样把算术直接塞进表匹配里会报 `E001`——先用 `let` 算出来再匹配。
- **分清两种取反：`not Atom(...)` 和 `!expr`**：
  - `not Atom(...)` **专门用来判断“表里没有这一行”**（例如 `not Denied(u, _)` 或 `not Score(u; 99)`）。写成 `not (x > 0)` 会报 `E001`；写成 `not is_top(v)` 会报 `E005` 并提示改用 `!is_top(...)`。
  - `!expr` 用来对任意布尔表达式取反（例如 `!is_top(v)`、`!str_starts_with(...)`）。
- **不支持链式比较**：要写 `a < b && b < c`，不要写 `a < b < c`（报 `E001`）。
- **乱序 `let` 与复用已有变量（`CheckLetEq`）**：
  - `let` 和 `agg` 子句可以按**任意顺序**书写，只要变量依赖不成环（比如 `let a = b, let b = a` 会报 `E002`）。
  - 如果 `let y = x + 1` 左侧的普通变量 `y` 同时也在某个正向表里出现过（例如 `Node(x), let y = x + 1, Edge(x, y)`），引擎不会覆盖 `y`，而是自动编译成等值检查 `y == x + 1`（`CheckLetEq`）。
  - `let` 不能跟同一循环里还在变化的格变量做这种等值统一（报 `E006`）；`agg` 的输出变量名不能和已绑定的任何变量重名（报 `E002`）。

---

## 10 种自动合并表（格）选型速查

每一张内置或自定义 `lat` 表，缺键时都默认表示“还没算到”（`VAL_BOTTOM`）。一旦主键收到数据，就按下面 10 种策略之一自动合并：

| DSL 写法 | 值类型 | 合并方向与规则（`join`） | 典型场景 | 循环内安全操作（详见[手册 03](03-e006-and-diagnostics.md)） |
| :--- | :--- | :--- | :--- | :--- |
| `Min<Int>` | `Int` | 越小越优（`min`） | 最短路径、最少跳数、最小成本/延迟 | `d + c`、`d - c`、`d * k`（`k >= 0` 字面量）、`min_val`、`max_val`、`d <= k`、`d < k` |
| `Max<Int>` | `Int` | 越大越优（`max`） | DAG 关键路径、最高风险分/优先级 | `d + c`、`d - c`、`d * k`（`k >= 0` 字面量）、`min_val`、`max_val`、`d >= k`、`d > k` |
| `Min<Float>` | `Float` | 有限浮点数，越小越优（`min`） | 连续权重最小值 | 与 `Min<Int>` 同向；`to_int` -> `Min<Int>` |
| `Max<Float>` | `Float` | 有限浮点数，越大越优（`max`） | 最高置信度、可靠性、瓶颈带宽 | 与 `Max<Int>` 同向；`to_int` -> `Max<Int>` |
| `BoolOr` | `Bool` | `false` 可升为 `true`（`\|\|`） | “存在一条路径可达”、污点/告警标记 | 裸用 `b`、`b == true`、`\|\|`、`&&` |
| `BoolAnd` | `Bool` | `true` 可降为 `false`（`&&`） | “所有路径都满足校验” | `!b`、`b == false`、`&&`、`\|\|`（循环里裸用 `b` **不安全**！） |
| `SetUnion` | `Set` | 集合只增不减（`union`） | 可达节点、指针指向集、合并角色权限 | `x in s`、`is_subset(disc, s)`、`union`、`intersect`、`diff(s, disc)`、`size(s)`（`Mono(MaxInt)`） |
| `Flat<T>` | `T` + `Top` | 同值保持，不同值冲突变 `Top` | 常量传播、配置冲突检测 | `is_top(c)`、`c == Top`、`flat_add`、`flat_sub`、`flat_mul`（循环内仅限数值型 `Flat<Int>` / `Flat<Float>`） |
| `Interval` | `Interval` | 外包区间只扩不缩（外包 + 防死循环截断） | 变量取值范围、循环边界、SLA 耗时区间 | `iv_add`、`iv_sub`、`iv_mul`、`iv_meet`、`iv_join`、`iv_lo_le`、`iv_hi_ge`、`iv_contains`、`iv_not_empty` |
| `CustomName` | 用户 `Value` | 通过 `Engine::register_lattice` 注册 | 自定义阈值截断区间、安全密级、版本向量 | 注册时声明了 `is_monotone=true` 的自定义函数 |

> **说明（`SetUnion`）：** `x in s` 是**布尔成员判定过滤器**（`x` 必须已由正向原子或 `let` 绑定），不是集合展开生成器——在 `let parts = str_split_set(...)` 之后对未绑定的 `t` 写 `t in parts` 会报 `E002`。

### 四个容易踩坑的细节

1. **`IntervalEmpty` 不等于“缺键”（`VAL_BOTTOM`）**：缺键表示“这条主键还没算到”（正向匹配直接忽略）。`IntervalEmpty` 则是表里真实存下来的一行，意思是“已经算过了，确定区间为空”（序关系 `Bottom < IntervalEmpty < [lo, hi]`）。`IntervalEmpty` 和 `[1, 5]` 合并会得到 `[1, 5]`；拿它做 `iv_add`、`iv_sub`、`iv_mul` 结果仍是 `IntervalEmpty`。
2. **`flat_mul(Top, 0) == 0`**：不管 `0`（或 `0.0`）在左边还是右边，和 `Top` 相乘都直接得 `0`（或 `0.0`），避免未知分支污染整个表达式。但类型检查在零吸收**之前**执行，所以 `flat_mul("oops", 0)` 依然会报 `E004`。
3. **干净的浮点数（`-0.0 -> +0.0`，拒绝 `NaN`/`±Infinity`）**：所有浮点字面量、算术结果以及 `Min<Float>`、`Max<Float>` 都会把 `-0.0` 归一成 `+0.0`，并拒绝 `NaN` 和 `±Infinity`（报 `FloatNonFinite` / `E012`），保证四端逐比特一致。
4. **防死循环截断（加宽 `widen_delay` / 阈值加宽）与有界窄化（`narrow_iterations`）**：通过 `EngineConfig::new(widen_delay=k, widen_thresholds=..., narrow_iterations=n)` 配置（默认 `3`、`[]`、`0`）。在递归循环里，主键首次插入时更新计数 `upgrades = 0`；前 `k` 次严格更新都按正常 `join` 合并，第 `k + 1` 次更新还没停下来时，引擎会调用 `widen(old, joined)`（第二个参数固定传 `joined = join(old, candidate)`），把还在涨的边界跳到下一个阈值或直接放宽到 `-∞`/`+∞`，保证循环必然停机（`RunStats::widening_applied()` 仅统计真实发生跳变的 `widen(old, joined) != joined` 次数）。当 `narrow_iterations > 0` 且本层确实触发过加宽时，引擎会再执行至多 `n` 轮下降窄化，以收紧可窄化格（`Interval` 或带 `narrow` 回调的自定义格）并严格保持健全的 Tarski 后不动点 $T_P(I^*) \sqsubseteq I^*$（若同一 SCC 同时混有可窄化格与不可窄化的普通 `rel`/其他格表，窄化只收紧可窄化格表，不回滚重算同 SCC 内的非窄化表）。因为加宽（Cousot widening）在不同增量轮次间不满足结合律，包含可加宽格的递归阶段只要上游数据有变动，引擎就会自动对该阶段及其下游整层重算，确保“增量更新”和“全量重跑”结果绝对一致（`incremental == fresh`）。

---

## 自定义格与自定义函数

自定义格和自定义函数必须在调用 `load_program(...)` **之前**注册到 `Engine` 上。

- **缺键由引擎托管**：`VAL_BOTTOM` 完全由内核管理，你写的 `join`、`leq`、`widen` 与可选 `narrow` 回调**永远只会收到真实非空的 `Value`**。
- **运行期自动守卫 `widen` 与 `narrow`**：每次自定义 `widen(old, joined)` 返回结果 `w`，内核都会校验 `old <= w` 且 `joined <= w`（提供了 `leq` 就用 `leq`，否则校验 `join(x, w) == w`）；每次可选自定义 `narrow(old, rhs)` 返回结果 `n`（在 `narrow_iterations > 0` 且 `rhs <= old` 时触发），内核都会校验三明治定律 `rhs <= n <= old`。任一守卫不满足都会立刻报错 `InvalidLatticeResult`（`E016`）。
- **MoonBit 1.0 限定 Trait 调用（`+implicit_impl_as_method`）**：复用 `wehhew/latticelog/lattice` 里的类型时，请显式写 `@lattice.Lattice::join(a, b)`、`@lattice.Lattice::leq(a, b)`、`@lattice.WideningLattice::widen(a, b)` 和 `@lattice.WideningLattice::narrow(a, b)`。

```moonbit
fn to_iv(v : @latticelog.Value) -> @lattice.Interval raise @latticelog.DatalogError {
  match v {
    IntervalEmpty => @lattice.Interval::empty()
    Interval(lo~, hi~) => @lattice.Interval::range(lo~, hi~)
    _ => raise @latticelog.DatalogError::type_mismatch("expected Interval")
  }
}

fn from_iv(iv : @lattice.Interval) -> @latticelog.Value {
  match iv {
    Bottom | Empty => IntervalEmpty
    Range(lo~, hi~) => Interval(lo~, hi~)
  }
}

fn setup_threshold_engine() -> @latticelog.Engine raise @latticelog.DatalogError {
  let eng = @latticelog.Engine::new(
    config=@latticelog.EngineConfig::new(widen_delay=1),
  )
  eng.register_lattice(
    "ThreshIv",
    @latticelog.LatticeOps::new(
      join=(a, b) => from_iv(@lattice.Lattice::join(to_iv(a), to_iv(b))),
      leq=(a, b) => @lattice.Lattice::leq(to_iv(a), to_iv(b)),
      widen=(old, joined) => {
        match joined {
          Interval(lo=Some(l), hi=Some(h)) if h - l > 10L =>
            Interval(lo=None, hi=None)
          _ =>
            from_iv(@lattice.WideningLattice::widen(to_iv(old), to_iv(joined)))
        }
      },
    ),
  )
  // 默认 `is_monotone=false`：只能吃已定死的普通值，不能在循环里直接吃还在变的格变量
  eng.register_fn("thresh_iv", 2, args => {
    match (args[0], args[1]) {
      (Int(lo), Int(hi)) => Interval(lo=Some(lo), hi=Some(hi))
      _ => raise @latticelog.DatalogError::type_mismatch("thresh_iv expects (Int, Int)")
    }
  })
  // `is_monotone=true`：向检查器承诺 a <= b 时一定有 thresh_add(a, d) <= thresh_add(b, d)
  eng.register_fn("thresh_add", 2, is_monotone=true, args => {
    match args[1] {
      Int(d) => from_iv(to_iv(args[0]).add(@lattice.Interval::point(d)))
      _ => raise @latticelog.DatalogError::type_mismatch("thresh_add expects Int delta")
    }
  })
  eng
}
```

### `is_monotone=true` 到底在承诺什么？

在 `Engine::register_fn(name, arity, is_monotone=true, f)` 里打开 `is_monotone=true`，就是告诉静态 `E006` 检查器：“这个函数放进循环里调用是安全的”。同一循环里传给它的所有活跃格参数必须属于同一种格（`LatticeKind`），返回值标记为 `Mono(L)`。由于引擎无法静态剖析任意 MoonBit 闭包的内部逻辑，**需要由你保证**输入越优、输出绝不倒退（`x <= y => f(x) <= f(y)`）。

### 在单测里自检自定义格定律

在测试包引入 `"wehhew/latticelog/lattice"`，注册自定义格之前先跑一遍代数定律检查（确保合并结果和输入顺序、重复次数无关，`widen` 不会缩水，且 `narrow` 始终落在 `[rhs, old]` 之间）：

```moonbit
test "verify custom join and lattice laws" {
  // 1) 校验非空 join 回调（幂等性、交换律、结合律）
  let raw_join = fn(a : Int64, b : Int64) -> Int64 { if a < b { a } else { b } }
  assert_eq(@lattice.check_join_laws([0L, 1L, 5L, -3L], raw_join), None)

  // 2) 校验完整的 `Lattice` / `BoundedLattice` / `WideningLattice` 与 Stage 9 定律检验器
  let ivs : Array[@lattice.Interval] = [
    @lattice.Interval::bottom(),
    @lattice.Interval::empty(),
    @lattice.Interval::point(0L),
    @lattice.Interval::range(lo=Some(0L), hi=Some(10L)),
    @lattice.Interval::top(),
  ]
  assert_eq(@lattice.check_lattice_laws(ivs), None)
  assert_eq(@lattice.check_bounded_lattice_laws(ivs), None)
  assert_eq(@lattice.check_widening_laws(ivs), None)
  assert_eq(@lattice.check_narrowing_laws(ivs), None)
  assert_eq(@lattice.check_meet_laws(ivs, @lattice.Interval::meet), None)
  assert_eq(@lattice.check_threshold_widening_laws(ivs, [0L, 10L, 100L]), None)
}
```

一旦某条性质不成立，`LawViolation` 会直接指出失败样本的下标和原因（`NotIdempotent`、`NotCommutative`、`NotAssociative`、`BottomNotIdentity`、`LeqInconsistent`、`TopNotAbsorbing`、`WidenNotExtensive`）；Stage 9 检验器（`check_narrowing_laws` / `check_narrow_fn_laws`、`check_meet_laws`、`check_threshold_widening_laws`）则返回专用的 `NarrowLawViolation`、`MeetLawViolation` 和 `ThresholdWidenViolation` 诊断。

除上述运行期定律检验器外，内置的 `MinInt`、`MaxInt`、`BoolOr`、`BoolAnd` 与 `Flat[Int64]` 格还通过 Z3 SMT 形式化证明（`moon -C datalog prove lattice`，`datalog/lattice/laws.mbtp` 共 41 条引理，Linux CI `z3 4.13.3` 下 `47 goals proved`）并作为阻断式 Linux CI 门禁运行；`MinFloat`、`MaxFloat`、`ValSet[T]` 与 `Interval` 继续通过性质测试与差分测试验证（`Interval` SMT 引理待上游 `moonc-prove` 修复带标签枚举构造器 `Range(lo~, hi~)` 后补齐）。

---

## 聚合（`agg`）与静默跳过（`Skip`）避坑

### 分层聚合规则

```datalog
rel Dept(d: Str).
rel Salary(d: Str, emp: Str, amt: Int).
rel Payroll(d: Str, headcount: Int, total: Int).
rel Peak(d: Str, highest: Int).

Payroll(d, n, s) :-
  Dept(d),
  let n = agg count() over Salary(d, _, _),
  let s = agg sum(amt) over Salary(d, _, amt).

Peak(d, hi) :- Dept(d), let hi = agg max(amt) over Salary(d, _, amt).
```

- **自动识别分组键**：`over Atom(...)` 括号里，如果某个变量已经在前面的正向表或 `let`/`agg` 里出现过（如上面的 `d`），它自动成为分组键；新出现的变量（如 `amt`）则只在当前聚合内部可见。
- **必须跨阶段**：`agg` 总是要求被聚合的表先在更早的阶段彻底算完（把聚合结果直接喂回自己会报 `E003`）。
- **分组为空时的行为**：
  - `count()` -> `Int(0L)`（不接受参数；写成 `count(x)` 会报语法错 `E001`）。
  - `count_distinct(col)` -> `Int(0L)`（支持任意列类型；溯源 `AggProofSummary` 记录 `op: "count_distinct"` 与全部命中行数 `matched_count`）。
  - `collect_set(col)` -> `Set([])`（支持任意列类型；去重后的 `Set` 计入 `max_arena_cells` 预算并受 `MAX_SET_DEPTH = 64` 限制；溯源记录 `op: "collect_set"`）。
  - `sum(col)` -> 对 `Int`/`Min<Int>`/`Max<Int>`/未绑定 `Any` 返回 `Int(0L)`；对 `Float`/`Min<Float>`/`Max<Float>`（或与外层 `Float` 统一的 `Any`）返回 `Float(0.0)`。
  - `min(col)` / `max(col)` -> 返回 `Skip`（安静跳过这一条匹配，绝不会胡编一个 `0` 或 `INT64_MAX`）。
- **顺序无关的精度与类型安全**：
  - **整数 `sum`**：底层用无 `BigInt` 开销的 **128 位补码累加器**求和，中间顺序绝不会导致假溢出（例如 `[INT64_MIN, INT64_MIN, INT64_MAX, INT64_MAX]` 会稳稳算出 `-2L`）；只有真正最终总和超出 64 位有符号范围时才报 `E011`。
  - **浮点 `sum`**：先把命中的行按规范主键排序，再从左到右用 `canon_float(acc + d)` 累加——四端逐比特一致，遇到 `NaN`/`±Infinity` 报 `E012`。
  - **只允许数值列**：`sum`/`min`/`max` 在加载期就会拒绝非数值列（`Interval`、`Flat<T>`、`Str`、`Set`、`Bool`，报 `E004`）。如果要对 `Interval` 的上下界做聚合，请放到下一个阶段用 `iv_lo`/`iv_hi` 取出来（遇到 `IntervalEmpty` 或 `±infinity` 会自动变 `Skip`），或先用 `iv_is_bounded(r)` 过滤。

### 跳过当前匹配（`Skip` / Kleene 三值逻辑）真值表与三个坑

有五个操作在拿不到具体值时**不会报错，而是返回 `Skip`**，安静跳过当前这一条匹配：
- **`iv_lo(r)`**（当 `r` 是 `IntervalEmpty` 或无下界 `-infinity`）
- **`iv_hi(r)`**（当 `r` 是 `IntervalEmpty` 或无上界 `+infinity`）
- **`flat_unwrap(x)`**（当 `x` 是 `Top`）
- **`parse_int(s)`**（当 `s` 不严格匹配纯 ASCII 十进制 `^[+-]?[0-9]+$`（不自动去空白）或超出 `Int64` 范围时返回 `Skip`；但若从 `Any` 列传入非 `Str` 值仍会报 `TypeMismatch`）
- **空分组上的 `agg min` / `agg max`**

在过滤条件和布尔表达式里，`Skip` 遵循从左到右短路的 **Kleene 三值逻辑**：

| 表达式 | 结果 | 实际效果 |
| :--- | :--- | :--- |
| `Skip \|\| true` / `true \|\| Skip` | `true` | 只要另一边确定为 `true`，就能救回 `Skip`（规则照常触发）。 |
| `Skip \|\| false` / `false \|\| Skip` | `Skip` | 跳过当前匹配。 |
| `false && Skip` / `Skip && false` | `false` | 只要另一边确定为 `false`，直接短路成 `false`。 |
| `true && Skip` / `Skip && true` | `Skip` | 跳过当前匹配。 |
| `!Skip` | `Skip` | **对 `Skip` 取反永远不会变成 `true`！** |

**三个常见 `Skip` 坑**：
1. **`!(flat_unwrap(f) == 5)` 会悄悄丢掉 `Top` 行**：当 `f` 是 `Top` 时，`flat_unwrap(f)` 得到 `Skip`，于是 `!(Skip == 5)` 变成 `!Skip == Skip`。如果希望 `Top` 行也命中，改写为 `is_top(f) || flat_unwrap(f) != 5`（触发 `true || Skip == true`）。
2. **没用到的 `let` 变量照样会过滤行**：写上 `let _unused = iv_lo(r)` 或 `let tmp = flat_unwrap(c)`，只要表达式算出 `Skip`，当前匹配一样会被跳过。在递归循环里，哪怕这个 `let` 没被后面引用，只要它不安全一样会触发 `E006`。
3. **循环里别把 `Skip` 混进反向布尔运算**：在同一个循环里，把可能产生 `Skip` 的表达式和 `BoolOr` 用 `&&` 拼起来（如 `(flat_unwrap(f) == 0) && b`），或者和 `BoolAnd` 用 `||` 拼起来，都会破坏单调性（`Skip && false == false > Bottom`，但 `Skip && true == Skip`），静态检查器会直接报 `E006`。对应的安全组合（`Skip || BoolOr` 和 `Skip && BoolAnd`）则是允许的。

---

### 手册导航

- **01** · [快速上手与 10 分钟心智模型](01-getting-started.md)
- **02** · [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md) *（当前位置）*
- **03** · [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- **04** · [溯源 DAG、JSON 桥接与 FromRow](04-provenance-json-rowview.md)
- **05** · [五大工业实战范例（Cookbook）](05-cookbook.md)
- **06** · [内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)
- **07** · [生态全景导读：一核三壳架构解析](07-ecosystem-overview.md)
- **08** · [术语表与速查手册](08-glossary-and-cheatsheet.md)
- 返回 [包使用指南（`datalog-reference.md`）](datalog-reference.md)
