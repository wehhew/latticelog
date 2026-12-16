# Why-Provenance DAG, JSON Fact Bridge & `FromRow`

This guide covers the three data boundaries of `wehhew/latticelog`: flat **Why-Provenance JSON DAGs** (`explain()`), the **lossless RFC 8259 JSON Fact Bridge** (structured rows, `ShredSpec`, and 4-table `load_json_doc`), and zero-JSON **`RowView` / `FromRow`** typed extraction.

---

## 1. Why-Provenance DAG (`explain()`)

Provenance is **opt-in** via `EngineConfig::new(enable_provenance=true)`. When disabled (the default), tables allocate zero `proofs` pages, `ProofArena` stays empty (`stats.proof_nodes() == 0`), and rule execution incurs zero provenance overhead. Enabling provenance adds ~24%–53% fixpoint cost (`B4-off` vs `B4-on`: 722 µs -> 897 µs on `wasm-gc`), while cold 8-hop `explain()` export takes 5.85 µs (`wasm-gc`) to 22.74 µs (`native`).

### Call Contract & Error Matrix

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
// For `lat` relations, pass ONLY key columns (before `;`), never the lattice value.
let proof : @json.Json? = eng.explain("Dist", [Str("s"), Str("t")])
// For 0-key `rel` (`rel Alert().`) or 0-key `lat` (`lat Alert(; f: BoolOr).`), pass `[]`:
let global_proof : @json.Json? = eng.explain("Alert", [])
```

| Condition | Result / Error | Code | Notes |
| :--- | :--- | :---: | :--- |
| Engine locked after runtime fault | `EngineAborted` | `E018` | Call `clear_derived()` or `reset()` first. |
| `enable_provenance=false` | `ProvenanceDisabled` | `E019` | Includes hint to enable `enable_provenance=true`. |
| Undeclared relation name | `UnknownRelation` | `E005` | Includes Levenshtein (`<= 2`) typo hint (`did you mean ...?`). |
| Wrong key column count | `TypeMismatch` | `E004` | Must match `key_arity` (excludes lattice value column). |
| `NaN` or `±Infinity` in key | `FloatNonFinite` | `E012` | Validated across all key slots without mutating `ValTable`. |
| Key absent from live table | `Ok(None)` (`None`) | — | Read-only lookup; never interns unknown values. |
| Key present in live table | `Ok(Some(dag))` | — | Flat, deduplicated JSON DAG (`version: 1`). |

### Flat DAG Envelope & Topological Invariant

`explain()` runs an **iterative** traversal (zero recursion; verified on 2,500-hop chains and 25-layer diamonds compressed from `2^25` trees to 51 nodes) and re-indexes reachable nodes in ascending arena order into dense local IDs `0 ..< N`:

```json
{
  "version": 1,
  "root": 4,
  "nodes": {
    "0": { "...": "..." },
    "4": { "...": "..." }
  }
}
```

- **Strict topological invariant**: every child reference (`premises`, `negations`, `inputs`, `prev_node`, `trigger_node`) satisfies `0 <= child < parent`.
- **GC-independent determinism**: identical derivations export byte-identical JSON regardless of prior `ProofArena` Mark-and-Compact cycles.
- **Value encoding**: every value field inside `explain()` uses lossless `AsString` for `Int64` plus the unified `$` sentinels below.

### All 5 Proof Node Schemas

| `type` | Exact JSON Fields | Semantics & Optional Fields |
| :--- | :--- | :--- |
| `EdbFact` | `type`, `rel`, `key`, `value?`, `epoch` | Base EDB fact. `value` is emitted **only** for `lat` relations. |
| `RuleDerivation` | `type`, `rule_id`, `rule_name`, `head` (`{rel, key, value?}`), `premises`, `negations`, `aggregates` | Single rule firing. `premises` is `[]` for 0-`PosAtom` rules; `head.value` appears only for `lat` heads. Each entry in `aggregates` is an O(1) summary: `{"op": "count"\|"sum"\|"min"\|"max", "rel": "<name>", "group_key": [...], "matched_count": <int>, "result": <val>}` (never explodes into N row pointers). |
| `LatticeJoin` | `type`, `rel`, `key`, `value`, `inputs` | Multi-contributor lattice join (`inputs.length() >= 2`). Nested joins for the same `(rel, key)` are iteratively flattened across **both** `prev_id` and `contrib_id` spines into one flat `inputs` array. |
| `Widened` | `type`, `rel`, `key`, `prev_node`, `trigger_node`, `prev_value`, `trigger_value`, `joined_value`, `widened_value`, `upgrades_count`, `threshold_k` | Emitted **only** when `widened_value != joined_value`. `trigger_value` matches `trigger_node`'s derived value; `joined_value` is `join(prev_value, trigger_value)` prior to widening; `threshold_k` equals `EngineConfig::widen_delay`. |
| `NegatedAbsence` | `type`, `rel`, `key_pattern`, `val_pattern?`, `stratum`, `epoch`, `reason`, `expected?`, `actual?` | 3-state proof for a stratified `not Atom(...)` check (see below). |

**Witness policies & `NegatedAbsence` states**:
- **Total-order overwrites** (`Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`, `BoolAnd`, or any join where `merged == cand`): O(1) witness replacement producing **0** `LatticeJoin` nodes.
- **`Flat<T>` conflict freeze**: freezes on the first **2** conflicting inputs that reach `Top`; later conflicting derivations are subsumed and excluded.
- **`NegatedAbsence.reason` 3 states**:
  - `"absent_in_stratum"`: negated `rel`, or negated `lat` containing any wildcard `_` in key positions (wildcards serialize as `"_"` in `key_pattern`).
  - `"bottom_value"`: negated `lat` with all keys bound whose key is absent (`Bottom`) in `stratum`.
  - `"value_mismatch"`: negated `lat` with all keys bound whose key holds `actual != expected` (both `val_pattern`, `expected`, and `actual` are included).

> **`SetUnion` in `explain()` vs `query_json()`**: Both APIs share the same `encode_value_json` codec, so `Value::Set` always serializes as a **plain canonically sorted JSON array** (there is no `{"$set": ...}` wrapper). The two differences are: (1) `explain()` always encodes `Int64` set elements as decimal strings (`AsString`, e.g. `["1", "2"]`) and places multi-source unions under a single flattened `LatticeJoin` node (`"inputs": [...]`), whereas (2) `query_json()` returns flat row objects and recursively applies your `int_encoding` / `col_encodings` (`AsString` or `AsNumber`) to elements inside `Set` and `Interval`.

---

## 2. Structured JSON Rows & Lossless `Int64`

Prefer the string entry points (`load_json_str_rows`, `load_json_str_shred`, `load_json_str_doc`) over pre-parsed `@json.Json` whenever inputs may contain 64-bit integers outside IEEE-754's exact range `±(2^53 - 1)`:

- **Exact RFC 8259 `Int64` parsing**: string loaders invoke `@json.parse(..., preserve_number_repr=true)` and decode raw decimal/scientific tokens directly into `Int64` via negative magnitude accumulation. Values like `9007199254740993`, `-9223372036854775808` (`INT64_MIN`), `0e9999999999` (`0L`), and `1000000000000000000000e-18` (`1000L`) decode losslessly.
- **Strict error boundaries**: fractional numbers (`1.5`), `Int64` overflow (`9223372036854775808`), and pre-parsed `Json::Number(..., repr=None)` outside `±(2^53 - 1)` raise `JsonPrecisionError` (`E014`). `NaN` / `±Infinity` (as numbers or strings) raise `FloatNonFinite` (`E012`). Unpaired UTF-16 surrogates (`\uD800`) raise `InvalidJson` (`E013`), and malformed syntax in huge single-line payloads produces a bounded 160-unit excerpt (`format_diagnostic()` stays compact).
- **Schema checking**: `load_json_str_rows(rel, json_str, strict_keys=true)` rejects unexpected object keys with edit-distance hints (`did you mean ...?`). Stringified base-10 integers (`"-9223372036854775808"`) decode cleanly into `Int` / `Min<Int>` / `Max<Int>` columns (enabling lossless `query_json` -> `load_json_rows` round-trips), while staying `Value::Str` in `Any` columns.

### `query_json` & `query_typed` with `col_encodings`

`query_json` and `query_typed[T : @json.FromJson]` default to `int_encoding=AsString` (lossless `Int64`, matching MoonBit 1.0 `Int64::from_json`). When a MoonBit struct mixes `Int32` (`AsNumber`, checked within `±(2^53 - 1)`) and `Int64` (`AsString`), pass `col_encodings`:

```moonbit
#derive(Eq, @debug.Debug, @json.FromJson)
struct AuditRowJson {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

let encs : Map[String, @latticelog.JsonIntEncoding] = Map([])
encs["service_id"] = AsNumber
// `query_typed` encodes one row object at a time to halve peak Wasm32 memory.
let rows : Array[AuditRowJson] = eng.query_typed(
  "Audit",
  int_encoding=AsString,
  col_encodings=encs,
)
```

Passing an unknown column name in `col_encodings` raises `DecodeError` (`E015`) with an edit-distance typo hint.

### Unified Value & `$` Sentinel Codec Table

Shared across `load_json[_str]_rows`, `load_json[_str]_shred`, `query_json`, `query_typed`, and `explain()`:

| `Value` Variant | JSON Representation | Rules & Validation |
| :--- | :--- | :--- |
| `Int(i)` | `"9007199254740993"` (`AsString`) / `42` (`AsNumber`) | `AsNumber` raises `JsonPrecisionError` outside `±(2^53 - 1)`. |
| `Float(d)` | `1.25` | Finite only (`-0.0` canonicalized to `0.0`); `NaN`/`±Inf` -> `FloatNonFinite`. |
| `Bool(b)` | `true` / `false` | Strict JSON boolean. |
| `Str(s)` | `"hello"` | UTF-16 string; unpaired surrogates rejected with `InvalidJson`. |
| `Set(xs)` | `[elem0, elem1, ...]` | Plain canonically sorted JSON array (no `$set` sentinel); iterative decode caps nesting at depth 64; propagates `int_encoding`. |
| `IntervalEmpty` | `{"$interval": "empty"}` | Exact 1-key sentinel object. |
| `Interval(lo~, hi~)` | `{"$interval": {"lo": <int\|null>, "hi": <int\|null>}}` | Exact 1 outer key and exact `lo`/`hi` keys. **`null` is ONLY legal here** (`lo: null` = `-∞`, `hi: null` = `+∞`). |
| `Top` | `{"$top": true}` | Exact 1-key sentinel object (`Flat<T>` or `Any` columns). |
| `Custom(tag~, payload~)` | `{"$custom": <Int32>, "payload": "<lowercase-hex>"}` | Exact 2 keys; tag must fit `Int32`; payload must be even-length hex (encoded as canonical lowercase hex). |

> **Why `null` is rejected everywhere else**: `latticelog` has no SQL `NULL`—missing keys represent lattice `Bottom`. Any `null` in a relational column raises `InvalidJson` (`E013`). To handle optional/nullable JSON fields, use `ShredRule(..., optional=true)` or the 4-table `load_json_str_doc` graph.

---

## 3. Schema-Guided Selective Shredding (`ShredSpec` / `ShredRule`)

`load_json_str_shred(json_str, spec)` projects deeply nested JSON documents into narrow relational tables using an explicit iterative work stack (Wasm32 stack-safe, default `max_depth=256`) and commits all emitted rows atomically.

### `ShredStep` & `ShredExpr` Reference

| `ShredStep` (`path=[...]`) | Behavior |
| :--- | :--- |
| `Field(key)` | Descends into exact object key `key` (safe for keys containing `.`, `/`, `@`, `:`, `-`). |
| `Index(i)` | Descends into 0-based array element `i` (`i < 0` rejected statically with `DecodeError`). |
| `EachElem` | Fans out over all elements of a JSON array in index order. |
| `EachElemIndexed(var_name)` | Fans out over array elements, lexically binding 0-based `Int64` index to `var_name`. |
| `EachEntry(var_name)` | Fans out over object entries in deterministic `lexical_compare` key order, binding key `Str` to `var_name`. |

| `ShredExpr` (`cols` / `bind`) | Evaluates To |
| :--- | :--- |
| `SelfVal` | Current JSON node reached by `path`. |
| `Field(key)` | Immediate field `key` on current JSON object. |
| `Path(["a", "b"])` | Nested object-only key chain from current object (no array fan-out). |
| `Ctx(var_name)` | Lexically inherited variable from `bind`, `EachElemIndexed`, or `EachEntry`. |
| `Const(val)` | Constant `@latticelog.Value`. |

### Static Validation & `optional=true` Strictness

Before reading the JSON document, `load_json_shred` statically checks: `max_depth > 0`, `Index >= 0`, every `Ctx(...)` is in lexical scope, `rel=None` cannot specify `cols`, and every `rel=Some(r)` exists (`UnknownRelation` with typo hint) with matching column width (`TypeMismatch`).

Setting `optional=true` on a `ShredRule` skips that rule (or row) silently **only** on missing object keys, out-of-bounds array indices, or `null` values. **Real type/precision mismatches still fail loudly** (e.g., `"NOT_INT"` for an `Int` column raises `InvalidJson`, rolling back the entire batch cleanly).

```moonbit
let spec = @latticelog.ShredSpec::new([
  @latticelog.ShredRule::new(
    path=[Field("components"), EachElemIndexed("idx")],
    rel="Comp",
    cols=[Field("bom-ref"), Field("name"), Ctx("idx")],
    bind=[("cref", Field("bom-ref"))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("props"), EachEntry("pk")],
        rel="Prop",
        cols=[Ctx("cref"), Ctx("pk"), SelfVal],
        optional=true,
      ),
    ],
  ),
  @latticelog.ShredRule::new(
    path=[Field("vulnerabilities"), EachElem],
    bind=[("sev", Path(["rating", "sev"]))],
    children=[
      @latticelog.ShredRule::new(
        path=[Field("affects"), Index(0)],
        rel="Vuln",
        cols=[Field("ref"), Ctx("sev")],
      ),
    ],
  ),
])
let added : Int32 = eng.load_json_str_shred(sbom_json, spec)
```

---

## 4. Schema-Free Anti-Collapse Document Graph (`load_json_str_doc`)

When auditing arbitrary or semi-structured JSON without a fixed schema, `eng.load_json_str_doc(json_str, prefix="cfg_", max_depth=256)` decomposes the document into 4 lossless relations and returns a strictly monotonic `root_id : Int64` (allowing multiple documents in one engine without collisions):

| Auto-Declared Relation | Columns | Populated For |
| :--- | :--- | :--- |
| `<prefix>j_node` | `(id: Int, kind: Str, len: Int)` | Every node. `kind` ∈ `{"null","bool","int","float","str","array","object"}`; `len` = container size (`0` for scalars/`null`). |
| `<prefix>j_val` | `(id: Int, val: Any)` | Scalars only (`bool`, `int`, `float`, `str`); intentionally absent for `null`, `array`, `object`. |
| `<prefix>j_prop` | `(obj_id: Int, key: Str, val_id: Int)` | Object entries (keys visited in canonical `lexical_compare` order for 4-target deterministic IDs). |
| `<prefix>j_elem` | `(arr_id: Int, idx: Int, val_id: Int)` | Array elements (`0 <= idx < len`). |

Missing tables are auto-declared **only after** iterative DFS traversal and all budget pre-checks succeed (zero leaked relations if `max_depth` or `max_facts` trips). Existing compatible tables are reused; conflicting existing schemas raise `TypeMismatch`.

### Anti-Collapse Guarantees

None of JSON's notoriously ambiguous values ever collapse into each other:

| JSON Input | `<p>j_prop` Row? | `<p>j_node(cid, kind, len)` | `<p>j_val(cid, val)` |
| :--- | :---: | :--- | :--- |
| Missing key | No | — | — |
| `"k": null` | Yes | `(cid, "null", 0)` | Absent |
| `"k": []` | Yes | `(cid, "array", 0)` | Absent |
| `"k": {}` | Yes | `(cid, "object", 0)` | Absent |
| `"k": 0` | Yes | `(cid, "int", 0)` | `(cid, Int(0L))` |
| `"k": 0.0` | Yes | `(cid, "float", 0)` | `(cid, Float(0.0))` |
| `"k": "0"` | Yes | `(cid, "str", 0)` | `(cid, Str("0"))` |
| `"k": false` | Yes | `(cid, "bool", 0)` | `(cid, Bool(false))` |

---

## 5. Zero-JSON `RowView` + `FromRow` Selection Guide

For hot-path MoonBit consumption—especially structs mixing `Int32` and `Int64`—bypass JSON entirely with `FromRow` and `query_typed_rows` (or streaming `query_rows`):

```moonbit
#derive(Eq, @debug.Debug)
struct AuditRowFast {
  service_id : Int32
  trace_id : Int64
  name : String
  latency_ms : Double
}

