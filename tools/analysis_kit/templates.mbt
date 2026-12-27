///|
/// Isolated static-analysis and Rattle-style dataflow rule templates.
///
/// Frontends emit JSON IR rows matching the schemas documented on each
/// `*_program()` function, then run the corresponding helper with
/// `enable_provenance=true`. Each template is a self-contained Lattice
/// Datalog program that passes `@latticelog.validate_program`.

///|
/// Canonical taint-propagation IR + `SetUnion` rules with label-specific sanitization.
///
/// Input relations (`load_json_str_rows` object keys match column names):
/// - `Source(var: Str, label: Str)` — introduce taint label `label` at `var`
/// - `Assign(dst: Str, src: Str)` — copy taint from `src` to `dst`
/// - `CallArg(callee_param: Str, arg: Str)` — copy taint from actual `arg` to formal `callee_param`
/// - `Sanitized(var: Str, label: Str)` — sanitize only `label` on `var` (never washes unrelated labels)
/// - `Sink(sink: Str, var: Str, label: Str, file: Str, line: Int)` — sensitive use of `var` for `label` at `(file, line)`
///
/// Derived:
/// - `lat SanitizedSet(var: Str; clean: SetUnion)` (Stratum 0)
/// - `lat Taint(var: Str; labels: SetUnion)` (Stratum 1, propagated via monotone `diff(labels, clean)`)
/// - `rel TaintAlert(sink: Str, var: Str, label: Str, file: Str, line: Int)` when a sink observes a non-sanitized label
const TAINT_ANALYSIS_DSL : String =
  #|// =========================================================================
  #|// Label-specific taint propagation (SetUnion + stratified SanitizedSet diff).
  #|// Facts are loaded via load_json_str_rows.
  #|// =========================================================================
  #|rel Source(var: Str, label: Str).
  #|rel Assign(dst: Str, src: Str).
  #|rel CallArg(callee_param: Str, arg: Str).
  #|rel Sanitized(var: Str, label: Str).
  #|rel Sink(sink: Str, var: Str, label: Str, file: Str, line: Int).
  #|
  #|lat SanitizedSet(var: Str; clean: SetUnion).
  #|lat Taint(var: Str; labels: SetUnion).
  #|rel TaintAlert(sink: Str, var: Str, label: Str, file: Str, line: Int).
  #|
  #|// Stratum 0: aggregate all labels explicitly sanitized on each variable.
  #|SanitizedSet(v; set[lab]) :- Sanitized(v, lab).
  #|
  #|// Stratum 1: seed unsanitized source labels; strip only labels in `SanitizedSet`
  #|// via monotone `diff(labels, clean)` so sanitizing `xss` never washes `sqli`.
  #|Taint(v; set[lab]) :- Source(v, lab), not Sanitized(v, lab).
  #|
  #|Taint(dst; labels) :-
  #|  Assign(dst, src), Taint(src; labels), not SanitizedSet(dst; _).
  #|Taint(dst; rem) :-
  #|  Assign(dst, src), Taint(src; labels), SanitizedSet(dst; clean),
  #|  let rem = diff(labels, clean), size(rem) > 0.
  #|
  #|Taint(param; labels) :-
  #|  CallArg(param, arg), Taint(arg; labels), not SanitizedSet(param; _).
  #|Taint(param; rem) :-
  #|  CallArg(param, arg), Taint(arg; labels), SanitizedSet(param; clean),
  #|  let rem = diff(labels, clean), size(rem) > 0.
  #|
  #|// Stratum 2: cross-stratum alert carrying exact sink label and source coordinates.
  #|TaintAlert(sink, v, lab, file, line) :-
  #|  Sink(sink, v, lab, file, line), Taint(v; labels), lab in labels.

