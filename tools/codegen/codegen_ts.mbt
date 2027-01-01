///|
/// Deterministic TypeScript binding generator for Lattice Datalog programs.
///
/// Consumes `@latticelog.validate_program_with` and emits strict ES2022
/// TypeScript interfaces and typed `Engine` wrappers targeting `@latticelog/core`.

///|
fn is_ts_keyword(name : String) -> Bool {
  match name {
    "arguments"
    | "await"
    | "break"
    | "case"
    | "catch"
    | "class"
    | "const"
    | "continue"
    | "debugger"
    | "default"
    | "delete"
    | "do"
    | "else"
    | "enum"
    | "eval"
    | "export"
    | "extends"
    | "false"
    | "finally"
    | "for"
    | "function"
    | "if"
    | "implements"
    | "import"
    | "in"
    | "instanceof"
    | "interface"
    | "let"
    | "new"
    | "null"
    | "package"
    | "private"
    | "protected"
    | "public"
    | "return"
    | "static"
    | "super"
    | "switch"
    | "this"
    | "throw"
    | "true"
    | "try"
    | "typeof"
    | "var"
    | "void"
    | "while"
    | "with"
    | "yield"
    | "__proto__" => true
    _ => false
  }
}

///|
fn sanitize_ts_field_ident(name : String) -> String {
  if name.length() == 0 {
    return "col_"
  }
  let base = if is_ts_keyword(name) { "\{name}_" } else { name }
  let first = base.unsafe_get(0)
  if is_ascii_alpha_or_underscore(first) {
    base
  } else {
    "col_\{base}"
  }
}

///|
fn is_ascii_alpha_or_underscore(u : UInt16) -> Bool {
  is_ascii_lower(u) || is_ascii_upper(u) || u == '_'
}

///|
fn ts_string_literal(s : String) -> String {
  let sb = StringBuilder(capacity=s.length() + 2)
  sb.write_char('"')
  let n = s.length()
  for i = 0; i < n; i = i + 1 {
    let cu = s.unsafe_get(i)
    if cu == '"' {
      sb.write_string("\\\"")
    } else if cu == '\\' {
      sb.write_string("\\\\")
    } else if cu == '\n' {
      sb.write_string("\\n")
    } else if cu == '\r' {
      sb.write_string("\\r")
    } else if cu == '\t' {
      sb.write_string("\\t")
    } else {
      write_unit(sb, cu)
    }
  }
  sb.write_char('"')
  sb.to_string()
}

///|
priv enum TsColKind {
  TsBigInt
  TsFloat
  TsBool
  TsStr
  TsSet
  TsInterval
  TsAny
}

///|
fn ts_type_for_kind(k : TsColKind) -> String {
  match k {
    TsBigInt => "bigint"
    TsFloat => "number"
    TsBool => "boolean"
    TsStr => "string"
    TsSet => "ValSet"
    TsInterval => "IntervalValue"
    TsAny => "DatalogValue"
  }
}

///|
fn col_type_ts_kind(ty : @latticelog.ColType) -> TsColKind {
  match ty {
    Int => TsBigInt
    Float => TsFloat
    Bool => TsBool
    Str => TsStr
    Set => TsSet
    Interval => TsInterval
    Any => TsAny
    @latticelog.ColType::.. => TsAny
  }
}

///|
fn lattice_kind_ts_kind(kind : @latticelog.LatticeKind) -> TsColKind {
  match kind {
    MinInt | MaxInt => TsBigInt
    MinFloat | MaxFloat => TsFloat
    BoolOr | BoolAnd => TsBool
    SetUnion => TsSet
    Interval => TsInterval
    Flat(_) | Custom(_) => TsAny
    @latticelog.LatticeKind::.. => TsAny
  }
}

///|
priv struct TsGenField {
  orig_name : String
  ts_name : String
  kind : TsColKind
}

///|
fn collect_ts_fields(rel : @latticelog.RelSchema) -> Array[TsGenField] {
  let fields : Array[TsGenField] = Array(capacity=rel.key_cols.length() + 1)
  let used : Array[String] = Array(capacity=rel.key_cols.length() + 1)
  for col in rel.key_cols {
    let ts_name = dedup_ident(sanitize_ts_field_ident(col.0), used)
    fields.push({ orig_name: col.0, ts_name, kind: col_type_ts_kind(col.1) })
  }
  match rel.lattice {
    Some((lat_col, lat_kind)) => {
      let ts_name = dedup_ident(sanitize_ts_field_ident(lat_col), used)
      fields.push({
        orig_name: lat_col,
        ts_name,
        kind: lattice_kind_ts_kind(lat_kind),
      })
    }
    None => ()
  }
  fields
}

