///|
/// Isolated, deterministic MoonBit binding generator for Lattice Datalog programs.
///
/// Consumes `@latticelog.validate_program_with` and emits strongly-typed
/// `FromRow` structs plus `add_*` / `query_*` engine wrappers.

///|
fn is_ascii_upper(u : UInt16) -> Bool {
  u >= 'A' && u <= 'Z'
}

///|
fn is_ascii_lower(u : UInt16) -> Bool {
  u >= 'a' && u <= 'z'
}

///|
fn is_ascii_digit(u : UInt16) -> Bool {
  u >= '0' && u <= '9'
}

///|
fn ascii_lower_unit(u : UInt16) -> UInt16 {
  if is_ascii_upper(u) {
    (u.to_int() + 32).to_uint16()
  } else {
    u
  }
}

///|
fn ascii_upper_unit(u : UInt16) -> UInt16 {
  if is_ascii_lower(u) {
    (u.to_int() - 32).to_uint16()
  } else {
    u
  }
}

///|
fn write_unit(buf : StringBuilder, u : UInt16) -> Unit {
  buf.write_char(u.to_int().unsafe_to_char())
}

///|
/// Complete MoonBit 1.0 keyword and reserved-word table (113 words: 39 original
/// + 19 hard parse-error keywords + 30 `[0035]` reserved words from issue #91
/// + 24 additional live `moonc v1.0.0-rc3` `[0035]` reserved words + `_`) that
/// cannot appear as bare identifiers under `moonc --deny-warn`.
fn is_moonbit_keyword(name : String) -> Bool {
  match name {
    "_"
    | "abstract"
    | "alias"
    | "and"
    | "anyframe"
    | "anytype"
    | "as"
    | "asm"
    | "assert"
    | "assume"
    | "async"
    | "atomic"
    | "await"
    | "break"
    | "catch"
    | "comptime"
    | "const"
    | "constructor"
    | "continue"
    | "declare"
    | "defer"
    | "define"
    | "derive"
    | "do"
    | "downcast"
    | "dyn"
    | "dynclass"
    | "dynobj"
    | "dynrec"
    | "else"
    | "enum"
    | "enumview"
    | "errdefer"
    | "export"
    | "extend"
    | "extenum"
    | "extern"
    | "false"
    | "final"
    | "finally"
    | "fn"
    | "for"
    | "guard"
    | "if"
    | "impl"
    | "import"
    | "in"
    | "include"
    | "inherit"
    | "is"
    | "isnot"
    | "lazy"
    | "let"
    | "letrec"
    | "lexmatch"
    | "lexscan"
    | "local"
    | "loop"
    | "macro"
    | "match"
    | "member"
    | "method"
    | "mixin"
    | "module"
    | "move"
    | "mut"
    | "namespace"
    | "noasync"
    | "nobreak"
    | "nocancel"
    | "noraise"
    | "opaque"
    | "orelse"
    | "override"
    | "package"
    | "priv"
    | "proof_assert"
    | "proof_let"
    | "protected"
    | "pub"
    | "raise"
    | "readonly"
    | "recur"
    | "ref"
    | "resume"
    | "return"
    | "sealed"
    | "static"
    | "struct"
    | "suberror"
    | "super"
    | "test"
    | "threadlocal"
    | "throw"
    | "trait"
    | "true"
    | "try"
    | "type"
    | "typealias"
    | "typeof"
    | "unreachable"
    | "unsafe"
    | "upcast"
    | "use"
    | "using"
    | "var"
    | "virtual"
    | "void"
    | "volatile"
    | "where"
    | "while"
    | "with"
    | "yield" => true
    _ => false
  }
}

///|
/// Escapes MoonBit reserved keywords with a trailing `_`.
fn sanitize_ident(name : String) -> String {
  if is_moonbit_keyword(name) {
    "\{name}_"
  } else {
    name
  }
}

///|
/// Sanitizes a Datalog column name into a valid MoonBit field / parameter name.
///
/// MoonBit field and parameter names must start with a lowercase ASCII letter
/// or `_`. Uppercase-leading names (e.g. `From`, `NodeName`) are converted to
/// `snake_case`, while already lowercase-leading names (e.g. `nodeName`) stay
/// intact before keyword escaping.
fn sanitize_field_ident(name : String) -> String {
  if name.length() == 0 {
    return "col_"
  }
  let first = name.unsafe_get(0)
  let base = if is_ascii_upper(first) {
    to_snake_case(name)
  } else if is_ascii_lower(first) || first == '_' {
    name
  } else {
    "col_\{name}"
  }
  sanitize_ident(base)
}