///|
/// Canonical intraprocedural constant-propagation IR + `Flat<Int>` rules.
///
/// Input relations:
/// - `ConstDef(var: Str, k: Int)` — `var` defined as constant `k` (multiple defs join)
/// - `Copy(dst: Str, src: Str)` — `dst = src`
/// - `Add(dst: Str, lhs: Str, rhs: Str)` — `dst = lhs + rhs` via `flat_add`
/// - `Sub(dst: Str, lhs: Str, rhs: Str)` — `dst = lhs - rhs` via `flat_sub`
/// - `Mul(dst: Str, lhs: Str, rhs: Str)` — `dst = lhs * rhs` via `flat_mul`
///
/// Derived:
/// - `lat Val(var: Str; c: Flat<Int>)`
/// - `rel Folded(var: Str, k: Int)` when `var` is a single known constant
/// - `rel ConstConflict(var: Str)` when conflicting defs join to `Top`
const CONST_PROP_DSL : String =
  #|// =========================================================================
  #|// Intraprocedural constant propagation (Flat<Int>).
  #|// =========================================================================
  #|rel ConstDef(var: Str, k: Int).
  #|rel Copy(dst: Str, src: Str).
  #|rel Add(dst: Str, lhs: Str, rhs: Str).
  #|rel Sub(dst: Str, lhs: Str, rhs: Str).
  #|rel Mul(dst: Str, lhs: Str, rhs: Str).
  #|
  #|lat Val(var: Str; c: Flat<Int>).
  #|rel Folded(var: Str, k: Int).
  #|rel ConstConflict(var: Str).
  #|
  #|Val(v; flat(k)) :- ConstDef(v, k).
  #|Val(dst; c) :- Copy(dst, src), Val(src; c).
  #|Val(dst; flat_add(va, vb)) :- Add(dst, lhs, rhs), Val(lhs; va), Val(rhs; vb).
  #|Val(dst; flat_sub(va, vb)) :- Sub(dst, lhs, rhs), Val(lhs; va), Val(rhs; vb).
  #|Val(dst; flat_mul(va, vb)) :- Mul(dst, lhs, rhs), Val(lhs; va), Val(rhs; vb).
  #|
  #|// `!is_top` / `flat_unwrap` / `is_top` are NonMono on a still-changing Flat
  #|// value, so extraction lives in a strictly higher stratum.
  #|Folded(v, k) :- Val(v; c), !is_top(c), let k = flat_unwrap(c).
  #|ConstConflict(v) :- Val(v; c), is_top(c).

///|
/// Canonical bounded-loop interval IR + `Interval` widening/narrowing rules.
///
/// Input relations:
/// - `LoopInit(var: Str, start: Int)` — counter initial value
/// - `LoopBound(var: Str, limit: Int)` — loop guard `var <= limit` (`iv_le`)
/// - `LoopStep(var: Str, delta: Int)` — counter increment
/// - `ArrayLen(site: Str, max_idx: Int)` — last valid 0-based index at `site`
/// - `ArrayAccess(site: Str, var: Str, file: Str, line: Int)` — `site` indexes with `var` at `(file, line)`
/// - `DivOp(site: Str, divisor: Str, file: Str, line: Int)` — `site` divides by `divisor` at `(file, line)`
///
/// Derived:
/// - `lat Bound(var: Str; r: Interval)`
/// - `rel OutOfBoundsAlert(site: Str, var: Str, file: Str, line: Int)`
/// - `rel DivZeroAlert(site: Str, divisor: Str, file: Str, line: Int)`
///
/// Run with `interval_bounds_config()`:
/// `widen_delay=2`, `widen_thresholds=[0L, 16L, 64L, 128L]`, `narrow_iterations=4`.
const INTERVAL_BOUNDS_DSL : String =
  #|// =========================================================================
  #|// Bounded loop interval analysis (Interval + iv_meet guard narrowing).
  #|// EngineConfig: widen_delay=2, widen_thresholds=[0,16,64,128], narrow_iterations=4.
  #|// =========================================================================
  #|rel LoopInit(var: Str, start: Int).
  #|rel LoopBound(var: Str, limit: Int).
  #|rel LoopStep(var: Str, delta: Int).
  #|rel ArrayLen(site: Str, max_idx: Int).
  #|rel ArrayAccess(site: Str, var: Str, file: Str, line: Int).
  #|rel DivOp(site: Str, divisor: Str, file: Str, line: Int).
  #|
  #|lat Bound(var: Str; r: Interval).
  #|rel OutOfBoundsAlert(site: Str, var: Str, file: Str, line: Int).
  #|rel DivZeroAlert(site: Str, divisor: Str, file: Str, line: Int).
  #|
  #|Bound(v; iv_point(start)) :- LoopInit(v, start).
  #|
  #|// Guard narrowing inside the recursive SCC: meet the current range with
  #|// `(-inf, limit]` before adding the discrete step. `iv_le(limit)` is safe
  #|// because `limit` is an EDB Int, not an active same-SCC lattice value.
  #|Bound(v; iv_add(iv_meet(r, iv_le(limit)), iv_point(delta))) :-
  #|  Bound(v; r), LoopBound(v, limit), LoopStep(v, delta).
  #|
  #|// Cross-stratum OOB: negative index, or hi > max_idx (checked as hi >= max_idx+1).
  #|OutOfBoundsAlert(site, v, file, line) :-
  #|  ArrayAccess(site, v, file, line), Bound(v; r), iv_lo_le(r, -1).
  #|OutOfBoundsAlert(site, v, file, line) :-
  #|  ArrayAccess(site, v, file, line), ArrayLen(site, max_idx), Bound(v; r),
  #|  max_idx < 9223372036854775807,
  #|  let next = max_idx + 1,
  #|  iv_hi_ge(r, next).
  #|
  #|// Cross-stratum division-by-zero alert when converged divisor interval contains 0.
  #|DivZeroAlert(site, v, file, line) :-
  #|  DivOp(site, v, file, line), Bound(v; r), iv_contains(r, 0).