impl @latticelog.FromRow for AuditRowFast with fn from_row(rv) {
  {
    service_id: rv.get_int32(0),
    trace_id: rv.get_int64(1),
    name: rv.get_str(2),
    latency_ms: rv.get_float(3),
  }
}

let rows : Array[AuditRowFast] = eng.query_typed_rows("Audit")
```

### `RowView` API & Escape Safety

- **Accessors**: `len()`, `col_index(name) -> Int32?`, `get_int32(col)` (range-checked `[-2^31, 2^31 - 1]`), `get_int64(col)`, `get_float(col)`, `get_bool(col)`, `get_str(col)`, `is_top(col)` (for `Flat<T>`), `get_value(col)`, `to_values()`. Out-of-bounds indices or type/range mismatches raise `DecodeError` (`E015`). For `lat` relations, `cols[key_arity]` is the lattice value column.
- **Snapshot escape safety**: every `RowView` captures an immutable `FixedArray[ValId]` snapshot and holds a reference to its owning `ValTable`. Escaped `RowView` handles collected from `query_rows` stay 100% readable even after `eng.clear_derived()` or `eng.reset()` (which allocates a fresh `ValTable` for the engine).

### Performance & API Selection Matrix

Measured on 1,000 mixed `Int32`/`Int64` rows (`B5-rowview` vs `B5-typed`, `moon bench --release`):

| Target | `query_typed_rows` (`RowView`) | `query_typed` (JSON) | Speedup |
| :--- | ---: | ---: | ---: |
| `wasm-gc` | **77.26 µs** | 326.33 µs | **4.2×** |
| `js` | **134.02 µs** | 860.82 µs | **6.4×** |
| `wasm` | **226.19 µs** | 1.17 ms | **5.2×** |
| `native` | **315.35 µs** | 1.15 ms | **3.6×** |

| Need | Recommended API |
| :--- | :--- |
| Typed MoonBit structs, maximum speed, mixed `Int32`/`Int64` | `query_typed_rows[T : FromRow]` |
| Streaming aggregation / zero intermediate array allocation | `query_rows(rel, rv => ...)` |
| Existing `@json.FromJson` DTOs or external schema compatibility | `query_typed` + `col_encodings` |
| HTTP / RPC / UI JSON output or lossless round-trip export | `query_json` (`AsString` default) |
| Generic inspection or test assertions (`Array[Array[Value]]`) | `query` |

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Why-Provenance DAG, JSON Fact Bridge & FromRow](04-provenance-json-rowview.md) *(you are here)*
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [Architecture, Wasm32 Budgets & Recovery](06-architecture-and-budgets.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
