// 【文件说明】公开入口：版本号与纯静态校验接口。
// - `validate_program` / `validate_program_with` 只做解析与静态检查
//   （E002 范围受限、E003 分层、列类型、两遍 E006 单调性），不执行任何规则，
//   适合放进单元测试里，在 CI 阶段提前拦截写错的规则。

///|
/// Returns the library version string.
pub fn version() -> String {
  "0.2.0"
}

///|
/// Parses, validates (Range Restriction E002, stratification E003, static
/// column types, and two-pass E006 monotonicity), and returns the static
/// execution plan summary for a Datalog program, optionally declaring
/// custom lattice names and custom function `(name, arity, is_monotone)` metadata
/// without constructing runtime closures.
///
/// ```mbt check
/// test {
///   let plan = @latticelog.validate_program_with(
///     (
///       #|lat Flags(k: Str; m: BitOr).
///       #|Flags("a"; mk_flag(1)).
///     ),
///     custom_lattices=["BitOr"],
///     custom_fns=[("mk_flag", 1, true)],
///   )
///   assert_eq(plan.relations.length(), 1)
///   assert_eq(plan.fact_count, 1)
/// }
/// ```
pub fn validate_program_with(
  source : StringView,
  custom_lattices~ : ArrayView[String] = [],
  custom_fns~ : ArrayView[(String, Int32, Bool)] = [],
) -> PlanSummary raise DatalogError {
  let env = empty_check_env()
  for lname in custom_lattices {
    if lname.length() == 0 {
      raise DatalogError::type_mismatch("custom lattice name must not be empty")
    }
    if is_builtin_lattice_name(lname) || env.custom_lattices.contains(lname) {
      raise DatalogError::make(
        DuplicateDeclaration,
        "lattice `\{lname}` is already registered or built-in",
      )
    }
    env.custom_lattices[lname] = true
  }
  for entry in custom_fns {
    let (fname, arity, is_monotone) = entry
    if fname.length() == 0 {
      raise DatalogError::type_mismatch(
        "custom function name must not be empty",
      )
    }
    if arity < 0 {
      raise DatalogError::type_mismatch(
        "function `\{fname}` arity must be non-negative",
      )
    }
    if lookup_builtin_arity(fname) is Some(_) || env.custom_fns.contains(fname) {
      raise DatalogError::make(
        DuplicateDeclaration,
        "function `\{fname}` conflicts with an existing function or relation",
      )
    }
    env.custom_fns[fname] = (arity, is_monotone)
  }
  let ast = parse_program(source.to_owned())
  let checked = check_program(ast, [], [], env)
  let compiled = compile_program(checked, new_val_table())
  build_plan_summary(
    checked,
    compiled.index_reg.format_summary(checked.schemas),
  )
}

///|
/// Parses, validates (Range Restriction E002, stratification E003, static
/// column types, and two-pass E006 monotonicity), and returns the static
/// execution plan summary for a Datalog program.
///
/// ```mbt check
/// test {
///   let plan = @latticelog.validate_program(
///     (
///       #|rel Edge(u: Str, v: Str).
///       #|rel Reach(u: Str, v: Str).
///       #|Reach(u, v) :- Edge(u, v).
///       #|Reach(u, w) :- Reach(u, v), Edge(v, w).
///     ),
///   )
///   assert_eq(plan.rule_count, 2)
///   assert_eq(plan.strata.length(), 2)
/// }
/// ```
pub fn validate_program(source : StringView) -> PlanSummary raise DatalogError {
  validate_program_with(source)
}