///|
/// Canonical Rattle-style resource-lifecycle IR + CFG reachability rules.
///
/// Input relations:
/// - `CfgEdge(from: Str, to: Str)` — control-flow successor
/// - `Acquire(node: Str, res: Str)` — resource `res` acquired at `node`
/// - `Use(node: Str, res: Str)` — resource used at `node`
/// - `Release(node: Str, res: Str)` — resource released at `node`
/// - `FuncExit(node: Str)` — function-exit CFG node
///
/// Derived:
/// - `rel Held(node: Str, res: Str)` — may-be-live after `node`
/// - `rel Released(node: Str, res: Str)` — may-be-released and not re-acquired
/// - `rel UseAfterRelease(node: Str, res: Str)`
/// - `rel DoubleRelease(node: Str, res: Str)`
/// - `rel MayLeak(exit_node: Str, res: Str)` — live at `FuncExit` with no kill
const RESOURCE_LIFECYCLE_DSL : String =
  #|// =========================================================================
  #|// Rattle-inspired resource lifecycle (CFG reachability + stratified not).
  #|// Events are modeled on distinct CFG nodes; Acquire/Use/Release/FuncExit.
  #|// =========================================================================
  #|rel CfgEdge(from: Str, to: Str).
  #|rel Acquire(node: Str, res: Str).
  #|rel Use(node: Str, res: Str).
  #|rel Release(node: Str, res: Str).
  #|rel FuncExit(node: Str).
  #|
  #|rel Held(node: Str, res: Str).
  #|rel Released(node: Str, res: Str).
  #|rel UseAfterRelease(node: Str, res: Str).
  #|rel DoubleRelease(node: Str, res: Str).
  #|rel MayLeak(exit_node: Str, res: Str).
  #|
  #|// May-liveness: acquire seeds Held; flow continues unless this node releases.
  #|Held(n, r) :- Acquire(n, r).
  #|Held(to, r) :- Held(from, r), CfgEdge(from, to), not Release(to, r).
  #|
  #|// May-released: release seeds Released; flow continues unless this node acquires.
  #|Released(n, r) :- Release(n, r).
  #|Released(to, r) :- Released(from, r), CfgEdge(from, to), not Acquire(to, r).
  #|
  #|UseAfterRelease(n, r) :- Use(n, r), Released(n, r).
  #|DoubleRelease(n, r) :-
  #|  Release(n, r), CfgEdge(prev, n), Released(prev, r), not Acquire(n, r).
  #|
  #|// Leak: resource still Held at a FuncExit (Held already encodes an unkilled
  #|// path from Acquire to exit, avoiding O(|V|^2) Reach and stale Acquire attribution).
  #|MayLeak(exit, r) :- FuncExit(exit), Held(exit, r).

///|
/// Returns the taint-propagation Lattice Datalog template.
pub fn taint_analysis_program() -> String {
  TAINT_ANALYSIS_DSL
}

///|
/// Returns the constant-propagation Lattice Datalog template.
pub fn const_prop_program() -> String {
  CONST_PROP_DSL
}

///|
/// Returns the bounded-loop interval-analysis Lattice Datalog template.
pub fn interval_bounds_program() -> String {
  INTERVAL_BOUNDS_DSL
}

///|
/// Returns the Rattle-style resource-lifecycle Lattice Datalog template.
pub fn resource_lifecycle_program() -> String {
  RESOURCE_LIFECYCLE_DSL
}

///|
/// Statically validates `taint_analysis_program()`.
pub fn validate_taint_analysis() -> @latticelog.PlanSummary raise @latticelog.DatalogError {
  @latticelog.validate_program(TAINT_ANALYSIS_DSL)
}

