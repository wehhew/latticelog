///|
/// Returns the library version string.
pub fn version() -> String {
  "0.1.0"
}

///|
/// Parses, validates (Range Restriction E002, stratification E003, static
/// column types, and two-pass E006 monotonicity), and returns the static
/// execution plan summary for a Datalog program.
pub fn validate_program(source : StringView) -> PlanSummary raise DatalogError {
  let ast = parse_program(source.to_owned())
  let checked = check_program(ast, [], [], empty_check_env())
  let compiled = compile_program(checked, new_val_table())
  build_plan_summary(
    checked,
    compiled.index_reg.format_summary(checked.schemas),
  )
}
