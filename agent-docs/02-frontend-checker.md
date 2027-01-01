# Handbook 02: Frontend, Static Type Checker & E006 Monotonicity (`datalog/` Ranks 0–4)

## 1. Scope & Owned Files

Covers DSL lexing, parsing, checked arithmetic helpers, built-in signature registry, two-pass static type unification, stratification, and domain-indexed E006 monotonicity checking. Public ABI source of truth: [datalog/pkg.generated.mbti](../datalog/pkg.generated.mbti).

| File | Rank | Responsibility |
| :--- | :---: | :--- |
| `datalog/error.mbt` | 0 | `ErrorKind` (`#non_exhaustive`), `Span`, `DatalogError` (`pub suberror`), `default_code` (`E001`–`E019`), `format_diagnostic()`, `suggest_closest()`. |
| `datalog/ast.mbt` | 0 | Public schema enums (`ColType`, `LatticeKind`, `AggOp`) and private AST nodes (`ProgramAst`, `RuleStmt`, `BodyItem`, `Expr`, `Pattern`). |
| `datalog/config.mbt` | 0 | `EngineConfig` (6 Wasm32 budgets + `widen_delay`, `enable_provenance`, `narrow_iterations`, `widen_thresholds`), `RunStats`, `LatticeOps`. |
| `datalog/arith.mbt` | 1 | Fixed-seed 32-bit hashing (`HASH_SEED`, `mix_u32`, `finalize_hash`, `hash_str_utf16`), checked `Int64`/`Double` math, `Interval` bound math, `parse_int64_ascii`. |
| `datalog/builtins.mbt` | 1 | `BuiltinOp`, `BuiltinSig`, `lookup_builtin_op`, `builtin_op_name`, `builtin_op_sig`, `builtin_op_arity`, `builtin_op_fixed_ret`, `lookup_builtin_arity`, `all_builtin_fn_names()`, `expr_can_skip()`. |
| `datalog/lexer.mbt` | 2 | UTF-16-aware `Lexer` / `Token` scanner tracking offsets, 1-based line & codepoint columns, `@` (`At`), `MinIntMagnitude`, and `tokenize_recovering`. |
| `datalog/check_types.mbt` | 2 | Public `RelSchema`, `StratumPlan`, `PlanSummary`, `RelDeclSpan`, `DiagnosticReport`; private `CheckEnv`, `ExprType`, `ValTone`, `CheckedProgram`, `unify_expr_type`, `check_expr_type`, `check_lattice_val_expr_type`, `resolve_rule_body_calls`. |
| `datalog/parser.mbt` | 3 | Depth-guarded recursive-descent + closure-free Pratt expression parser (`MAX_PARSE_DEPTH = 256`, `Parser::parse_binop_h`), `@rule("id")` attributes, and statement-recovering `parse_program_recovering`. |
| `datalog/e006.mbt` | 3 | `ValToneEnv`, domain-indexed `eval_expr_tone`, `check_rule_monotonicity`, `topo_sort_binds`, iterative `tarjan_scc`. |
| `datalog/check.mbt` | 4 | Orchestrates `check_program` & `check_program_diagnostics` (duplicate decls, `RelDeclSpan` capture, incremental rule validation, Pass 1 per-atom E006 edge labeling, SCC stratification, Pass 2 joint intra-SCC monotonicity) and `build_plan_summary`. |

## 2. Core Data Structures & Control Flow

- **Parsing (`lexer.mbt` -> `parser.mbt`)**:
  - `parse_program(src)` is pure and mutates zero engine state, returning `ProgramAst` (declarations with `name_span`, ground facts, rules with optional `@rule("id")` `name`) with UTF-16 `Span`s and 1-based codepoint columns.
  - `parse_program_recovering(src, errs)` uses `tokenize_recovering` and statement-level sync (`.` or `rel`/`lat`/`@`) to collect multiple independent syntax errors in one pass without swallowing subsequent statements.
