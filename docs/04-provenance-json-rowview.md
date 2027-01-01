# Explanations (`explain()`), JSON Bridge & Fast `FromRow` Reads

This guide explains how data enters and leaves `wehhew/latticelog` across its three boundaries:

1. **Step-by-step explanation graphs (`explain()`, formally a Why-Provenance DAG)** — ask the engine *"how did you compute this result?"* and get back a numbered JSON evidence graph tracing straight back to the original input facts and triggered rules.
2. **Lossless JSON import and export (the RFC 8259 JSON Fact Bridge)** — load flat rows, pull only the fields you need out of nested JSON (`ShredSpec`), or load arbitrary JSON without a schema into 4 lossless tables (`load_json_str_doc`) without losing 64-bit integer precision or mixing up missing keys, `null`, `[]`, and `{}`.
3. **Direct typed struct reads (`RowView` / `FromRow`)** — read query rows straight into MoonBit structs by column index without a JSON middleman (4.2×–7.4× faster than going through JSON, with native support for mixed `Int32`/`Int64` fields).

---

## 1. Step-by-Step Explanations (`explain()` / Why-Provenance DAG)

When debugging a security policy or answering an audit question, you often need to know *why* a row was produced. Recording explanations is **opt-in** via `EngineConfig::new(enable_provenance=true)`:

- **When off (the default)**: tables allocate zero `proofs` pages, the proof store (`ProofArena`) stays empty (`stats.proof_nodes() == 0`), and rule execution pays **zero** tracking overhead.
- **When on**: convergence takes ~40%–69% longer (`B4-off` vs `B4-on`: 694 µs → 976 µs on `wasm-gc`), while exporting a cold 8-hop explanation with `explain()` takes just **7.31 µs** (`wasm-gc`) to **27.47 µs** (`native`).

### Calling `explain()` & Error Handling

```moonbit
let eng = @latticelog.Engine::new(
  config=@latticelog.EngineConfig::new(enable_provenance=true),
)
// For `lat` tables, pass ONLY the key columns (before `;`), never the lattice value.
let proof : @json.Json? = eng.explain("Dist", [Str("s"), Str("t")])
// For 0-key `rel` (`rel Alert().`) or 0-key `lat` (`lat Alert(; f: BoolOr).`), pass `[]`:
let global_proof : @json.Json? = eng.explain("Alert", [])
```

| Condition | Result / Error | Code | Notes |
| :--- | :--- | :---: | :--- |
| Engine is locked after a runtime fault | `EngineAborted` | `E018` | Call `clear_derived()` or `reset()` to unlock first. |
| `enable_provenance=false` | `ProvenanceDisabled` | `E019` | Includes a hint to set `enable_provenance=true`. |
| Table name was never declared | `UnknownRelation` | `E005` | Includes a Levenshtein (`<= 2`) typo hint (`did you mean ...?`). |
| Wrong number of key columns | `TypeMismatch` | `E004` | Must match `key_arity` (do not include the lattice value column). |
| `NaN` or `±Infinity` in a key | `FloatNonFinite` | `E012` | Validated across all key slots without mutating `ValTable`. |
| Key is not present in the live table | `Ok(None)` (`None`) | — | Pure read-only lookup; never adds unknown values to internal pools. |
| Key is present in the live table | `Ok(Some(dag))` | — | Flat, deduplicated JSON explanation graph (`version: 1`). |

### How the Numbered Evidence Graph Is Laid Out

Instead of returning a deeply nested JSON tree that blows up in size when multiple rules share the same intermediate fact, `explain()` returns a **flat, numbered graph** (a DAG). Every reachable step gets a compact integer ID from `0` to `N - 1` inside `"nodes"`, and `"root"` points to the final step for the key you asked about.

The walk is **purely iterative** (zero call-stack recursion — tested on 2,500-hop chains and 25-layer diamonds compressed from `2^25` tree paths down to 51 nodes):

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

