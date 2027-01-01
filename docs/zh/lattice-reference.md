# `wehhew/latticelog/lattice`

纯 **MoonBit 1.0** 实现、零外部依赖的独立**数学格（Lattice）**基础包，在全部 4 个编译目标（`wasm-gc` / `wasm` / `js` / `native`）下计算结果完全一致。

所谓“**格（Lattice）**”，简单理解就是一套给数据定义了“大小方向”和“合并规则 `join`”的结构（比如不断取更小值、不断求集合并集）：不管数据按什么顺序到来、合并多少次，结果都唯一确定且只会单向收敛、不会来回震荡。

你可以单独使用 `wehhew/latticelog/lattice` 来实现抽象解释（用区间或符号近似程序变量取值）、编译器数据流分析、类似 CRDT 的无冲突状态合并、图算法不动点求解，或者在调用 `Engine::register_lattice` 注册自定义格之前验证代数公理——无需引入整个 Datalog 解析器或执行引擎。

---

## 安装与引入

```bash
moon add wehhew/latticelog
```

在 `moon.pkg` 中仅引入 `lattice` 子包即可：

```moonbit
import {
  "wehhew/latticelog/lattice",
}
```

---

## 三大核心 Trait（接口契约）

| Trait | 核心方法 | 必须满足的代数公理（直白解释） |
| :--- | :--- | :--- |
| `Lattice`（`: Eq`） | `bottom()`、`join(self, other)`、`leq(self, other)`（默认实现为 `self.join(other) == other`） | **幂等**（自己和自己合并仍是自己）、**交换**（先后顺序不影响结果）、**结合**（分组方式不影响结果）、**底元单位元**（任意值与 `bottom` 合并仍得原值）、**偏序一致**（`leq` 与 `join` 含义一致） |
| `BoundedLattice`（`: Lattice`） | `top()` | 满足全部 `Lattice` 公理 + **顶元吸收**（`x.join(top) == top`，一旦升到顶值便不再改变） |
| `WideningLattice`（`: Lattice`） | `widen(self, other)`、`narrow(self, other)`（默认返回 `self`） | 满足全部 `Lattice` 公理 + **扩张性**（`a <= widen(a, b)` 且 `b <= widen(a, b)`）+ **窄化夹逼律**（当 `rhs <= old` 时满足 `rhs <= narrow(old, rhs) <= old`） |

---

## 9 种统一提升标准格

**“统一提升（Uniformly Lifted）”** 的意思是：每一种内置格都在所有正常值之下统一增加了一个显式的 `Bottom` 变体，用来明确表达“记录不存在 / 尚未访问 / 未定义”，从而把它和具体空值干净地区分开——哪怕是空区间 `Interval::Empty` 或空集合 `ValSet::empty()`，也和“彻底没有记录（`Bottom`）”是两回事：

| 类型 | 偏序方向 / `join` 合并方式 | 实现的 Trait | 特殊不变量 |
| :--- | :--- | :--- | :--- |
| `MinInt` | `Bottom < Val(a)`；更小的 `Int64` 更高（取 `min`） | `Lattice` | 精确支持全范围 `Int64`，包括 `INT64_MIN` 与 `INT64_MAX` |
| `MaxInt` | `Bottom < Val(a)`；更大的 `Int64` 更高（取 `max`） | `Lattice` | 精确支持全范围 `Int64` |
| `MinFloat` | `Bottom < Val(d)`；更小的有限 `Double` 更高（取 `min`） | `Lattice` | 只读枚举；`from_double` 会将 `-0.0` 规范化为 `+0.0`，并拒绝 `NaN`/`±Inf` |
| `MaxFloat` | `Bottom < Val(d)`；更大的有限 `Double` 更高（取 `max`） | `Lattice` | 与 `MinFloat` 保持相同的有限规范 `Double` 不变量 |
| `BoolOr` | `Bottom < Val(false) < Val(true)`（逻辑或 `\|\|`） | `Lattice`, `BoundedLattice` | `top() == Val(true)` |
| `BoolAnd` | `Bottom < Val(true) < Val(false)`（逻辑与 `&&`） | `Lattice`, `BoundedLattice` | `top() == Val(false)` |
| `Flat[T]` | `Bottom < Const(v) < Top` | `Lattice`, `BoundedLattice` | 两个不同常量发生冲突合并 `Const(a) ⊔ Const(b)`（`a != b`）时直接升格为 `Top` |
| `Interval` | `Bottom < Empty < Range(lo, hi)`（取包住两者的最小凸包区间） | `Lattice`, `BoundedLattice`, `WideningLattice` | 只读枚举；`range(lo, hi)` 会把 `lo > hi` 自动规整为 `Empty`；`Empty` 是高于 `Bottom` 的合并/加宽单位元 |
| `ValSet[T]` | `Bottom < empty() < { ... }`（按有序去重集合求并集） | `Lattice` | 不透明结构体；提供 `from_array`、`singleton`、`contains`（二分查找）、`intersect`、`elements` |

---

## `Interval` 外扩饱和算术、阈值加宽与窄化

