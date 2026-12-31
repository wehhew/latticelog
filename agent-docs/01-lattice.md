# Handbook 01: Standalone Lattice Library (`datalog/lattice/`)

## 1. Scope & Owned Files

Package `wehhew/latticelog/lattice` is a zero-dependency, standalone algebraic lattice library usable independently of the Datalog engine. Public ABI source of truth: [datalog/lattice/pkg.generated.mbti](../datalog/lattice/pkg.generated.mbti).

| File | Responsibility |
| :--- | :--- |
| `datalog/lattice/trait.mbt` | Core traits: `Lattice`, `BoundedLattice`, `WideningLattice`. |
| `datalog/lattice/builtins.mbt` | 9 built-in lifted lattices plus `Interval` arithmetic, `meet`, widening, and narrowing. |
| `datalog/lattice/extends.mbt` | `pub extend` declarations exporting `Eq::{equal}` as methods across 13 public types under `+implicit_impl_as_method` (`Lattice`/`BoundedLattice`/`WideningLattice` are `pub impl`s in `builtins.mbt`). |
| `datalog/lattice/laws.mbt` | 9 reusable algebraic law checkers and 4 violation enums (`LawViolation`, `NarrowLawViolation`, `MeetLawViolation`, `ThresholdWidenViolation`). |
| `datalog/lattice/laws.mbtp` | Formal `#proof_pure`-backed SMT lemmas (`MinInt`, `MaxInt`, `BoolOr`, `BoolAnd`, `Flat[Int64]`) verified by `moon -C datalog prove lattice`. |
| `datalog/lattice/laws_wbtest.mbt` | White-box parity tests checking `#proof_pure` helpers against `Lattice`/`Eq` trait impls. |
| `datalog/lattice/moon.pkg` | Package manifest (`proof_enabled = true`; imports only `core/builtin`, `core/debug`, `core/int64`). |
| `datalog/lattice/pkg.generated.mbti` | Generated public interface snapshot (regenerated via `moon -C datalog info`). |
| `datalog/lattice/README.md` | Standalone package documentation (must not contain relative links escaping `datalog/`). |

## 2. Core Data Structures & Control Flow

### Trait Hierarchy (`trait.mbt`)

- `Lattice`: requires `bottom() -> Self` and `join(Self, Self) -> Self`; provides default `leq(self, other) = self.join(other) == other`.
- `BoundedLattice : Lattice`: adds `top() -> Self`.
- `WideningLattice : Lattice`: requires `widen(self, other) -> Self`; provides default `narrow(self, _other) -> Self` returning `self` (identity).

### Built-in Lifted Lattices (`builtins.mbt`)

| Type | Representation | Ordering / Notes |
| :--- | :--- | :--- |
| `MinInt`, `MaxInt` | `pub(all) enum` (`Bottom \| Val(Int64)`) | `MinInt` joins with `min`; `MaxInt` joins with `max`. |
| `MinFloat`, `MaxFloat` | Read-only `pub enum` (`Bottom \| Val(Double)`) | Construct via `MinFloat::from_double` / `MaxFloat::from_double` (`-0.0 -> +0.0`; rejects `NaN`/`±Inf`). |
| `BoolOr` | `pub(all) enum` (`Bottom \| Val(Bool)`) | `Bottom < Val(false) < Val(true)`; `BoundedLattice` (`top = Val(true)`). |
| `BoolAnd` | `pub(all) enum` (`Bottom \| Val(Bool)`) | `Bottom < Val(true) < Val(false)`; `BoundedLattice` (`top = Val(false)`). |
| `Flat[T]` | `pub(all) enum` (`Bottom \| Const(T) \| Top`) | `BoundedLattice` (`top = Top`); distinct `Const`s join to `Top`. |
| `ValSet[T]` | Opaque `pub struct` (`priv elems : FixedArray[T]?`) | `Bottom < ValSet::empty() < { ... }`; sorted deduplicated backing `FixedArray` (WhyML-exportable for `moonc-prove`). |
| `Interval` | Read-only `pub enum` (`Bottom \| Empty \| Range(lo~, hi~)`) | `Bottom < Empty < Range <= Top = Range(lo=None, hi=None)`; smart constructors only. |

### `Interval` Arithmetic, Precision & Law Checkers (`builtins.mbt`, `laws.mbt`)

- Smart constructors: `Interval::bottom`, `Interval::empty`, `Interval::top`, `Interval::point`, `Interval::range`, `Interval::le`, `Interval::ge`, `Interval::lt`, `Interval::gt`.
- Arithmetic (`Interval::add`, `Interval::sub`, `Interval::mul`) maps endpoints to `ExtBound` (`NegInf | Fin(Int64) | PosInf`) and uses zero-allocation `UInt64` outer-saturating helpers (`sat_add_ext`, `sat_sub_ext`, `sat_mul_ext`, `abs_u64`).
- Precision operators: `Interval::meet`, `Interval::widen_with_thresholds`, `Interval::narrow` (wired into `WideningLattice for Interval`), and `Interval::narrow_with_thresholds`.
- Law checkers in `laws.mbt`: `check_lattice_laws`, `check_bounded_lattice_laws`, `check_widening_laws`, `check_join_laws`, `check_narrowing_laws`, `check_narrow_fn_laws`, `check_widen_fn_laws`, `check_meet_laws`, `check_threshold_widening_laws`.

## 3. Hard Invariants & Subtle Pitfalls