- **Parents always have higher IDs than their inputs (topological invariant)**: every child reference (`premises`, `negations`, `inputs`, `prev_node`, `trigger_node`, `prior_node`, `rhs_node`) strictly satisfies `0 <= child < parent`. You can walk `0` to `root` in a single forward loop to render or verify the proof.
- **Byte-identical output across cleanups**: identical derivations always export byte-identical JSON, even if background `ProofArena` Mark-and-Compact cleanups ran in between.
- **Lossless value encoding**: every value inside `explain()` encodes `Int64` as a decimal string (`AsString`) and uses the unified `$` sentinels listed in Section 2 below.

### All 6 Proof Node Schemas

Every entry under `"nodes"` has one of six `"type"` values:

| `type` | Exact JSON Fields | What It Means & Optional Fields |
| :--- | :--- | :--- |
| `EdbFact` | `type`, `rel`, `key`, `value?`, `epoch` | A base input fact (EDB) loaded by the caller. `value` is included **only** for `lat` tables. |
| `RuleDerivation` | `type`, `rule_id`, `rule_name`, `head` (`{rel, key, value?}`), `premises`, `negations`, `aggregates` | One rule firing. When the rule carries an optional `@rule("stable_id")` annotation, `rule_name` holds that exact stable ID; otherwise it falls back to the rule's source text. `premises` is `[]` for rules with no positive body atoms; `head.value` appears only for `lat` heads. Each entry in `aggregates` is a compact O(1) summary—`{"op": "count"\|"count_distinct"\|"sum"\|"min"\|"max"\|"collect_set", "rel": "<name>", "group_key": [...], "matched_count": <int>, "result": <val>}`—so an aggregate over 100,000 rows never explodes the JSON. |
| `LatticeJoin` | `type`, `rel`, `key`, `value`, `inputs` | Two or more derivations combined into one lattice value (`inputs.length() >= 2`). Nested joins for the same `(rel, key)` are iteratively flattened across **both** `prev_id` and `contrib_id` spines into a single flat `inputs` array. |
| `Widened` | `type`, `rel`, `key`, `prev_node`, `trigger_node`, `prev_value`, `trigger_value`, `joined_value`, `widened_value`, `upgrades_count`, `threshold_k` | Recorded **only** when widening actually pushed the bound further (`widened_value != joined_value`). `trigger_value` is `trigger_node`'s derived value; `joined_value` is `join(prev_value, trigger_value)` before widening; `threshold_k` equals `EngineConfig::widen_delay`. |
| `Narrowed` | `type`, `rel`, `key`, `prior_node`, `rhs_node`, `prior_value`, `rhs_value`, `narrowed_value`, `step` | Recorded **only** when bounded narrowing (`narrow_iterations > 0`) strictly tightened a widened value (`narrowed_value != prior_value`). `prior_node` is the pre-narrowing post-fixpoint witness, `rhs_node` is the re-evaluated rule witness producing `rhs_value`, and `step` is the 1-based narrowing iteration. |
| `NegatedAbsence` | `type`, `rel`, `key_pattern`, `val_pattern?`, `stratum`, `epoch`, `reason`, `expected?`, `actual?` | Explains why a `not Atom(...)` check succeeded in an earlier completed stage (3 possible `reason` states, below). |

**How winners, conflicts, and `not` checks are recorded**:

- **Simple "better value wins" lattices** (`Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`, `BoolAnd`, or any join where `merged == cand`): when a newer derivation strictly beats the old value, the engine replaces the witness pointer in O(1) and emits **0** `LatticeJoin` nodes.
- **Conflicting constants (`Flat<T>`)**: the proof freezes on the first **2** conflicting inputs that pushed the value to `Top`; any later conflicting derivations are subsumed and omitted.
- **The 3 `NegatedAbsence.reason` states**:
  - `"absent_in_stratum"`: a negated `rel` tuple did not exist, or a negated `lat` check used a wildcard `_` in a key position (wildcards serialize as `"_"` in `key_pattern`).
  - `"bottom_value"`: a negated `lat` check had all keys bound, and that key was absent (`Bottom`) in `stratum`.
  - `"value_mismatch"`: a negated `lat` check had all keys bound, and the key was present with `actual != expected` (includes `val_pattern`, `expected`, and `actual`).