`Interval::{add, sub, mul}` 内部采用精确的 `UInt64` 外扩饱和运算：当有限端点加减乘超出 64 位有符号整数边界时，会自动把该侧端点安全地放宽为 `None`（代表 `-∞` 或 `+∞`），在 Wasm / JS / Native 任何目标端上都不会因为 `INT64_MIN` / `INT64_MAX` 溢出而触发运行时崩溃（trap）；同时提供 `Interval::meet`、`Interval::{le, ge, lt, gt}`、阈值加宽与 Cousot 窄化：

- `Bottom` 会继续向外传播；`Empty`（空区间）会吸收非 `Bottom` 的操作数（例如 `Empty + [1, 2] == Empty`）。
- `0 * ±infinity == 0`（遵循标准区间算术约定）。
- `Interval::widen(prev, next)`（**Cousot 加宽**）会把漂移的下界放宽到 `-∞`、上界放宽到 `+∞`；`Interval::widen_with_thresholds(prev, next, thresholds)` 则优先吸附到有序阈值地标，再兜底放宽到无穷。
- `Interval::meet(a, b)` 计算精确区间交集；`Interval::narrow(old, rhs)` 与 `Interval::narrow_with_thresholds(old, rhs, thresholds)` 在满足 `rhs <= narrowed <= old` 的前提下把无穷/阈值加宽边界向内收紧。

```moonbit
let i0 = @lattice.Interval::point(0L)
let i1 = @lattice.Lattice::join(i0, i0.add(@lattice.Interval::point(1L))) // [0, 1]
let w = @lattice.WideningLattice::widen(i0, i1) // [0, +infinity]: Range(lo=Some(0L), hi=None)
assert_true(w.contains(1_000_000L))
assert_false(w.contains(-1L))
```

---

## 代数公理检验器

如果你自己实现了 `Lattice`、`BoundedLattice`、`WideningLattice`，或者准备给 `Engine::register_lattice` 传入一个原始的非 `Bottom` 合并回调 `join`，可以在单元测试里直接用内置检验器做全面校验，第一时间揪出违背结合律、交换律或扩张性的 Bug：

```moonbit
let samples : Array[@lattice.Interval] = [
  @lattice.Interval::bottom(),
  @lattice.Interval::empty(),
  @lattice.Interval::point(0L),
  @lattice.Interval::range(lo=Some(-10L), hi=Some(10L)),
  @lattice.Interval::top(),
]
assert_eq(@lattice.check_bounded_lattice_laws(samples), None)
assert_eq(@lattice.check_widening_laws(samples), None)
```

内置检验器一览：
- `check_lattice_laws(samples)` — 检查幂等律、交换律、结合律、`bottom` 单位元以及 `leq` 一致性
- `check_bounded_lattice_laws(samples)` — 检查全部 `Lattice` 公理 + `top` 吸收律
- `check_widening_laws(samples)` / `check_widen_fn_laws(samples, widen_fn)` — 检查加宽扩张性：`a <= a.widen(b)` 且 `b <= a.widen(b)`
- `check_narrowing_laws(samples)` / `check_narrow_fn_laws(samples, narrow_fn)` — 检查窄化夹逼律（当 `rhs <= old` 时满足 `rhs <= narrow(old, rhs) <= old`）
- `check_meet_laws(samples, meet_fn)` — 检查交集幂等/交换/结合律、吸收律及偏序一致性
- `check_threshold_widening_laws(samples, thresholds)` — 检查阈值加宽扩张性、右单调性以及对无界加宽的精化关系
- `check_join_laws(samples, join_fn)` — 针对原始非 `Bottom` 合并回调函数 `(T, T) -> T`，检查幂等律、交换律与结合律

---

## 形式化 SMT 证明（`moon prove`）

除了上述运行期公理检验器，`datalog/lattice/laws.mbtp` 还通过 `moon -C datalog prove lattice` 直接对 `#proof_pure` 实现证明了 **41 条代数引理**（Linux CI `z3 4.13.3` 下实测 `47 goals proved`；Why3 子目标拆分数量会随 Z3 版本略有差异），并作为 `dev`/`main` 的强制阻断（blocking）Linux CI 门禁运行：

- **Z3 SMT 形式化证明**：`MinInt`、`MaxInt`、`BoolOr`、`BoolAnd` 与 `Flat[Int64]`（覆盖幂等律、交换律、结合律、`Bottom` 单位元、有界格 `Top` 吸收律、`leq`/`join` 一致性、`join` 上界以及 `Flat[Int64]` 偏序公理与 `join` 单调性）。
- **性质测试与差分测试**：`MinFloat`、`MaxFloat`、`ValSet[T]` 与 `Interval`（`join`、`meet`、外扩饱和算术、加宽、阈值加宽与窄化）通过 `test/lattice_test.mbt` 与 `scripts/lattice_diff.py` 全面验证。`Interval` 的 SMT 形式化引理受上游 MoonBit `moonc-prove` 对带标签枚举构造器 `Range(lo~, hi~)` 的限制（`#proof_pure` 函数体内触发 `Error [4207]`、`.mbtp` 模式匹配触发 `Error [3002]`），留待上游修复后在 `#106` 中补齐。

---

## 延伸阅读

- [`wehhew/latticelog` 包使用总览与速查手册](datalog-reference.md)
- [DSL 语义与 10 种格选型手册](02-dsl-and-lattices.md)
- [E006 单调性、分层与诊断排错](03-e006-and-diagnostics.md)
- [内核架构、Wasm32 预算与故障恢复](06-architecture-and-budgets.md)