///|
/// Statically validates `const_prop_program()`.
pub fn validate_const_prop() -> @latticelog.PlanSummary raise @latticelog.DatalogError {
  @latticelog.validate_program(CONST_PROP_DSL)
}

///|
/// Statically validates `interval_bounds_program()`.
pub fn validate_interval_bounds() -> @latticelog.PlanSummary raise @latticelog.DatalogError {
  @latticelog.validate_program(INTERVAL_BOUNDS_DSL)
}

///|
/// Statically validates `resource_lifecycle_program()`.
pub fn validate_resource_lifecycle() -> @latticelog.PlanSummary raise @latticelog.DatalogError {
  @latticelog.validate_program(RESOURCE_LIFECYCLE_DSL)
}

///|
/// Provenance-enabled config for taint / const-prop / resource templates.
pub fn provenance_config() -> @latticelog.EngineConfig {
  @latticelog.EngineConfig::new(enable_provenance=true)
}

///|
/// Provenance-enabled Interval config required by `interval_bounds_program()`.
pub fn interval_bounds_config() -> @latticelog.EngineConfig {
  @latticelog.EngineConfig::new(
    enable_provenance=true,
    widen_delay=2,
    widen_thresholds=[0L, 16L, 64L, 128L],
    narrow_iterations=4,
  )
}

///|
fn parse_ir_root(
  facts_json : String,
) -> Map[String, Json] raise @latticelog.DatalogError {
  let parsed = @json.parse(facts_json, preserve_number_repr=true) catch {
    e =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "failed to parse analysis IR JSON: \{e}",
      )
  }
  match parsed {
    Object(m) => m
    _ =>
      raise @latticelog.DatalogError::make(
        InvalidJson,
        "analysis IR facts root must be a JSON object",
      )
  }
}

///|
fn load_ir_tables(
  eng : @latticelog.Engine,
  tables : Map[String, Json],
  rels : Array[String],
) -> Unit raise @latticelog.DatalogError {
  let unknown : Array[String] = []
  tables.each(fn(k, _v) {
    if !rels.contains(k) {
      unknown.push(k)
    }
  })
  if unknown.length() > 0 {
    unknown.sort()
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "unknown analysis IR table '\{unknown[0]}'",
    )
  }
  for rel in rels {
    match tables.get(rel) {
      Some(rows) => ignore(eng.load_json_rows(rel, rows, strict_keys=true))
      None => ()
    }
  }
}

///|
fn run_template(
  program : String,
  facts_json : String,
  rels : Array[String],
  config : @latticelog.EngineConfig,
) -> @latticelog.Engine raise @latticelog.DatalogError {
  let tables = parse_ir_root(facts_json)
  let eng = @latticelog.Engine::new(config~)
  eng.load_program(program)
  load_ir_tables(eng, tables, rels)
  ignore(eng.run())
  eng
}

///|
/// Loads taint IR JSON, runs `taint_analysis_program()` with provenance, returns the engine.
pub fn run_taint_analysis(
  facts_json : String,
) -> @latticelog.Engine raise @latticelog.DatalogError {
  run_template(
    TAINT_ANALYSIS_DSL,
    facts_json,
    ["Source", "Assign", "CallArg", "Sanitized", "Sink"],
    provenance_config(),
  )
}

///|
/// Loads constant-propagation IR JSON, runs `const_prop_program()` with provenance.
pub fn run_const_prop(
  facts_json : String,
) -> @latticelog.Engine raise @latticelog.DatalogError {
  run_template(
    CONST_PROP_DSL,
    facts_json,
    ["ConstDef", "Copy", "Add", "Sub", "Mul"],
    provenance_config(),
  )
}

///|
/// Loads interval IR JSON, runs `interval_bounds_program()` with widening/narrowing + provenance.
pub fn run_interval_bounds(
  facts_json : String,
) -> @latticelog.Engine raise @latticelog.DatalogError {
  run_template(
    INTERVAL_BOUNDS_DSL,
    facts_json,
    ["LoopInit", "LoopBound", "LoopStep", "ArrayLen", "ArrayAccess", "DivOp"],
    interval_bounds_config(),
  )
}

///|
/// Loads resource-lifecycle IR JSON, runs `resource_lifecycle_program()` with provenance.
pub fn run_resource_lifecycle(
  facts_json : String,
) -> @latticelog.Engine raise @latticelog.DatalogError {
  run_template(
    RESOURCE_LIFECYCLE_DSL,
    facts_json,
    ["CfgEdge", "Acquire", "Use", "Release", "FuncExit"],
    provenance_config(),
  )
}