///|
/// Deduplicates generated MoonBit identifiers deterministically (`foo`, `foo_2`, `foo_3`, ...).
fn dedup_ident(base : String, used : Array[String]) -> String {
  if !used.contains(base) {
    used.push(base)
    return base
  }
  let mut idx = 2
  while true {
    let cand = "\{base}_\{idx}"
    if !used.contains(cand) {
      used.push(cand)
      return cand
    }
    idx = idx + 1
  }
  base
}

///|
/// Converts PascalCase / camelCase / snake_case identifiers to `snake_case`.
fn to_snake_case(name : String) -> String {
  let n = name.length()
  if n == 0 {
    return name
  }
  let buf = StringBuilder(capacity=n + 4)
  for i = 0; i < n; i = i + 1 {
    let u = name.unsafe_get(i)
    if is_ascii_upper(u) {
      if i > 0 {
        let prev = name.unsafe_get(i - 1)
        let prev_sep = prev == '_'
        let prev_lower_or_digit = is_ascii_lower(prev) || is_ascii_digit(prev)
        let next_lower = i + 1 < n && is_ascii_lower(name.unsafe_get(i + 1))
        if !prev_sep &&
          (prev_lower_or_digit || (is_ascii_upper(prev) && next_lower)) {
          buf.write_char('_')
        }
      }
      write_unit(buf, ascii_lower_unit(u))
    } else {
      write_unit(buf, u)
    }
  }
  buf.to_string()
}

///|
/// Converts a Datalog relation name into a MoonBit type identifier stem.
///
/// MoonBit type names must start with an uppercase ASCII letter, so `edge`
/// becomes `Edge` and `path_node` becomes `PathNode`.
fn to_pascal_case(name : String) -> String {
  let n = name.length()
  if n == 0 {
    return "Rel"
  }
  let buf = StringBuilder(capacity=n)
  let mut cap_next = true
  let mut wrote = false
  for i = 0; i < n; i = i + 1 {
    let u = name.unsafe_get(i)
    if u == '_' {
      cap_next = true
      continue
    }
    if cap_next {
      write_unit(buf, ascii_upper_unit(u))
      cap_next = false
    } else {
      write_unit(buf, u)
    }
    wrote = true
  }
  if !wrote {
    return "Rel"
  }
  let raw = buf.to_string()
  let first = raw.unsafe_get(0)
  if is_ascii_upper(first) {
    raw
  } else {
    "R\{raw}"
  }
}

///|
fn helper_suffix(rel_name : String) -> String {
  sanitize_ident(to_snake_case(rel_name))
}

///|
fn row_type_name(rel_name : String) -> String {
  "\{to_pascal_case(rel_name)}Row"
}

///|
/// Maps a `ColType` to a generated MoonBit field type.
///
/// `ColType` is `#non_exhaustive` in `v0.2.x`, so unknown variants fall back
/// to `@latticelog.Value`.
fn col_type_moonbit(ty : @latticelog.ColType) -> String {
  match ty {
    Int => "Int64"
    Float => "Double"
    Bool => "Bool"
    Str => "String"
    Set | Interval | Any => "@latticelog.Value"
    @latticelog.ColType::.. => "@latticelog.Value"
  }
}

///|
/// Maps a `LatticeKind` to a generated MoonBit field type.
///
/// `LatticeKind` is `#non_exhaustive` in `v0.2.x`, so unknown variants fall
/// back to `@latticelog.Value`.
fn lattice_kind_moonbit(kind : @latticelog.LatticeKind) -> String {
  match kind {
    MinInt | MaxInt => "Int64"
    MinFloat | MaxFloat => "Double"
    BoolOr | BoolAnd => "Bool"
    Flat(_) => "@latticelog.Value"
    SetUnion | Interval | Custom(_) => "@latticelog.Value"
    @latticelog.LatticeKind::.. => "@latticelog.Value"
  }
}

///|
fn getter_for_moonbit_type(mb_ty : String) -> String {
  match mb_ty {
    "Int64" => "get_int64"
    "Double" => "get_float"
    "Bool" => "get_bool"
    "String" => "get_str"
    _ => "get_value"
  }
}

///|
fn wrap_value_expr(mb_ty : String, param : String) -> String {
  match mb_ty {
    "Int64" => "Int(\{param})"
    "Double" => "Float(\{param})"
    "Bool" => "Bool(\{param})"
    "String" => "Str(\{param})"
    _ => param
  }
}

///|
priv struct GenField {
  name : String
  mb_ty : String
}

