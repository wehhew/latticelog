// 【文件说明】公开入口：版本号与纯静态校验接口。
// - `validate_program` / `validate_program_with` 只做解析与静态检查
//   （E002 范围受限、E003 分层、列类型、两遍 E006 单调性），不执行任何规则，
//   适合放进单元测试里，在 CI 阶段提前拦截写错的规则。

///|
/// Returns the library version string.
pub fn version() -> String {
  "0.3.0"
}

///|
fn populate_check_env(
  custom_lattices : ArrayView[String],
  custom_fns : ArrayView[(String, Int32, Bool)],
  errs : Array[DatalogError]?,
) -> CheckEnv raise DatalogError {
  let record_err = fn(err : DatalogError) -> Unit raise DatalogError {
    match errs {
      Some(list) => list.push(err)
      None => raise err
    }
  }
  let env = empty_check_env()
  for lname in custom_lattices {
    if lname.length() == 0 {
      record_err(
        DatalogError::type_mismatch("custom lattice name must not be empty"),
      )
      continue
    }
    if is_builtin_lattice_name(lname) || env.has_lattice(lname) {
      record_err(
        DatalogError::make(
          DuplicateDeclaration,
          "lattice `\{lname}` is already registered or built-in",
        ),
      )
      continue
    }
    env.add_lattice(lname)
  }
  for entry in custom_fns {
    let (fname, arity, is_monotone) = entry
    if fname.length() == 0 {
      record_err(
        DatalogError::type_mismatch("custom function name must not be empty"),
      )
      continue
    }
    if arity < 0 {
      record_err(
        DatalogError::type_mismatch(
          "function `\{fname}` arity must be non-negative",
        ),
      )
      continue
    }
    if lookup_builtin_arity(fname) is Some(_) || env.has_fn(fname) {
      record_err(
        DatalogError::make(
          DuplicateDeclaration,
          "function `\{fname}` conflicts with an existing function or relation",
        ),
      )
      continue
    }
    env.add_fn(fname, arity, is_monotone)
  }
  env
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
  let env = populate_check_env(custom_lattices, custom_fns, None)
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

///|
fn compare_diagnostics(a : DatalogError, b : DatalogError) -> Int32 {
  let a_off = match a.span() {
    Some(s) => s.offset
    None => 2_147_483_647
  }
  let b_off = match b.span() {
    Some(s) => s.offset
    None => 2_147_483_647
  }
  let c0 = a_off.compare(b_off)
  if c0 != 0 {
    return c0
  }
  let a_len = match a.span() {
    Some(s) => s.length
    None => 0
  }
  let b_len = match b.span() {
    Some(s) => s.length
    None => 0
  }
  let c1 = a_len.compare(b_len)
  if c1 != 0 {
    return c1
  }
  let c2 = a.code().lexical_compare(b.code())
  if c2 != 0 {
    return c2
  }
  a.message().lexical_compare(b.message())
}

///|
/// Parses and statically validates a Datalog program in a single pass,
/// collecting multiple independent syntax, type, stratification (E003), and
/// monotonicity (E006) diagnostics along with exact `rel`/`lat` declaration
/// spans (retained even when rules fail).
///
/// Diagnostics are deterministically sorted by source span offset and code
/// identically across all 4 targets. When `diagnostics` is empty, `plan` holds
/// the compiled `PlanSummary`.
pub fn validate_program_diagnostics(
  source : StringView,
  custom_lattices~ : ArrayView[String] = [],
  custom_fns~ : ArrayView[(String, Int32, Bool)] = [],
) -> DiagnosticReport {
  let errs : Array[DatalogError] = []
  let env = populate_check_env(custom_lattices, custom_fns, Some(errs)) catch {
    err => {
      errs.push(err)
      empty_check_env()
    }
  }
  let ast = parse_program_recovering(source.to_owned(), errs)
  let (checked_opt, decl_spans) = check_program_diagnostics(ast, env, errs)
  let plan : PlanSummary? = if errs.is_empty() {
    match checked_opt {
      Some(checked) =>
        try {
          let compiled = compile_program(checked, new_val_table())
          Some(
            build_plan_summary(
              checked,
              compiled.index_reg.format_summary(checked.schemas),
            ),
          )
        } catch {
          err => {
            errs.push(err)
            None
          }
        }
      None => None
    }
  } else {
    None
  }
  errs.sort_by(compare_diagnostics)
  let deduped : Array[DatalogError] = Array(capacity=errs.length())
  for e in errs {
    if deduped.is_empty() || deduped[deduped.length() - 1] != e {
      deduped.push(e)
    }
  }
  { plan, diagnostics: deduped, decl_spans, }
}