- **Static Checking (`check.mbt` + `check_types.mbt` + `e006.mbt`)**:
  - `check_program(ast, existing_schemas, existing_rules, env)` validates both fresh programs and incremental `load_program` extensions (merging new declarations and rules with existing ones).
  - `validate_program_diagnostics` (`datalog/lib.mbt`) runs recovering lex/parse + `check_program_diagnostics`, deduplicating Pass-1/Pass-2 E006 per rule, sorting diagnostics deterministically by `(offset, length, code, message)`, and preserving `decl_spans` even when rules fail.
  - **Per-rule checking (`check_program` + `check_expr_type`)**:
    1. Binds variables from `PosAtom`s (order-independent across body items).
    2. Topologically orders the unified `LetBind ∪ AggBind` dependency DAG via `topo_sort_binds` (`e006.mbt`; cycles or unbound variables fail with `UnboundVariable` `E002`).
    3. Runs two-pass type unification (`unify_expr_type`, `check_expr_type`, `check_lattice_val_expr_type`) over `ExprType` (`Scalar | Flat | TopLit | Custom`) across `PosAtom`s, binds, `NegAtom`s, boolean `Filter`s, and head expressions.
  - **Stratification & two-pass E006**:
    1. **Pass 1** labels every rule dependency edge as weak (`PosAtom` monotone) or strict (`NegAtom`, `AggBind`, or per-atom `E006` non-monotone read).
    2. Iterative `tarjan_scc` (`e006.mbt`) condenses the dependency graph into topological strata. Any strict edge inside an SCC raises `StratificationCycle` (`E003`) or `NonMonotoneLatticeRead` (`E006`), preferring to blame `is_new` rules on incremental loads.
    3. **Pass 2** runs `check_rule_monotonicity` on every rule in a recursive SCC to catch joint multi-atom non-monotonicity across same-stratum lattice reads.

## 3. Hard Invariants & Subtle Pitfalls

### Error Codes (`datalog/error.mbt`)

| Code | `ErrorKind` | Trigger |
| :---: | :--- | :--- |
| `E001`–`E005` | `Syntax`, `UnboundVariable`, `StratificationCycle`, `TypeMismatch`, `UnknownRelation` | Lex/parse, range restriction, negative/agg cycles, types, unknown relation. |
| `E006`–`E009` | `NonMonotoneLatticeRead`, `UnknownLattice`, `UnknownFunction`, `DuplicateDeclaration` | Unsafe same-SCC lattice read, missing registry entry, redeclaration. |
| `E010`–`E012` | `DivisionByZero`, `IntegerOverflow`, `FloatNonFinite` | Checked `Int64`/`Double` runtime arithmetic faults. |
| `E013`–`E016` | `InvalidJson`, `JsonPrecisionError`, `DecodeError`, `InvalidLatticeResult` | JSON syntax/type, `> ±(2^53-1)` lossy number, decode, bad custom `widen`/`narrow`. |
| `E017`–`E019` | `ResourceLimitExceeded`, `EngineAborted`, `ProvenanceDisabled` | 6 Wasm32 budgets, aborted transaction lock, `explain()` with provenance off. |

### Parser, Arithmetic & Config Guards

- **Parser (`parser.mbt`)**:
  - `MAX_PARSE_DEPTH = 256` bounds nested expressions; `Parser::parse_binop_h` implements closure-free Pratt precedence (`||` 1 < `&&` 2 < comparisons/`in`/`not in` 3 non-associative < `+-` 4 < `*/%` 5).
  - `MinIntMagnitude` (`9223372036854775808`) is ONLY valid immediately after unary `-` to form `@int64.MIN_VALUE` without overflow.
  - Unary `not <expr>` is forbidden inside expressions (boolean negation uses `!`; keyword `not` is reserved for stratified relation negation `not Rel(...)` and binary `not in`).
- **Checked arithmetic & fixed-seed hashing (`arith.mbt`)**:
  - `HASH_SEED = 0x811C_9DC5U`, prime `0x0100_0193U`, and Murmur3 finalizer (`0x85EB_CA6BU` / `0xC2B2_AE35U`) guarantee identical hash layouts across all 4 targets.
  - `checked_div_i64` / `checked_mod_i64` explicitly guard `b == 0` (`E010`) and `@int64.MIN_VALUE / -1` or `% -1` (`E011`).
  - `canon_float` maps `-0.0 -> +0.0` and rejects `NaN`/`±Inf` (`E012`); `checked_double_to_int64` checks `[-2^63, 2^63)` before truncation.