> **`SetUnion` in `explain()` vs `query_json()`**: Both APIs use the exact same `encode_value_json` codec, so `Value::Set` always serializes as a **plain, canonically sorted JSON array** (there is no `{"$set": ...}` wrapper). The only two differences are: (1) `explain()` always writes `Int64` set elements as decimal strings (`AsString`, e.g. `["1", "2"]`) and groups multi-source unions under one flattened `LatticeJoin` node (`"inputs": [...]`), whereas (2) `query_json()` returns flat row objects and recursively applies your `int_encoding` / `col_encodings` (`AsString` or `AsNumber`) to elements inside `Set` and `Interval`.

---

## 2. Structured JSON Rows & Lossless `Int64`

Standard JSON numbers are 64-bit floating-point values (IEEE-754 `Double`), which silently round integers outside `±(2^53 - 1)` (about `±9 × 10^15`). Whenever your data may hold snowflake IDs, nanosecond timestamps, or full 64-bit integers, prefer the **string loaders** (`load_json_str_rows`, `load_json_str_shred`, `load_json_str_doc`) over passing an already-parsed `@json.Json`:

- **Exact RFC 8259 `Int64` parsing**: string loaders call `@json.parse(..., preserve_number_repr=true)` and parse the raw decimal or scientific notation directly into `Int64` via negative magnitude accumulation. Values such as `9007199254740993`, `-9223372036854775808` (`INT64_MIN`), `0e9999999999` (`0L`), and `1000000000000000000000e-18` (`1000L`) decode with zero precision loss.
- **Strict error boundaries**: fractional numbers (`1.5`), `Int64` overflow (`9223372036854775808`), and pre-parsed `Json::Number(..., repr=None)` values outside `±(2^53 - 1)` raise `JsonPrecisionError` (`E014`). `NaN` and `±Infinity` (as numbers or strings) raise `FloatNonFinite` (`E012`). Unpaired UTF-16 surrogates (`\uD800`) raise `InvalidJson` (`E013`), and malformed syntax inside huge single-line payloads is trimmed to a bounded 160-unit excerpt so `format_diagnostic()` stays readable.
- **Schema checking & round-trips**: `load_json_str_rows(rel, json_str, strict_keys=true)` rejects unexpected object keys with edit-distance hints (`did you mean ...?`). Base-10 integers written as JSON strings (`"-9223372036854775808"`) decode cleanly into `Int` / `Min<Int>` / `Max<Int>` columns — enabling lossless `query_json` → `load_json_rows` round-trips — while remaining `Value::Str` in `Any` columns.

### `query_json` & `query_typed` with `col_encodings`

