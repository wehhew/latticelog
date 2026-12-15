# `wehhew/latticelog`

Modern Lattice Datalog engine in pure MoonBit 1.0 (zero external dependencies, `wasm-gc` / `wasm` / `js` / `native`).

- `wehhew/latticelog/lattice`: reusable `Lattice`, `BoundedLattice`, and `WideningLattice` traits, 9 uniformly lifted built-in lattices (`MinInt`, `MaxInt`, `MinFloat`, `MaxFloat`, `BoolOr`, `BoolAnd`, `Flat[T]`, `Interval`, `ValSet[T]`), saturating `Interval` arithmetic, and algebraic law checkers.
- `wehhew/latticelog`: DSL parser, order-independent static type checker, two-pass E006 monotonicity stratifier, and (upcoming in Stages 4–6) semi-naive fixpoint engine, why-provenance DAG, and `RowView`/JSON integration.

See the workspace [`README.md`](../README.md) and [`README.zh-CN.md`](../README.zh-CN.md) for architecture and verification details.