///|
fn collect_fields(rel : @latticelog.RelSchema) -> Array[GenField] {
  let fields : Array[GenField] = Array(capacity=rel.key_cols.length() + 1)
  let used : Array[String] = Array(capacity=rel.key_cols.length() + 1)
  for col in rel.key_cols {
    let fname = dedup_ident(sanitize_field_ident(col.0), used)
    fields.push({ name: fname, mb_ty: col_type_moonbit(col.1) })
  }
  match rel.lattice {
    Some((lat_col, lat_kind)) => {
      let fname = dedup_ident(sanitize_field_ident(lat_col), used)
      fields.push({ name: fname, mb_ty: lattice_kind_moonbit(lat_kind) })
    }
    None => ()
  }
  fields
}

///|
fn write_struct(
  buf : StringBuilder,
  type_name : String,
  rel_name : String,
  fields : Array[GenField],
) -> Unit {
  buf.write_string("///|\n")
  buf.write_string("/// Typed `FromRow` snapshot for relation `\{rel_name}`.\n")
  buf.write_string("#derive(Eq, @debug.Debug)\n")
  buf.write_string("pub(all) struct \{type_name} {\n")
  for field in fields {
    buf.write_string("  \{field.name} : \{field.mb_ty}\n")
  }
  buf.write_string("}\n\n")
}

///|
fn write_from_row(
  buf : StringBuilder,
  type_name : String,
  fields : Array[GenField],
) -> Unit {
  buf.write_string("///|\n")
  if fields.length() == 0 {
    buf.write_string(
      "pub impl @latticelog.FromRow for \{type_name} with fn from_row(_rv) {\n",
    )
    buf.write_string("  \{type_name}::{  }\n")
  } else {
    buf.write_string(
      "pub impl @latticelog.FromRow for \{type_name} with fn from_row(rv) {\n",
    )
    buf.write_string("  {\n")
    for i = 0; i < fields.length(); i = i + 1 {
      let field = fields[i]
      let getter = getter_for_moonbit_type(field.mb_ty)
      buf.write_string("    \{field.name}: rv.\{getter}(\{i}),\n")
    }
    buf.write_string("  }\n")
  }
  buf.write_string("}\n\n")
}

///|
fn pick_engine_param(fields : Array[GenField]) -> String {
  let mut has_engine = false
  for f in fields {
    if f.name == "engine" {
      has_engine = true
      break
    }
  }
  if !has_engine {
    return "engine"
  }
  let mut cand = "eng_"
  let mut idx = 2
  while true {
    let mut clash = false
    for f in fields {
      if f.name == cand {
        clash = true
        break
      }
    }
    if !clash {
      return cand
    }
    cand = "eng_\{idx}"
    idx = idx + 1
  }
  "eng_"
}

///|
fn write_add_fn(
  buf : StringBuilder,
  rel_name : String,
  suffix : String,
  fields : Array[GenField],
) -> Unit {
  let eng_param = pick_engine_param(fields)
  buf.write_string("///|\n")
  buf.write_string(
    "/// Inserts one `\{rel_name}` fact through `@latticelog.Engine::add_fact`.\n",
  )
  buf.write_string("pub fn add_\{suffix}(\n")
  buf.write_string("  \{eng_param} : @latticelog.Engine,\n")
  for field in fields {
    buf.write_string("  \{field.name} : \{field.mb_ty},\n")
  }
  buf.write_string(") -> Bool raise @latticelog.DatalogError {\n")
  if fields.length() == 0 {
    buf.write_string(
      "  \{eng_param}.add_fact(\"\{rel_name}\", ([] : Array[@latticelog.Value]))\n",
    )
  } else {
    buf.write_string("  \{eng_param}.add_fact(\"\{rel_name}\", [\n")
    for field in fields {
      buf.write_string("    \{wrap_value_expr(field.mb_ty, field.name)},\n")
    }
    buf.write_string("  ])\n")
  }
  buf.write_string("}\n\n")
}

///|
fn write_retract_key_fn(
  buf : StringBuilder,
  rel_name : String,
  suffix : String,
  key_fields : Array[GenField],
) -> Unit {
  let eng_param = pick_engine_param(key_fields)
  buf.write_string("///|\n")
  buf.write_string(
    "/// Retracts EDB facts matching a primary key from `\{rel_name}`.\n",
  )
  buf.write_string("pub fn retract_key_\{suffix}(\n")
  buf.write_string("  \{eng_param} : @latticelog.Engine,\n")
  for field in key_fields {
    buf.write_string("  \{field.name} : \{field.mb_ty},\n")
  }
  buf.write_string(") -> Bool raise @latticelog.DatalogError {\n")
  if key_fields.length() == 0 {
    buf.write_string(
      "  \{eng_param}.retract_key(\"\{rel_name}\", ([] : Array[@latticelog.Value]))\n",
    )
  } else {
    buf.write_string("  \{eng_param}.retract_key(\"\{rel_name}\", [\n")
    for field in key_fields {
      buf.write_string("    \{wrap_value_expr(field.mb_ty, field.name)},\n")
    }
    buf.write_string("  ])\n")
  }
  buf.write_string("}\n\n")
}