`query_json` and `query_typed[T : @json.FromJson]` default to `int_encoding=AsString` (lossless `Int64`, matching MoonBit 1.0's `Int64::from_json`). When a MoonBit struct mixes `Int32` fields (which expect JSON numbers via `AsNumber`, range-checked within `±(2^53 - 1)`) and `Int64` fields (`AsString`), override individual columns with `col_encodings`:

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

Passing a column name that does not exist in `col_encodings` raises `DecodeError` (`E015`) with an edit-distance typo hint.

### Unified Value & `$` Sentinel Codec Table

This single encoding format is shared across `load_json[_str]_rows`, `load_json[_str]_shred`, `query_json`, `query_typed`, and `explain()`:

| `Value` Variant | JSON Representation | Rules & Validation |
| :--- | :--- | :--- |
| `Int(i)` | `"9007199254740993"` (`AsString`) / `42` (`AsNumber`) | `AsNumber` raises `JsonPrecisionError` outside `±(2^53 - 1)`. |
| `Float(d)` | `1.25`, `1.0`, `0.0` | Finite numbers only (`-0.0` canonicalized to `0.0`); `NaN`/`±Inf` → `FloatNonFinite`. Exports carry an explicit decimal/exponent `repr` (e.g. `1.0`) so integer-valued floats round-trip losslessly in `Any`/`Set` across both in-memory `Json` and `.stringify()` text APIs. Pre-parsed `Json::number` (`repr=None`) with an integer value outside `±(2^53 - 1)` raises `JsonPrecisionError` (`E014`) in `Any` columns and `load_json_doc`. |
| `Bool(b)` | `true` / `false` | Strict JSON boolean. |
| `Str(s)` | `"hello"` | UTF-16 string; JSON inputs reject unpaired surrogates (`InvalidJson`). JSON exports (`query_json`, `query_typed`, `explain`) replace any lone UTF-16 surrogate (e.g. produced by raw UTF-16 `str_slice`) with `U+FFFD` so `.stringify()` never panics on any target; use `RowView::get_str` or `Engine::query` when lossless lone surrogates are required. |
| `Set(xs)` | `[elem0, elem1, ...]` | Plain canonically sorted JSON array (no `$set` sentinel); caps nesting at depth 64 and expanded tree size at `min(max_arena_cells, 262,144)` (`ResourceLimitExceeded` on exponential DAGs); propagates `int_encoding`. |
| `IntervalEmpty` | `{"$interval": "empty"}` | Exact 1-key sentinel object. |
| `Interval(lo~, hi~)` | `{"$interval": {"lo": <int\|null>, "hi": <int\|null>}}` | Exact 1 outer key and exact `lo`/`hi` keys. **`null` is ONLY legal here** (`lo: null` = `-∞`, `hi: null` = `+∞`). |
| `Top` | `{"$top": true}` | Exact 1-key sentinel object (`Flat<T>` or `Any` columns). |
| `Custom(tag~, payload~)` | `{"$custom": <Int32>, "payload": "<lowercase-hex>"}` | Exact 2 keys; tag must fit `Int32`; payload must be even-length hex (encoded as canonical lowercase hex). |

> **Why `null` is rejected everywhere else**: `latticelog` has no SQL `NULL` — a missing key already represents lattice `Bottom` ("no value yet"). Passing `null` into an ordinary table column raises `InvalidJson` (`E013`). To handle optional or nullable JSON fields cleanly, use `ShredRule(..., optional=true)` (Section 3) or the 4-table `load_json_str_doc` graph (Section 4).

---

## 3. Pulling Only Needed Fields from Nested JSON (`ShredSpec` / `ShredRule`)

Real-world JSON payloads (SBOMs, Kubernetes manifests, cloud IAM policies) are deeply nested, and your rules usually care about only a handful of fields. **Schema-guided selective shredding** (`load_json_str_shred(json_str, spec)`) walks the JSON document once using a small set of extraction rules, pulls only the fields you ask for straight into narrow tables, and commits every emitted row atomically.

The walk uses an explicit heap work stack instead of recursion (safe on Wasm32's small call stack, default `max_depth=256`).

### `ShredStep` & `ShredExpr` Reference

| `ShredStep` (`path=[...]`) | What It Does |
| :--- | :--- |
| `Field(key)` | Steps into the exact object key `key` (works safely even when keys contain `.`, `/`, `@`, `:`, or `-` — no escaping needed). |
| `Index(i)` | Steps into 0-based array element `i` (`i < 0` is rejected upfront with `DecodeError`). |
| `EachElem` | Loops over every element of a JSON array in index order. |
| `EachElemIndexed(var_name)` | Loops over array elements and binds each 0-based `Int64` index to `var_name` for child rules. |
| `EachEntry(var_name)` | Loops over object entries in deterministic `lexical_compare` key order, binding each key `Str` to `var_name`. |

| `ShredExpr` (`cols` / `bind`) | Value It Extracts |
| :--- | :--- |
| `SelfVal` | The current JSON value reached by `path`. |
| `Field(key)` | Immediate field `key` on the current JSON object. |
| `Path(["a", "b"])` | Nested object-only key chain starting from the current object (no array fan-out). |
| `Ctx(var_name)` | A variable captured by an enclosing `bind`, `EachElemIndexed`, or `EachEntry`. |
| `Const(val)` | A constant `@latticelog.Value` (validated upfront for finite floats and `MAX_SET_DEPTH = 64`). |
| `Coalesce([e1, e2, ...])` | Evaluates candidates iteratively left-to-right, returning the first present non-`null` value (`BranchMiss` falls back; structural `cur == null` under `Field`/`Path` returns `SkipRule` when `optional=true` or `InvalidJson` when `optional=false` without fabricating defaults; mid-`Path` `null` on a real object falls back, while wrong types / `TypeMismatch` / `JsonPrecisionError` are never swallowed). |

> **`#non_exhaustive` enums (`v0.2.0`)**: `ShredStep` and `ShredExpr` (along with `AggOp`, `ColType`, `LatticeKind`, and `ErrorKind`) are marked `#non_exhaustive` so future variants remain SemVer-compatible; `Value` (9 variants) and `JsonIntEncoding` stay exhaustive.

### Upfront Validation & `optional=true` Safety

Before reading a single byte of the JSON payload, `load_json_shred` validates your `ShredSpec` statically (iteratively): `max_depth > 0`, `ShredRule` nesting depth `<= 64` and expanded rule node count `<= 4096`, `Index >= 0`, non-empty `Coalesce` with nesting depth `<= 64` and expanded node count `<= 4096`, every `Ctx(...)` (including inside `Coalesce`) is in lexical scope, every `Const(v)` has finite floats, `Set` depth `<= 64`, and expanded tree nodes `<= 262,144`, a rule with `rel=None` does not specify `cols`, and every `rel=Some(r)` exists (`UnknownRelation` with typo hint) with matching column count (`TypeMismatch`). During traversal, online `max_facts` and `max_arena_cells` circuit breakers abort runaway fan-outs before committing.

Setting `optional=true` on a `ShredRule` skips that rule (including its `children` when a parent `bind` or `cols` row is skipped, preventing phantom child rows) silently **only** when a key is missing, an array index is out of bounds, or the value is `null`. **Real type or precision errors still fail loudly** — for instance, `"NOT_INT"` in an `Int` column raises `InvalidJson` and rolls back the entire batch cleanly.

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

### Canonical `ShredSpec` v1 JSON Wire Schema (`@latticelog/core` & `latticelog-mcp`)

When passing a `ShredSpec` over JSON — in `@latticelog/core` (`engine.loadJsonShred(data, spec)`) or `wehhew/latticelog-mcp` (`ingest_json`) — use the **canonical `ShredSpec` v1 JSON wire schema**. Both repositories accept this exact wire format identically:

- **Top-level `ShredSpec` object** (strict keys — unknown keys or explicit `null` raise `E013 InvalidJson`):
  - `rules` *(required)*: `ShredRule[]`
  - `maxDepth` *(optional)*: positive `Int32` (`1..2147483647`, default `256`); `<= 0` or non-integer raises `E013`, overflow `> 2147483647` raises `E014 JsonPrecisionError`.
- **`ShredRule` object** (strict keys: `path`, `rel`, `cols`, `bind`, `children`, `optional`; omit unused fields instead of setting `null`):
  - `path?`: `ShredStep[]`
  - `rel?`: `string`
  - `cols?`: `ShredExpr[]` (must be omitted or empty when `rel` is omitted)
  - `bind?`: `[string, ShredExpr][]` (ordered 2-element tuple array — never an unordered JSON object)
  - `children?`: `ShredRule[]`
  - `optional?`: `boolean` (default `false`)
- **`ShredStep` tagged union** (strict keys, discriminated by `"op"`):

| MoonBit Variant | Canonical `ShredSpec` v1 JSON |
| :--- | :--- |
| `Field(name)` | `{"op": "field", "name": "<key>"}` |
| `Index(i)` | `{"op": "index", "index": <Int32 >= 0>}` |
| `EachElem` | `{"op": "eachElem"}` |
| `EachElemIndexed(bind)` | `{"op": "eachElemIndexed", "bind": "<var>"}` |
| `EachEntry(bind)` | `{"op": "eachEntry", "bind": "<var>"}` |

- **`ShredExpr` tagged union** (strict keys, discriminated by `"op"`):

| MoonBit Variant | Canonical `ShredSpec` v1 JSON |
| :--- | :--- |
| `SelfVal` | `{"op": "self"}` |
| `Field(name)` | `{"op": "field", "name": "<key>"}` |
| `Path(segments)` | `{"op": "path", "segments": ["<a>", "<b>"]}` |
| `Ctx(name)` | `{"op": "ctx", "name": "<var>"}` |
| `Const(val)` | `{"op": "const", "value": <RFC 8259 / $ sentinel ValueJson>}` |
| `Coalesce(exprs)` | `{"op": "coalesce", "exprs": [<ShredExpr>, ...]}` (non-empty) |

#### Decoder Budgets & Error Codes

| Limit / Condition | `datalog/` (`ShredSpec` API) | `@latticelog/core` (`shred_codec.mbt`) | `latticelog-mcp` (`ingest_json`) |
| :--- | :---: | :---: | :---: |
| Rule tree nesting depth (`MAX_SHRED_DEPTH`) | `<= 64` (65 levels, `E015`) | `<= 64` (65 levels, `E017`) | `<= 31` (32 levels, `ToolError`) |
| `Coalesce` nesting depth (`MAX_SHRED_DEPTH`) | `<= 64` (`E015`) | `<= 64` (`E017 ResourceLimitExceeded`) | `<= 32` (`ToolError`) |
| Total rules (`MAX_SHRED_RULES`) | `<= 4,096` (`E015`) | `<= 4,096` (`E017 ResourceLimitExceeded`) | `<= 128` (`ToolError`) |
| Nodes per `ShredExpr` (`MAX_SHRED_EXPR_NODES`) | `<= 4,096` (`E015`) | `<= 4,096` (`E017 ResourceLimitExceeded`) | `<= 4,096` (`ToolError`) |
| Total expr nodes (`MAX_SHRED_EXPRS`) | `<= 65,536` (`E015`) | `<= 65,536` (`E017 ResourceLimitExceeded`) | `<= 4,096` (`ToolError`) |
| Path steps / `Path.segments` (`MaxShredPathLen`) | `rule.path`: `maxDepth` & `max_arena_cells`; `Path.segments`: unbounded | `rule.path`: `maxDepth` & `max_arena_cells`; `Path.segments`: unbounded | `<= 32` (`ToolError`) |
| `Coalesce` candidates per node (`MaxCoalesceLen`) | `<= 4,095` (`E015`, via `MAX_SHRED_EXPR_NODES`) | `<= 4,095` (`E017`, via `MAX_SHRED_EXPR_NODES`) | `<= 32` (`ToolError`) |
| Malformed schema / unknown key | — | `E013 InvalidJson` | `ToolError` |
| Explicit `null` on optional typed field | — | `E013 InvalidJson` | Treated as omitted *(legacy compat)* |
| `index` / `maxDepth` > `Int32::max_value` | — | `E014 JsonPrecisionError` | `ToolError` |
| Empty `Coalesce([])` / unbound `ctx` / `rel=None` + `cols` | `E015 DecodeError` | `E015 DecodeError` | `ToolError` |

> **Cross-repo interoperability**: `@latticelog/core` strictly enforces canonical `ShredSpec` v1 (rejecting legacy aliases such as `kind`/`type`/`step`, `max_depth`, top-level rule arrays, object-form `bind`, or explicit `null` optional fields with `E013`). `latticelog-mcp` accepts canonical `ShredSpec` v1 as its primary wire format while retaining tighter untrusted-input caps (`MaxShredDepth=32`, `MaxShredRules=128`, `MaxShredPathLen=32`, `MaxCoalesceLen=32`) and backward-compatible aliases for older MCP callers.

#### Golden Cross-Repo Fixture (`CYCLONEDX_SHRED_SPEC`)

The exact canonical JSON below is verified structurally identically across `@latticelog/core` (`bindings/js/test/core.test.mjs`, `bindings/js/templates/01-github-action-sbom/`) and `wehhew/latticelog-mcp`:

```json
{
  "maxDepth": 64,
  "rules": [
    {
      "rel": "CdxMetaRoot",
      "path": [{"op": "field", "name": "metadata"}, {"op": "field", "name": "component"}],
      "cols": [{
        "op": "coalesce",
        "exprs": [
          {"op": "field", "name": "bom-ref"},
          {"op": "field", "name": "purl"},
          {"op": "field", "name": "name"}
        ]
      }],
      "optional": true
    },
    {
      "path": [{"op": "field", "name": "components"}, {"op": "eachElem"}],
      "bind": [["pkg", {
        "op": "coalesce",
        "exprs": [
          {"op": "field", "name": "bom-ref"},
          {"op": "field", "name": "purl"},
          {"op": "field", "name": "name"}
        ]
      }]],
      "children": [
        {
          "rel": "CdxRawLicense",
          "path": [{"op": "field", "name": "licenses"}, {"op": "eachElem"}],
          "cols": [
            {"op": "ctx", "name": "pkg"},
            {
              "op": "coalesce",
              "exprs": [
                {"op": "field", "name": "expression"},
                {"op": "path", "segments": ["license", "id"]},
                {"op": "path", "segments": ["license", "name"]},
                {"op": "const", "value": "UNKNOWN"}
              ]
            }
          ],
          "optional": true
        }
      ],
      "optional": true
    },
    {
      "path": [{"op": "field", "name": "dependencies"}, {"op": "eachElem"}],
      "bind": [["parent", {"op": "field", "name": "ref"}]],
      "children": [
        {
          "rel": "Dep",
          "path": [{"op": "field", "name": "dependsOn"}, {"op": "eachElem"}],
          "cols": [{"op": "ctx", "name": "parent"}, {"op": "self"}],
          "optional": true
        }
      ],
      "optional": true
    }
  ]
}
```

---

## 4. Loading Arbitrary JSON Without a Schema (`load_json_str_doc`)

When you need to audit unpredictable or semi-structured JSON configs without defining tables upfront, call `eng.load_json_str_doc(json_str, prefix="cfg_", max_depth=256)`. It breaks **any** JSON document into **4 general-purpose, lossless tables** and returns a strictly increasing `root_id : Int64` (so you can load many documents into the same engine with zero ID collisions):

| Auto-Declared Table | Columns | Populated For |
| :--- | :--- | :--- |
| `<prefix>j_node` | `(id: Int, kind: Str, len: Int)` | Every JSON value. `kind` ∈ `{"null","bool","int","float","str","array","object"}`; `len` = container size (`0` for scalars and `null`). |
| `<prefix>j_val` | `(id: Int, val: Any)` | Scalar values only (`bool`, `int`, `float`, `str`); intentionally omitted for `null`, `array`, and `object`. |
| `<prefix>j_prop` | `(obj_id: Int, key: Str, val_id: Int)` | Object entries (keys are visited in canonical `lexical_compare` order so node IDs are 100% identical across all 4 compilation targets). |
| `<prefix>j_elem` | `(arr_id: Int, idx: Int, val_id: Int)` | Array elements (`0 <= idx < len`). |

Missing tables are auto-declared **only after** the iterative document walk and all budget pre-checks succeed — so a `max_depth` or `max_facts` failure never leaks half-created tables. Existing compatible tables are reused; conflicting existing schemas raise `TypeMismatch`.

### No Ambiguous Value Collapses (Anti-Collapse Guarantees)

In loosely typed config audits, mixing up *"key missing"* vs `null` vs `[]` vs `{}` vs `0` vs `false` causes silent security holes. The 4-table layout keeps all eight completely distinct:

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

## 5. Direct Struct Reads Without JSON (`RowView` & `FromRow`)

Converting query results to JSON and immediately parsing them back into MoonBit structs wastes both CPU and allocations. With `RowView` and `FromRow`, you read each row **straight into a MoonBit struct by column index** — zero JSON serialization, zero intermediate objects, and clean handling of mixed `Int32`/`Int64` fields:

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

### `RowView` Methods & Snapshot Safety

- **Column metadata & typed readers**: `len()`, `col_index(name) -> Int32?`, `col_name(col) -> String?`, `col_names() -> Array[String]` (defensive copy), `get_int32(col)` (range-checked `[-2^31, 2^31 - 1]`), `get_int64(col)`, `get_float(col)`, `get_bool(col)`, `get_str(col)`, `is_top(col)` (for `Flat<T>`), `get_set(col) -> Array[Value]` (canonically sorted, budget-checked), `get_interval(col) -> (Int64?, Int64?)?` (`None` for `IntervalEmpty`, `Some((lo, hi))` otherwise), `get_custom(col) -> (Int32, Bytes)`, `get_value(col)`, and `to_values()`. Out-of-bounds indices or type/range mismatches raise `DecodeError` (`E015`). For `lat` tables, `cols[key_arity]` is the lattice value column.
- **`to_values()` allocation & ordering contract**: `to_values()` allocates a fresh `Array[Value]` in positional declaration order (key columns followed by the lattice value column) and materializes nested `Value::Set` values in canonical order. On hot loops or untrusted nested sets, prefer typed getters (`get_int32`, `get_int64`, `get_str`, `get_interval`, `get_custom`, `get_set`) or budget-checked `get_value(col)`.
- **Safe to keep after engine resets**: every `RowView` snapshots an immutable `FixedArray[ValId]` and holds a reference to its owning `ValTable`. Even if you collect `RowView` handles inside `query_rows(...)` or `query_key_row(...)` and later call `eng.clear_derived()`, `eng.compact_values()`, or `eng.reset()` (which creates a fresh `ValTable` for the engine), those saved `RowView` handles remain 100% safe and readable.

### Measured Speedup & Which Query API to Pick

Benchmarked on 1,000 rows mixing `Int32` and `Int64` columns (`B5-rowview` vs `B5-typed`, `moon bench --release`):

| Target | `query_typed_rows` (`RowView`) | `query_typed` (JSON) | Speedup |
| :--- | ---: | ---: | ---: |
| `wasm-gc` | **87.25 µs** | 418.84 µs | **4.8×** |
| `js` | **128.58 µs** | 956.40 µs | **7.4×** |
| `wasm` | **233.83 µs** | 1.30 ms | **5.6×** |
| `native` | **324.61 µs** | 1.36 ms | **4.2×** |

| What You Need | Recommended API |
| :--- | :--- |
| `O(1)` live row count or primary-key membership / single-row lookup without sorting (`v0.3.0`) | `count_rows(rel)` / `contains_key(rel, keys)` / `query_key(rel, keys)` / `query_key_row(rel, keys)` (zero `ValTable` allocation on hit and miss) |
| Atomic 1-epoch batch EDB ingestion with full rollback on error (`v0.3.0`) | `add_facts(rel, rows)` (backed by `FactBatchStager`) |
| Detecting dirty, retracted, or widenable-staged strata before querying (`v0.3.0`) | `needs_run()` (returns `true` after `add_fact`/`add_facts` to widenable recursive `Interval` relations until `run()` executes) |
| Typed MoonBit structs, maximum speed, mixed `Int32`/`Int64` | `query_typed_rows[T : FromRow]` |
| Streaming over rows with zero intermediate array allocation | `query_rows(rel, rv => ...)` |
| Existing `@json.FromJson` DTOs or external JSON schema compatibility | `query_typed` + `col_encodings` |
| HTTP / RPC / UI JSON responses or lossless round-trip export | `query_json` (`AsString` default) |
| Ad-hoc inspection or unit-test assertions (`Array[Array[Value]]`) | `query` |
| Explaining or retracting by JSON key directly from JS/Wasm/HTTP callers (`v0.1.1`) | `explain_json[_str]` / `retract_key_json[_str]` (read-only on `ValTable`) |
| Speculative What-If branching without mutating the base engine (`v0.1.1`) | `Engine::fork()` (full deep copy, zero shared mutable pages) |

---

### Guide Navigation

- **01** · [Getting Started & 10-Minute Mental Model](01-getting-started.md)
- **02** · [DSL Semantics & 10-Lattice Selection Handbook](02-dsl-and-lattices.md)
- **03** · [E006 Monotonicity, Stratification & Diagnostics](03-e006-and-diagnostics.md)
- **04** · [Explanations (`explain()`), JSON Bridge & Fast `FromRow` Reads](04-provenance-json-rowview.md) *(you are here)*
- **05** · [Industrial Recipes Cookbook](05-cookbook.md)
- **06** · [How It Works: Engine Internals, Wasm32 Budgets & Crash Recovery](06-architecture-and-budgets.md)
- **07** · [Ecosystem Overview: One Kernel, Three Shells](07-ecosystem-overview.md)
- **08** · [Glossary & Cheat Sheet](08-glossary-and-cheatsheet.md)
- Back to [Package Overview (`datalog/README.md`)](../datalog/README.md)
