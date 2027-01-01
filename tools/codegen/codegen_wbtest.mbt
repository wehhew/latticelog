///|
fn expect_codegen_err(dsl : String) -> String {
  try {
    ignore(generate_moonbit_bindings(dsl))
    "UNEXPECTED_OK"
  } catch {
    e => e.code()
  }
}

///|
fn expect_codegen_err_with(
  dsl : String,
  custom_lattices~ : ArrayView[String] = [],
  custom_fns~ : ArrayView[(String, Int32, Bool)] = [],
) -> String {
  try {
    ignore(generate_moonbit_bindings(dsl, custom_lattices~, custom_fns~))
    "UNEXPECTED_OK"
  } catch {
    e => e.code()
  }
}

///|
test "pure relations map Int/Float/Bool/Str/Set/Interval/Any" {
  let src = generate_moonbit_bindings(
    "rel Pure(i: Int, f: Float, b: Bool, s: Str, st: Set, iv: Interval, a: Any).",
  )
  assert_true(src.contains("pub(all) struct PureRow {"))
  assert_true(src.contains("  i : Int64"))
  assert_true(src.contains("  f : Double"))
  assert_true(src.contains("  b : Bool"))
  assert_true(src.contains("  s : String"))
  assert_true(src.contains("  st : @latticelog.Value"))
  assert_true(src.contains("  iv : @latticelog.Value"))
  assert_true(src.contains("  a : @latticelog.Value"))
  assert_true(src.contains("    i: rv.get_int64(0),"))
  assert_true(src.contains("    f: rv.get_float(1),"))
  assert_true(src.contains("    b: rv.get_bool(2),"))
  assert_true(src.contains("    s: rv.get_str(3),"))
  assert_true(src.contains("    st: rv.get_value(4),"))
  assert_true(src.contains("    iv: rv.get_value(5),"))
  assert_true(src.contains("    a: rv.get_value(6),"))
  assert_true(src.contains("pub fn add_pure("))
  assert_true(src.contains("pub fn query_pure("))
  assert_true(src.contains("engine.query_typed_rows(\"Pure\")"))
}

///|
test "lattice relations map MinInt/BoolOr/SetUnion/Interval/Flat and custom" {
  let src = generate_moonbit_bindings(
    (
      #|lat Dist(u: Str, v: Str; best: Min<Int>).
      #|lat Flag(k: Str; on: BoolOr).
      #|lat Reach(n: Str; members: SetUnion).
      #|lat Bounds(x: Str; iv: Interval).
      #|lat ConstS(k: Str; v: Flat<Str>).
      #|lat Flags(k: Str; m: BitOr).
    ),
    custom_lattices=["BitOr"],
  )
  assert_true(src.contains("pub(all) struct DistRow {"))
  assert_true(src.contains("  best : Int64"))
  assert_true(src.contains("    best: rv.get_int64(2),"))
  assert_true(src.contains("pub(all) struct FlagRow {"))
  assert_true(src.contains("  on : Bool"))
  assert_true(src.contains("    on: rv.get_bool(1),"))
  assert_true(src.contains("pub(all) struct ReachRow {"))
  assert_true(src.contains("  members : @latticelog.Value"))
  assert_true(src.contains("pub(all) struct BoundsRow {"))
  assert_true(src.contains("  iv : @latticelog.Value"))
  assert_true(src.contains("pub(all) struct ConstSRow {"))
  assert_true(src.contains("  v : @latticelog.Value"))
  assert_true(src.contains("pub(all) struct FlagsRow {"))
  assert_true(src.contains("  m : @latticelog.Value"))
  assert_true(src.contains("pub fn add_dist("))
  assert_true(src.contains("pub fn query_flags("))
}

///|
test "custom_fns metadata is forwarded into validate_program_with" {
  let src = generate_moonbit_bindings(
    (
      #|lat Flags(k: Str; m: BitOr).
      #|Flags("a"; mk_flag(1)).
    ),
    custom_lattices=["BitOr"],
    custom_fns=[("mk_flag", 1, true)],
  )
  assert_true(src.contains("pub(all) struct FlagsRow {"))
  assert_eq(
    expect_codegen_err_with(
      "lat Flags(k: Str; m: BitOr). Flags(\"a\"; mk_flag(1)).",
      custom_lattices=["BitOr"],
    ),
    "E008",
  )
}