- **Strict lattice purity (`LatticePurityViolation`)**:
  - `datalog/lattice/` must NEVER import `wehhew/latticelog` (the root engine package) or forbidden core packages (`core/bigint`, `core/bench`, `core/quickcheck`). Enforced as a blocking rule in `tools/ci_audit/audit.mbt`.
- **Three-tier `Interval` ordering (`Bottom < Empty < Range <= Top`)**:
  - `Bottom` represents an absent/uninitialized key; `Empty` represents an unreachable/empty integer set; `Top` is `Range(lo=None, hi=None)`.
  - `join`: `Bottom` is identity over all values; `Empty` is identity over non-bottom values; `Range` takes `min(lo)` / `max(hi)`.
  - `meet`: `Bottom` absorbs everything (`Bottom`); `Empty` absorbs any non-bottom (`Empty`); disjoint ranges collapse to `Empty`.
  - Arithmetic (`add`/`sub`/`mul`): `Bottom` absorbs; `Empty` absorbs non-bottom; `0 * ±inf = 0` (exact zero beats infinity); finite overflow saturates outward to `NegInf`/`PosInf` without `BigInt` or signed overflow UB.
  - Smart-constructor normalization: `Interval::range(lo=Some(a), hi=Some(b))` with `a > b` returns `Empty`; `Interval::lt(@int64.MIN_VALUE)` and `Interval::gt(@int64.MAX_VALUE)` return `Empty`.
- **Cousot `Interval::narrow` vs Engine's `narrow.mbt` (CRITICAL DISTINCTION)**:
  - `Interval::narrow` (`datalog/lattice/builtins.mbt`) implements **textbook Cousot narrowing**: it only replaces infinite (`None`) endpoints of `self` with the corresponding endpoint of `other` (preserving finite bounds, guaranteed to terminate in at most 3 steps). `Interval::narrow_with_thresholds` additionally tightens finite bounds matching a threshold landmark.
  - By contrast, the Datalog engine's post-widening loop (`datalog/narrow.mbt` + `ValTable::interval_narrow` in `datalog/value_ops.mbt`) runs **bounded descending `meet`** for at most `EngineConfig.narrow_iterations` steps, tightening finite bounds as well because step count is explicitly bounded.
  - Never replace `Interval::narrow` with `meet` (that breaks infinite-chain termination for standalone callers) and never conflate the two in tests or docs.
- **Float canonicalization & read-only constructors**:
  - `MinFloat` and `MaxFloat` remain read-only `pub enum`s so external callers cannot forge `Val(NaN)`, `Val(Inf)`, or `Val(-0.0)`.
- **Blocking formal proofs (`laws.mbtp`)**:
  - `datalog/lattice/moon.pkg` sets `proof_enabled = true`; `laws.mbtp` proves 41 lemmas (`47 goals proved` on Linux CI `z3 4.13.3`; Why3 subgoal splitting varies slightly with Z3 version) across `MinInt`, `MaxInt`, `BoolOr`, `BoolAnd`, and `Flat[Int64]` via the blocking `prove` job in `.github/workflows/ci.yml`.
  - Keep `ValSet[T].elems` as `FixedArray[T]?` (not `Array[T]?`, which triggers `moonc-prove` `unbound type symbol 'array'`), keep `BoolOr`/`BoolAnd` `#proof_pure` equality using `if a { b } else { !b }`, and keep `Interval` SMT lemmas deferred until upstream `moonc-prove` fixes `Error [4207]` (`#proof_pure` body) and `Error [3002]` (`.mbtp` pattern match) on labelled enum constructor `Range(lo~, hi~)`.

## 4. Cross-Module Coupling

- **Dual `Interval` implementation**:
  - The engine mirrors `Interval` directly on unboxed 32-bit `ValId`s in `datalog/arith.mbt` (`interval_mul_bounds`) and `datalog/value_ops.mbt` (`ValTable::interval_join`, `ValTable::interval_meet`, `ValTable::interval_widen_thresholds`, `ValTable::interval_narrow`, `ValTable::interval_add`, `ValTable::interval_sub`, `ValTable::interval_mul`).
  - Any semantic change to `Interval` in `datalog/lattice/builtins.mbt` MUST be mirrored bit-for-bit in `datalog/arith.mbt`, `datalog/value_ops.mbt`, `datalog/oracle_wbtest.mbt` (which delegates to `@lattice.*`), and `scripts/lattice_diff.py`.
- **Method exports & `.mbti`**:
  - Adding a new public lattice type requires a matching `pub extend <Type> with Eq::{equal}` entry in `datalog/lattice/extends.mbt` and regenerating `datalog/lattice/pkg.generated.mbti` via `moon -C datalog info`.
- **Package README rules**:
  - `datalog/lattice/README.md` is audited by `BrokenPackageReadmeLink` (`tools/ci_audit/audit.mbt`); links to `docs/` must use full GitHub URLs (rewritten locally by `scripts/prepare_docs_site.py`).

## 5. Targeted Verification Commands

```bash
# Typecheck, prove, and test standalone lattice laws across targets
moon check --package-path datalog/lattice --deny-warn --target wasm-gc
moon -C datalog prove lattice
moon test datalog/lattice/laws_wbtest.mbt --target wasm-gc
moon test test/lattice_test.mbt --target wasm-gc
moon test test/lattice_test.mbt --target native

# Verify Interval parity with engine widening/narrowing and Python oracle
moon test test/stage9_test.mbt --target wasm-gc
moon -C tools/souffle_diff build --target js && python3 scripts/lattice_diff.py --seed 42 --rounds 100
```