- **Config normalization (`config.mbt`)**:
  - `EngineConfig::new` clamps negative values to `0`, and deduplicates + sorts `widen_thresholds` ascending for binary search in `datalog/value_ops.mbt`.

### Exact E006 Monotonicity Rules (`datalog/e006.mbt`)

- `ValTone` is domain-indexed: `Discrete | Mono(LatticeKind) | NonMono`.
- `Unary(Not)` (`!e`): maps `Mono(BoolAnd) -> Mono(BoolOr)`; all other `Mono(_)` (including `Mono(BoolOr)`) become `NonMono`.
- **Kleene 3VL skip hazard**: `expr_can_skip` (`builtins.mbt`) flags `flat_unwrap`, `iv_lo`, `iv_hi`, and `parse_int`. `e006.mbt` rejects `(And, Mono(BoolOr))` and `(Or, Mono(BoolAnd))` whenever `expr_can_skip(l) || expr_can_skip(r)`, because `Skip` can break monotonicity.
- `Eq` (`==`) permits only `== true` on `Mono(BoolOr)`, `== false` on `Mono(BoolAnd)`, and `== Top` on `Mono(Flat(_))`.
- Legal same-SCC `Interval` predicates: `iv_lo_le`, `iv_hi_ge`, `iv_contains` (`Mono(Interval), Discrete -> Mono(BoolOr)`) and `iv_not_empty` (`Mono(Interval) -> Mono(BoolOr)`). Conversely, `iv_is_empty`, `iv_is_bounded`, `iv_lo`, and `iv_hi` are `NonMono`.
- `flat_add`, `flat_sub`, `flat_mul` accept ONLY `Mono(Flat(Int))` or `Mono(Flat(Float))` — **`Mono(Flat(Any))` is rejected as `NonMono`** so type mismatches cannot violate monotonicity.
- `Filter` requires `Discrete` or `Mono(BoolOr)` — bare `Mono(BoolAnd)` in a filter is rejected (`E006`).
- Set operations: `is_subset(Discrete, Mono(SetUnion)) -> Mono(BoolOr)`; `diff(Mono(SetUnion), Discrete) -> Mono(SetUnion)`; `size(Mono(SetUnion)) -> Mono(MaxInt)`.

## 4. Cross-Module Coupling

- **Built-in registry synchronization**: every built-in function in `datalog/builtins.mbt` (`all_builtin_fn_names()`) MUST exist in:
  1. `datalog/e006.mbt` (exact `ValTone` transfer rule),
  2. `datalog/eval.mbt` (`eval_builtin0`–`eval_builtin3`, `eval_custom_call`),
  3. `datalog/oracle_wbtest.mbt` (`RefOracle` evaluator),
  4. `editors/vscode/syntaxes/latticelog.tmLanguage.json` (sorted longest-first; verified by `tests/test_vscode_grammar.py`).
- **Skip & fallibility parity**: any new `Skip`-producing builtin MUST be added to `expr_can_skip` (`builtins.mbt`), `e006.mbt`, and `plan.mbt` (`plan_expr_can_error` / `compiled_expr_can_error`).
- **Public enum exhaustiveness**: `ColType`, `LatticeKind`, `AggOp`, and `ErrorKind` are `#non_exhaustive` in `datalog/pkg.generated.mbti`.

## 5. Targeted Verification Commands

```bash
# Frontend, E006, Stage 9 interval E006, and Stage 10 builtin/skip parity tests
moon test test/frontend_test.mbt --target wasm-gc
moon test test/stage9_test.mbt --target wasm-gc
moon test test/stage10_test.mbt --target wasm-gc
moon test datalog/stage10_wbtest.mbt --target wasm-gc

# Verify VS Code TextMate grammar matches all_builtin_fn_names() longest-first
python3 -m unittest tests/test_vscode_grammar.py -v
```