///|
test "reserved keyword columns and PascalCase snake_case helpers" {
  let src = generate_moonbit_bindings(
    "rel PathNode(type: Str, match: Int, nodeName: Str).",
  )
  assert_true(src.contains("pub(all) struct PathNodeRow {"))
  assert_true(src.contains("  type_ : String"))
  assert_true(src.contains("  match_ : Int64"))
  assert_true(src.contains("  nodeName : String"))
  assert_true(src.contains("    type_: rv.get_str(0),"))
  assert_true(src.contains("    match_: rv.get_int64(1),"))
  assert_true(src.contains("    nodeName: rv.get_str(2),"))
  assert_true(src.contains("pub fn add_path_node("))
  assert_true(src.contains("pub fn query_path_node("))
  // `in` is a Datalog lexer keyword, so it cannot appear as a column name.
  // The sanitizer still escapes the MoonBit reserved word for identifier safety.
  assert_eq(sanitize_ident("in"), "in_")
  assert_eq(sanitize_ident("type"), "type_")
  assert_eq(sanitize_ident("match"), "match_")
  assert_eq(to_snake_case("PathNode"), "path_node")
  assert_eq(to_snake_case("HTTPServer"), "http_server")
  assert_eq(helper_suffix("PathNode"), "path_node")
}

///|
test "MaxInt/MinFloat/BoolAnd lattices and 0-arity/0-key relations" {
  let src = generate_moonbit_bindings(
    (
      #|rel HasCycle().
      #|lat Peak(; hi: Max<Int>).
      #|lat Floor(k: Str; lo: Min<Float>).
      #|lat Ceil(k: Str; hi: Max<Float>).
      #|lat AllOn(k: Str; v: BoolAnd).
    ),
  )
  assert_true(src.contains("pub(all) struct HasCycleRow {"))
  assert_true(src.contains("pub impl @latticelog.FromRow for HasCycleRow with fn from_row(_rv) {"))
  assert_true(src.contains("  HasCycleRow::{  }"))
  assert_true(src.contains("pub fn add_has_cycle("))
  assert_true(
    src.contains(
      "engine.add_fact(\"HasCycle\", ([] : Array[@latticelog.Value]))",
    ),
  )
  assert_true(src.contains("  hi : Int64"))
  assert_true(src.contains("  lo : Double"))
  assert_true(src.contains("pub(all) struct AllOnRow {"))
  assert_true(src.contains("  v : Bool"))
}

///|
test "lowercase Datalog relation names become uppercase MoonBit types" {
  let src = generate_moonbit_bindings("rel edge(u: Str, v: Str).")
  assert_true(src.contains("pub(all) struct EdgeRow {"))
  assert_true(src.contains("pub fn add_edge("))
  assert_true(src.contains("engine.query_typed_rows(\"edge\")"))
  assert_eq(to_pascal_case("edge"), "Edge")
  assert_eq(to_pascal_case("path_node"), "PathNode")
  assert_eq(row_type_name("HTTPServer"), "HTTPServerRow")
}

///|
test "generated output is deterministic across repeated invocations" {
  let dsl =
    #|rel Link(u: Str, v: Str, cost: Int).
    #|lat Dist(u: Str, v: Str; best: Min<Int>).
    #|Link("s", "a", 5).
    #|Dist(u, v; c) :- Link(u, v, c).
  let a = generate_moonbit_bindings(dsl)
  let b = generate_moonbit_bindings(dsl)
  assert_eq(a, b)
  assert_true(a.contains("pub(all) struct LinkRow {"))
  assert_true(a.contains("pub(all) struct DistRow {"))
}

///|
test "invalid DSL errors propagate as E001 and E006" {
  assert_eq(expect_codegen_err("rel A("), "E001")
  assert_eq(
    expect_codegen_err("lat B(k: Str; v: BoolAnd). B(k; false) :- B(k; v), v."),
    "E006",
  )
}

///|
#derive(Eq, @debug.Debug)
struct LinkRow {
  u : String
  v : String
  cost : Int64
}

///|
impl @latticelog.FromRow for LinkRow with fn from_row(rv) {
  { u: rv.get_str(0), v: rv.get_str(1), cost: rv.get_int64(2) }
}

///|
fn add_link(
  engine : @latticelog.Engine,
  u : String,
  v : String,
  cost : Int64,
) -> Bool raise @latticelog.DatalogError {
  engine.add_fact("Link", [Str(u), Str(v), Int(cost)])
}

///|
fn query_link(
  engine : @latticelog.Engine,
) -> Array[LinkRow] raise @latticelog.DatalogError {
  engine.query_typed_rows("Link")
}

///|
#derive(Eq, @debug.Debug)
struct DistRow {
  u : String
  v : String
  best : Int64
}