///|
fn write_ts_encode_arg(kind : TsColKind, expr : String) -> String {
  match kind {
    TsFloat => "float(\{expr})"
    _ => expr
  }
}

///|
fn write_ts_decode_cell(kind : TsColKind, raw_expr : String) -> String {
  match kind {
    TsFloat => "(isFloatValue(\{raw_expr}) ? \{raw_expr}.value : (\{raw_expr} as number))"
    _ => "\{raw_expr} as \{ts_type_for_kind(kind)}"
  }
}

///|
/// Validates `dsl` and deterministically generates strict TypeScript wrappers
/// targeting `@latticelog/core`.
///
/// Relations are emitted in `PlanSummary.relations` declaration order.
/// Invalid programs raise the same `@latticelog.DatalogError` as
/// `@latticelog.validate_program_with`.
pub fn generate_typescript_bindings(
  dsl : StringView,
  custom_lattices~ : ArrayView[String] = [],
  custom_fns~ : ArrayView[(String, Int32, Bool)] = [],
  core_import~ : String = "@latticelog/core",
) -> String raise @latticelog.DatalogError {
  let summary = @latticelog.validate_program_with(
    dsl,
    custom_lattices~,
    custom_fns~,
  )
  let mut uses_float = false
  let mut uses_set = false
  let mut uses_interval = false
  let mut uses_any = false
  let mut uses_key_options = false
  let has_rels = summary.relations.length() > 0

  let rel_fields : Array[Array[TsGenField]] = Array(
    capacity=summary.relations.length(),
  )
  for rel in summary.relations {
    let fields = collect_ts_fields(rel)
    uses_key_options = true
    for f in fields {
      match f.kind {
        TsFloat => uses_float = true
        TsSet => uses_set = true
        TsInterval => uses_interval = true
        TsAny => uses_any = true
        _ => ()
      }
    }
    rel_fields.push(fields)
  }

  let buf = StringBuilder()
  buf.write_string(
    "// Generated by wehhew/latticelog_codegen from PlanSummary. Do not edit by hand.\n",
  )

  if has_rels {
    let val_imports : Array[String] = []
    if uses_float {
      val_imports.push("float")
      val_imports.push("isFloatValue")
    }
    if val_imports.length() > 0 {
      buf.write_string("import { ")
      for i = 0; i < val_imports.length(); i = i + 1 {
        if i > 0 {
          buf.write_string(", ")
        }
        buf.write_string(val_imports[i])
      }
      buf.write_string(" } from \{ts_string_literal(core_import)};\n")
    }

    let type_imports : Array[String] = ["Engine", "ProofDag"]
    if uses_key_options {
      type_imports.push("KeyOptions")
    }
    if uses_any {
      type_imports.push("DatalogValue")
    }
    if uses_interval {
      type_imports.push("IntervalValue")
    }
    if uses_set {
      type_imports.push("ValSet")
    }
    buf.write_string("import type { ")
    for i = 0; i < type_imports.length(); i = i + 1 {
      if i > 0 {
        buf.write_string(", ")
      }
      buf.write_string(type_imports[i])
    }
    buf.write_string(" } from \{ts_string_literal(core_import)};\n")
  }
  buf.write_string("\n")

  let used_stems : Array[String] = Array(capacity=summary.relations.length())
  for idx = 0; idx < summary.relations.length(); idx = idx + 1 {
    let rel = summary.relations[idx]
    let fields = rel_fields[idx]
    let key_count = rel.key_cols.length()
    let stem = dedup_ident(to_pascal_case(rel.name), used_stems)
    let row_iface = "\{stem}Row"
    let key_iface = "\{stem}Key"
    let rel_lit = ts_string_literal(rel.name)

    // Row interface
    buf.write_string("/** Typed row snapshot for relation `\{rel.name}`. */\n")
    buf.write_string("export interface \{row_iface} {\n")
    for f in fields {
      buf.write_string("  readonly \{f.ts_name}: \{ts_type_for_kind(f.kind)};\n")
    }
    buf.write_string("}\n\n")

    // Key interface (emitted whenever key_cols > 0)
    if key_count > 0 {
      buf.write_string("/** Primary key for relation `\{rel.name}`. */\n")
      buf.write_string("export interface \{key_iface} {\n")
      for i = 0; i < key_count; i = i + 1 {
        let f = fields[i]
        buf.write_string(
          "  readonly \{f.ts_name}: \{ts_type_for_kind(f.kind)};\n",
        )
      }
      buf.write_string("}\n\n")
    }

    // add<Stem>
    buf.write_string("/** Inserts one `\{rel.name}` fact into `engine`. */\n")
    if fields.length() == 0 {
      buf.write_string("export function add\{stem}(engine: Engine): boolean {\n")
      buf.write_string("  return engine.addFact(\{rel_lit}, []);\n")
      buf.write_string("}\n\n")
    } else {
      buf.write_string(
        "export function add\{stem}(engine: Engine, row: \{row_iface}): boolean {\n",
      )
      buf.write_string("  return engine.addFact(\{rel_lit}, [\n")
      for f in fields {
        let enc = write_ts_encode_arg(f.kind, "row.\{f.ts_name}")
        buf.write_string("    \{enc},\n")
      }
      buf.write_string("  ]);\n")
      buf.write_string("}\n\n")
    }

    // retractKey<Stem>
    buf.write_string(
      "/** Retracts EDB facts matching a primary key from `\{rel.name}`. */\n",
    )
    if key_count == 0 {
      buf.write_string(
        "export function retractKey\{stem}(engine: Engine, options?: KeyOptions): boolean {\n",
      )
      buf.write_string(
        "  return engine.retractKey(\{rel_lit}, [], options);\n",
      )
      buf.write_string("}\n\n")
    } else {
      buf.write_string(
        "export function retractKey\{stem}(engine: Engine, key: \{key_iface}, options?: KeyOptions): boolean {\n",
      )
      buf.write_string("  return engine.retractKey(\{rel_lit}, [\n")
      for i = 0; i < key_count; i = i + 1 {
        let f = fields[i]
        let enc = write_ts_encode_arg(f.kind, "key.\{f.ts_name}")
        buf.write_string("    \{enc},\n")
      }
      buf.write_string("  ], options);\n")
      buf.write_string("}\n\n")
    }

    // query<Stem>
    buf.write_string(
      "/** Queries every live `\{rel.name}` row into typed `\{row_iface}` objects. */\n",
    )
    buf.write_string(
      "export function query\{stem}(engine: Engine): \{row_iface}[] {\n",
    )
    if fields.length() == 0 {
      buf.write_string(
        "  return engine.query<Record<string, unknown>>(\{rel_lit}).map(() => ({}));\n",
      )
    } else {
      buf.write_string(
        "  return engine.query<Record<string, unknown>>(\{rel_lit}).map((r) => ({\n",
      )
      for f in fields {
        let raw_expr = "r[\{ts_string_literal(f.orig_name)}]"
        buf.write_string(
          "    \{f.ts_name}: \{write_ts_decode_cell(f.kind, raw_expr)},\n",
        )
      }
      buf.write_string("  }));\n")
    }
    buf.write_string("}\n\n")

    // explain<Stem>
    buf.write_string(
      "/** Exports the Why-Provenance Proof DAG for a primary key in `\{rel.name}`. */\n",
    )
    if key_count == 0 {
      buf.write_string(
        "export function explain\{stem}(engine: Engine, options?: KeyOptions): ProofDag | null {\n",
      )
      buf.write_string("  return engine.explain(\{rel_lit}, [], options);\n")
      buf.write_string("}\n\n")
    } else {
      buf.write_string(
        "export function explain\{stem}(engine: Engine, key: \{key_iface}, options?: KeyOptions): ProofDag | null {\n",
      )
      buf.write_string("  return engine.explain(\{rel_lit}, [\n")
      for i = 0; i < key_count; i = i + 1 {
        let f = fields[i]
        let enc = write_ts_encode_arg(f.kind, "key.\{f.ts_name}")
        buf.write_string("    \{enc},\n")
      }
      buf.write_string("  ], options);\n")
      buf.write_string("}\n\n")
    }
  }

  buf.to_string()
}
