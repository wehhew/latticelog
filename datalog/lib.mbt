///|
/// Returns the library version string.
pub fn version() -> String {
  "0.1.0"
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
  let ast = parse_program(source.to_owned())
  let checked = check_program(ast, [], [], empty_check_env())
  let compiled = compile_program(checked, new_val_table())
  build_plan_summary(
    checked,
    compiled.index_reg.format_summary(checked.schemas),
  )
}