///|
impl @latticelog.FromRow for DistRow with fn from_row(rv) {
  { u: rv.get_str(0), v: rv.get_str(1), best: rv.get_int64(2) }
}

///|
fn query_dist(
  engine : @latticelog.Engine,
) -> Array[DistRow] raise @latticelog.DatalogError {
  engine.query_typed_rows("Dist")
}

///|
#derive(Eq, @debug.Debug)
struct HasCycleRow {
}

///|
impl @latticelog.FromRow for HasCycleRow with fn from_row(_rv) {
  HasCycleRow::{  }
}

///|
fn add_has_cycle(
  engine : @latticelog.Engine,
) -> Bool raise @latticelog.DatalogError {
  engine.add_fact("HasCycle", ([] : Array[@latticelog.Value]))
}

///|
fn query_has_cycle(
  engine : @latticelog.Engine,
) -> Array[HasCycleRow] raise @latticelog.DatalogError {
  engine.query_typed_rows("HasCycle")
}

///|
test "compiled FromRow sample round-trips against a real Engine" {
  let dsl =
    #|rel Link(u: Str, v: Str, cost: Int).
    #|lat Dist(u: Str, v: Str; best: Min<Int>).
    #|rel HasCycle().
    #|Dist(u, v; c) :- Link(u, v, c).
    #|Dist(u, w; d + c) :- Dist(u, v; d), Link(v, w, c).
  let generated = generate_moonbit_bindings(dsl)
  assert_true(generated.contains("pub(all) struct LinkRow {"))
  assert_true(generated.contains("  u : String"))
  assert_true(generated.contains("  v : String"))
  assert_true(generated.contains("  cost : Int64"))
  assert_true(
    generated.contains(
      "pub impl @latticelog.FromRow for LinkRow with fn from_row(rv) {",
    ),
  )
  assert_true(generated.contains("    u: rv.get_str(0),"))
  assert_true(generated.contains("    v: rv.get_str(1),"))
  assert_true(generated.contains("    cost: rv.get_int64(2),"))
  assert_true(generated.contains("pub fn add_link("))
  assert_true(generated.contains("pub fn query_link("))
  assert_true(generated.contains("pub(all) struct DistRow {"))
  assert_true(generated.contains("  best : Int64"))
  assert_true(generated.contains("    best: rv.get_int64(2),"))
  assert_true(generated.contains("pub fn query_dist("))
  assert_true(generated.contains("  HasCycleRow::{  }"))

  let eng = @latticelog.Engine::new()
  eng.load_program(dsl)
  assert_true(add_link(eng, "s", "a", 5L))
  assert_true(add_link(eng, "a", "t", 5L))
  assert_true(add_link(eng, "s", "t", 20L))
  assert_true(add_has_cycle(eng))
  ignore(eng.run())
  let links = query_link(eng)
  assert_eq(links, [
    { u: "a", v: "t", cost: 5L },
    { u: "s", v: "a", cost: 5L },
    { u: "s", v: "t", cost: 20L },
  ])
  let dists = query_dist(eng)
  assert_eq(dists, [
    { u: "a", v: "t", best: 5L },
    { u: "s", v: "a", best: 5L },
    { u: "s", v: "t", best: 10L },
  ])
  let flags = query_has_cycle(eng)
  assert_eq(flags, [HasCycleRow::{  }])
}

///|
test "generated add_* avoids unnecessary @latticelog prefix, engine param clash, uppercase cols, and sanitized collisions" {
  let dsl =
    #|rel Job(engine: Str, status: Int).
    #|rel EdgeCap(From: Str, To: Str).
    #|rel DupCol(type: Str, type_: Int).
  let src = generate_moonbit_bindings(dsl)
  assert_false(src.contains("@latticelog.Int("))
  assert_false(src.contains("@latticelog.Str("))
  assert_false(src.contains("@latticelog.Float("))
  assert_false(src.contains("@latticelog.Bool("))
  assert_true(src.contains("  eng_ : @latticelog.Engine,"))
  assert_true(src.contains("  eng_.add_fact(\"Job\", ["))
  assert_true(src.contains("    Str(engine),"))
  assert_true(src.contains("    Int(status),"))
  assert_true(src.contains("  from : String"))
  assert_true(src.contains("  to : String"))
  assert_true(src.contains("  type_ : String"))
  assert_true(src.contains("  type__2 : Int64"))
}