///|
fn write_query_fn(
  buf : StringBuilder,
  rel_name : String,
  suffix : String,
  type_name : String,
) -> Unit {
  buf.write_string("///|\n")
  buf.write_string(
    "/// Queries every live `\{rel_name}` row into `\{type_name}` values.\n",
  )
  buf.write_string(
    "pub fn query_\{suffix}(\n  engine : @latticelog.Engine,\n) -> Array[\{type_name}] raise @latticelog.DatalogError {\n",
  )
  buf.write_string("  engine.query_typed_rows(\"\{rel_name}\")\n")
  buf.write_string("}\n\n")
}

///|
fn write_explain_fn(
  buf : StringBuilder,
  rel_name : String,
  suffix : String,
  key_fields : Array[GenField],
) -> Unit {
  let eng_param = pick_engine_param(key_fields)
  buf.write_string("///|\n")
  buf.write_string(
    "/// Exports the Why-Provenance Proof DAG JSON for a primary key in `\{rel_name}`.\n",
  )
  buf.write_string("pub fn explain_\{suffix}(\n")
  buf.write_string("  \{eng_param} : @latticelog.Engine,\n")
  for field in key_fields {
    buf.write_string("  \{field.name} : \{field.mb_ty},\n")
  }
  buf.write_string(") -> @json.Json? raise @latticelog.DatalogError {\n")
  if key_fields.length() == 0 {
    buf.write_string(
      "  \{eng_param}.explain(\"\{rel_name}\", ([] : Array[@latticelog.Value]))\n",
    )
  } else {
    buf.write_string("  \{eng_param}.explain(\"\{rel_name}\", [\n")
    for field in key_fields {
      buf.write_string("    \{wrap_value_expr(field.mb_ty, field.name)},\n")
    }
    buf.write_string("  ])\n")
  }
  buf.write_string("}\n\n")
}

///|
fn write_relation(
  buf : StringBuilder,
  rel : @latticelog.RelSchema,
  type_name : String,
  suffix : String,
) -> Unit {
  let fields = collect_fields(rel)
  let key_count = rel.key_cols.length()
  let key_fields : Array[GenField] = Array(capacity=key_count)
  for i = 0; i < key_count; i = i + 1 {
    key_fields.push(fields[i])
  }
  write_struct(buf, type_name, rel.name, fields)
  write_from_row(buf, type_name, fields)
  write_add_fn(buf, rel.name, suffix, fields)
  write_retract_key_fn(buf, rel.name, suffix, key_fields)
  write_query_fn(buf, rel.name, suffix, type_name)
  write_explain_fn(buf, rel.name, suffix, key_fields)
}

///|
/// Validates `dsl` and deterministically generates MoonBit `FromRow` bindings.
///
/// Relations are emitted in `PlanSummary.relations` declaration order.
/// Invalid programs raise the same `@latticelog.DatalogError` as
/// `@latticelog.validate_program_with`.
pub fn generate_moonbit_bindings(
  dsl : StringView,
  custom_lattices~ : ArrayView[String] = [],
  custom_fns~ : ArrayView[(String, Int32, Bool)] = [],
) -> String raise @latticelog.DatalogError {
  let summary = @latticelog.validate_program_with(
    dsl,
    custom_lattices~,
    custom_fns~,
  )
  let buf = StringBuilder()
  buf.write_string(
    "// Generated by wehhew/latticelog_codegen from PlanSummary. Do not edit by hand.\n",
  )
  buf.write_string(
    "// Required moon.pkg imports: \"wehhew/latticelog\", \"moonbitlang/core/debug\", \"moonbitlang/core/json\"\n\n",
  )
  let used_types : Array[String] = Array(capacity=summary.relations.length())
  let used_suffixes : Array[String] = Array(capacity=summary.relations.length())
  for rel in summary.relations {
    let type_name = dedup_ident(row_type_name(rel.name), used_types)
    let suffix = dedup_ident(helper_suffix(rel.name), used_suffixes)
    write_relation(buf, rel, type_name, suffix)
  }
  buf.to_string()
}