///|
test "issue #91: all 113 MoonBit 1.0 keywords and reserved words are escaped" {
  let all_113 : Array[String] = [
    // 39 existing
    "as", "async", "break", "catch", "const", "continue", "derive", "else", "enum",
    "extern", "false", "fn", "for", "guard", "if", "impl", "in", "is", "let",
    "loop", "match", "module", "mut", "noraise", "priv", "pub", "raise", "return",
    "struct", "suberror", "test", "trait", "true", "try", "type", "typealias",
    "using", "while", "with",
    // 19 hard parse errors
    "and", "declare", "defer", "enumview", "errdefer", "extend", "extenum", "import",
    "letrec", "lexmatch", "lexscan", "nobreak", "nocancel", "proof_assert",
    "proof_let", "readonly", "throw", "var", "where",
    // 30 [0035] reserved words listed in issue #91
    "abstract", "alias", "assert", "await", "comptime", "do", "dyn", "export",
    "final", "local", "macro", "method", "move", "namespace", "override",
    "package", "protected", "recur", "ref", "resume", "sealed", "static",
    "super", "typeof", "unsafe", "use", "virtual", "void", "volatile", "yield",
    // 24 additional live moonc v1.0.0-rc3 [0035] reserved words
    "anyframe", "anytype", "asm", "assume", "atomic", "constructor", "define",
    "downcast", "dynclass", "dynobj", "dynrec", "finally", "include", "inherit",
    "isnot", "lazy", "member", "mixin", "noasync", "opaque", "orelse",
    "threadlocal", "unreachable", "upcast",
    // 1 defensive wildcard token
    "_",
  ]
  assert_eq(all_113.length(), 113)
  for kw in all_113 {
    assert_true(is_moonbit_keyword(kw))
    assert_eq(sanitize_ident(kw), "\{kw}_")
  }
  assert_eq(sanitize_field_ident("_"), "__")
  // Real-world analysis_kit (`var`), mcp_sbom_audit (`ref`), and moonc rc3 (`member`/`include`/`define`/`lazy`) columns
  let src = generate_moonbit_bindings(
    (
      #|rel Taint(var: Str, var_: Int, ref: Str, alias: Str, method: Str, member: Str, include: Str, define: Str, lazy: Bool).
    ),
  )
  assert_true(src.contains("  var_ : String"))
  assert_true(src.contains("  var__2 : Int64"))
  assert_true(src.contains("  ref_ : String"))
  assert_true(src.contains("  alias_ : String"))
  assert_true(src.contains("  method_ : String"))
  assert_true(src.contains("  member_ : String"))
  assert_true(src.contains("  include_ : String"))
  assert_true(src.contains("  define_ : String"))
  assert_true(src.contains("  lazy_ : Bool"))
}

///|
test "issue #91: cross-relation PascalCase and snake_case collisions are deterministically deduplicated" {
  let dsl =
    #|rel FooBar(a: Int).
    #|rel foo_bar(b: Str).
    #|rel _foo(c: Int).
    #|rel Foo(d: Bool).
    #|rel foo(e: Float).
    #|rel A_B(f: Int).
    #|rel AB(g: Str).
    #|rel var(x: Int).
    #|rel var_(y: Str).
    #|rel Flag().
    #|rel flag().
  let src = generate_moonbit_bindings(dsl)
  // Struct names disambiguated
  assert_true(src.contains("pub(all) struct FooBarRow {"))
  assert_true(src.contains("pub(all) struct FooBarRow_2 {"))
  assert_true(src.contains("pub(all) struct FooRow {"))
  assert_true(src.contains("pub(all) struct FooRow_2 {"))
  assert_true(src.contains("pub(all) struct FooRow_3 {"))
  assert_true(src.contains("pub(all) struct ABRow {"))
  assert_true(src.contains("pub(all) struct ABRow_2 {"))
  assert_true(src.contains("pub(all) struct VarRow {"))
  assert_true(src.contains("pub(all) struct VarRow_2 {"))
  assert_true(src.contains("pub(all) struct FlagRow {"))
  assert_true(src.contains("pub(all) struct FlagRow_2 {"))
  // Helper functions disambiguated while preserving original DSL relation strings
  assert_true(src.contains("pub fn add_foo_bar("))
  assert_true(src.contains("pub fn add_foo_bar_2("))
  assert_true(src.contains("pub fn query_foo_bar("))
  assert_true(src.contains("pub fn query_foo_bar_2("))
  assert_true(src.contains("pub fn add_foo("))
  assert_true(src.contains("pub fn add_foo_2("))
  assert_true(src.contains("pub fn add_var_("))
  assert_true(src.contains("pub fn add_var__2("))
  assert_true(src.contains("engine.query_typed_rows(\"FooBar\")"))
  assert_true(src.contains("engine.query_typed_rows(\"foo_bar\")"))
  assert_true(src.contains("engine.query_typed_rows(\"_foo\")"))
  assert_true(src.contains("engine.query_typed_rows(\"Foo\")"))
  assert_true(src.contains("engine.query_typed_rows(\"foo\")"))
  assert_true(src.contains("engine.query_typed_rows(\"A_B\")"))
  assert_true(src.contains("engine.query_typed_rows(\"AB\")"))
}

///|
test "issue #99: MoonBit codegen emits #derive(Eq, @debug.Debug), retract_key_* and explain_*" {
  let dsl =
    #|rel Edge(src: Str, dst: Str).
    #|lat Dist(u: Str, v: Str; best: Min<Int>).
    #|rel Flag().
    #|lat GlobalMax(; best: Max<Int>).
  let src = generate_moonbit_bindings(dsl)
  assert_true(src.contains("#derive(Eq, @debug.Debug)\npub(all) struct EdgeRow {"))
  assert_true(src.contains("#derive(Eq, @debug.Debug)\npub(all) struct DistRow {"))
  assert_true(src.contains("#derive(Eq, @debug.Debug)\npub(all) struct FlagRow {"))
  assert_true(src.contains("pub fn retract_key_edge("))
  assert_true(src.contains("engine.retract_key(\"Edge\", ["))
  assert_true(src.contains("pub fn explain_edge("))
  assert_true(src.contains(") -> @json.Json? raise @latticelog.DatalogError {"))
  assert_true(src.contains("engine.explain(\"Edge\", ["))
  // Lattice retract_key_* and explain_* MUST take only key columns (u, v), not lattice col (best)
  assert_true(src.contains("pub fn retract_key_dist(\n  engine : @latticelog.Engine,\n  u : String,\n  v : String,\n) -> Bool raise @latticelog.DatalogError {"))
  assert_true(src.contains("pub fn explain_dist(\n  engine : @latticelog.Engine,\n  u : String,\n  v : String,\n) -> @json.Json? raise @latticelog.DatalogError {"))
  // 0-key relations and 0-key lattices pass empty Value array
  assert_true(src.contains("pub fn retract_key_flag(\n  engine : @latticelog.Engine,\n) -> Bool raise @latticelog.DatalogError {"))
  assert_true(src.contains("engine.retract_key(\"Flag\", ([] : Array[@latticelog.Value]))"))
  assert_true(src.contains("engine.explain(\"GlobalMax\", ([] : Array[@latticelog.Value]))"))
}

///|
test "issue #99: TypeScript codegen emits ValSet, IntervalValue, Float and object-arg wrappers" {
  let dsl =
    #|rel Edge(src: Str, dst: Str, weight: Float, class: Int).
    #|lat Reach(node: Str; tags: SetUnion).
    #|lat Bounds(v: Str; iv: Interval).
    #|lat ConstVal(k: Str; val: Flat<Int>).
    #|rel Flag().
  let ts = generate_typescript_bindings(dsl)
  assert_true(ts.contains("from \"@latticelog/core\""))
  assert_true(ts.contains("export interface EdgeRow {"))
  assert_true(ts.contains("  readonly weight: number;"))
  assert_true(ts.contains("  readonly class_: bigint;"))
  assert_true(ts.contains("export interface ReachRow {"))
  assert_true(ts.contains("  readonly tags: ValSet;"))
  assert_true(ts.contains("export interface BoundsRow {"))
  assert_true(ts.contains("  readonly iv: IntervalValue;"))
  assert_true(ts.contains("export interface ConstValRow {"))
  assert_true(ts.contains("  readonly val: DatalogValue;"))
  assert_true(ts.contains("export function addEdge(engine: Engine, row: EdgeRow): boolean"))
  assert_true(ts.contains("float(row.weight)"))
  assert_true(ts.contains("export function retractKeyEdge(engine: Engine, key: EdgeKey, options?: KeyOptions): boolean"))
  assert_true(ts.contains("export function queryEdge(engine: Engine): EdgeRow[]"))
  assert_true(ts.contains("export function explainEdge(engine: Engine, key: EdgeKey, options?: KeyOptions): ProofDag | null"))
  assert_true(ts.contains("export function retractKeyFlag(engine: Engine, options?: KeyOptions): boolean"))
  assert_true(ts.contains("export function explainFlag(engine: Engine, options?: KeyOptions): ProofDag | null"))
}

